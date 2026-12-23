// Why: std.gpu's vector, matrix, F16, and buffer/workgroup handle types need
// natural Mk operator ergonomics (`a + b`, `v * 2.0`, `M * v`, `buf[i]`,
// `buf[i] = x`) on both CPU and GPU without introducing separate IR ops for
// CPU codegen.
//
// What: gpuBinary, gpuUnary, gpuAssign, gpuIndex, and gpuIndexAssign,
// recording UseMethod calls to std.gpu's portable methods so lower emits
// direct calls automatically on CPU and gpuir recognizes them for native GPU
// vector/matrix/buffer instructions.
//
// How: modeled directly on internal/check/simd.go. Untyped scalar literals
// beside a GPU vector (e.g. `v * 2.0`, `2.0 * v`) inherit the vector's lane
// type so they work on both CPU and GPU with zero extra casts.

package check

import (
	"mk/internal/ast"
	"mk/internal/diag"
	"mk/internal/types"
)

// gpuVecInfo describes a std.gpu Vec* type for operator dispatch.
type gpuVecInfo struct {
	name   string
	item   types.ItemID
	lane   types.TypeID
	isF32  bool
	isF16  bool
	isInt  bool
	signed bool
}

func (u *unit) gpuVecOf(t types.TypeID) (gpuVecInfo, bool) {
	name, _, ok := u.c.gpuTypeName(t)
	if !ok {
		return gpuVecInfo{}, false
	}
	ty := u.tab.Get(t)
	switch name {
	case "Vec2f", "Vec3f", "Vec4f":
		return gpuVecInfo{name: name, item: ty.Item, lane: types.F32, isF32: true}, true
	case "Vec2i", "Vec3i", "Vec4i":
		return gpuVecInfo{name: name, item: ty.Item, lane: types.I32, isInt: true, signed: true}, true
	case "Vec2u", "Vec3u", "Vec4u":
		return gpuVecInfo{name: name, item: ty.Item, lane: types.U32, isInt: true}, true
	case "Vec2h", "Vec3h", "Vec4h":
		f16, _ := u.c.cfg.Items.ByKey(types.ItemKey(gpuModPath, "F16"))
		var lane types.TypeID
		if f16 != types.NoItem {
			lane = u.tab.Named(f16, nil)
		}
		return gpuVecInfo{name: name, item: ty.Item, lane: lane, isF16: true}, true
	}
	return gpuVecInfo{}, false
}

func (u *unit) isGPUF16(t types.TypeID) (types.ItemID, bool) {
	name, _, ok := u.c.gpuTypeName(t)
	if !ok || name != "F16" {
		return types.NoItem, false
	}
	return u.tab.Get(t).Item, true
}

func (u *unit) gpuMatName(t types.TypeID) (string, types.ItemID, bool) {
	name, _, ok := u.c.gpuTypeName(t)
	if !ok {
		return "", types.NoItem, false
	}
	switch name {
	case "Mat2f", "Mat3f", "Mat4f":
		return name, u.tab.Get(t).Item, true
	}
	return "", types.NoItem, false
}

// gpuOpMethod records a UseMethod call to `std.gpu.<owner>:<method>` on node.
func (u *unit) gpuOpMethod(node ast.Node, owner, method string, args []types.GenericArg, res types.TypeID) types.TypeID {
	id, ok := u.c.cfg.Items.ByKey(types.MemberKey(gpuModPath, owner, method))
	if !ok {
		return types.Poison
	}
	var inst uint32
	if len(args) > 0 {
		u.b.Generic = append(u.b.Generic, args)
		inst = uint32(len(u.b.Generic) - 1)
	}
	*u.b.use(node.ID()) = Use{Kind: UseMethod, Item: id, Inst: inst}
	return res
}

// gpuOpFunc records a UseMethod call to top-level `std.gpu.<fn>` on node
// (lower's operatorCall treats UseMethod on binary/unary as a direct call to Item).
func (u *unit) gpuOpFunc(node ast.Node, fn string, res types.TypeID) types.TypeID {
	id, ok := u.c.cfg.Items.ByKey(types.ItemKey(gpuModPath, fn))
	if !ok {
		return types.Poison
	}
	*u.b.use(node.ID()) = Use{Kind: UseMethod, Item: id}
	return res
}

// gpuBinaryTyped checks a binary operator whose operands x and y have already
// been typed (after scalar-literal adaptation when one side is a GPU vector).
func (u *unit) gpuBinaryTyped(e *ast.BinaryExpr, x, y types.TypeID) (types.TypeID, bool) {
	// 1. F16 op F16
	if _, ok := u.isGPUF16(x); ok && x == y {
		switch e.Op {
		case ast.TokPlus:
			return u.gpuOpMethod(e, "F16", "Add", nil, x), true
		case ast.TokMinus:
			return u.gpuOpMethod(e, "F16", "Sub", nil, x), true
		case ast.TokStar:
			return u.gpuOpMethod(e, "F16", "Mul", nil, x), true
		case ast.TokSlash:
			return u.gpuOpMethod(e, "F16", "Div", nil, x), true
		case ast.TokEqEq:
			return u.gpuOpMethod(e, "F16", "Eq", nil, types.Bool), true
		case ast.TokNotEq:
			return u.gpuOpMethod(e, "F16", "Ne", nil, types.Bool), true
		case ast.TokLt:
			return u.gpuOpMethod(e, "F16", "Lt", nil, types.Bool), true
		case ast.TokLtEq:
			return u.gpuOpMethod(e, "F16", "Le", nil, types.Bool), true
		case ast.TokGt:
			return u.gpuOpMethod(e, "F16", "Gt", nil, types.Bool), true
		case ast.TokGtEq:
			return u.gpuOpMethod(e, "F16", "Ge", nil, types.Bool), true
		}
		return u.noOperator(e.Span(), e.Op, x), true
	}

	// 2. Vec op Vec
	if vx, ok := u.gpuVecOf(x); ok && x == y {
		switch e.Op {
		case ast.TokPlus:
			return u.gpuOpMethod(e, vx.name, "Add", nil, x), true
		case ast.TokMinus:
			return u.gpuOpMethod(e, vx.name, "Sub", nil, x), true
		case ast.TokStar:
			return u.gpuOpMethod(e, vx.name, "Mul", nil, x), true
		case ast.TokSlash:
			if vx.isF32 || vx.isF16 {
				return u.gpuOpMethod(e, vx.name, "Div", nil, x), true
			}
		case ast.TokEqEq:
			if !vx.isF16 {
				return u.gpuOpMethod(e, vx.name, "Eq", nil, types.Bool), true
			}
		case ast.TokNotEq:
			if !vx.isF16 {
				return u.gpuOpMethod(e, vx.name, "Ne", nil, types.Bool), true
			}
		}
		return u.noOperator(e.Span(), e.Op, x), true
	}

	// 3. Vec op Scalar (broadcast)
	if vx, ok := u.gpuVecOf(x); ok && y == vx.lane {
		if vx.isF32 {
			switch e.Op {
			case ast.TokPlus:
				return u.gpuOpMethod(e, vx.name, "AddScalar", nil, x), true
			case ast.TokMinus:
				return u.gpuOpMethod(e, vx.name, "SubScalar", nil, x), true
			case ast.TokStar:
				return u.gpuOpMethod(e, vx.name, "MulScalar", nil, x), true
			case ast.TokSlash:
				return u.gpuOpMethod(e, vx.name, "DivScalar", nil, x), true
			}
		} else if vx.isF16 && e.Op == ast.TokStar {
			return u.gpuOpMethod(e, vx.name, "MulScalar", nil, x), true
		}
	}

	// 4. Scalar op Vec (broadcast)
	if vy, ok := u.gpuVecOf(y); ok && x == vy.lane && vy.isF32 {
		switch e.Op {
		case ast.TokPlus:
			return u.gpuOpFunc(e, "ScalarAdd"+vy.name, y), true
		case ast.TokMinus:
			return u.gpuOpFunc(e, "ScalarSub"+vy.name, y), true
		case ast.TokStar:
			return u.gpuOpFunc(e, "ScalarMul"+vy.name, y), true
		case ast.TokSlash:
			return u.gpuOpFunc(e, "ScalarDiv"+vy.name, y), true
		}
	}

	// 5. Matrix multiplication: Mat * Mat, Mat * Vec, Vec * Mat
	if e.Op == ast.TokStar {
		if mx, _, ok := u.gpuMatName(x); ok {
			if x == y {
				return u.gpuOpMethod(e, mx, "Mul", nil, x), true
			}
			if vy, ok := u.gpuVecOf(y); ok && gpuMatMatchesVec(mx, vy.name) {
				return u.gpuOpMethod(e, mx, "MulVec", nil, y), true
			}
		}
		if my, _, ok := u.gpuMatName(y); ok {
			if vx, ok := u.gpuVecOf(x); ok && gpuMatMatchesVec(my, vx.name) {
				return u.gpuOpMethod(e, my, "VecMul", nil, x), true
			}
		}
	}

	return types.NoType, false
}

func gpuMatMatchesVec(matName, vecName string) bool {
	return (matName == "Mat2f" && vecName == "Vec2f") ||
		(matName == "Mat3f" && vecName == "Vec3f") ||
		(matName == "Mat4f" && vecName == "Vec4f")
}

// gpuAdaptScalar returns the expected type for an untyped literal operand
// paired with a GPU vector (its lane type), else adaptTo(u, other).
func (u *unit) gpuAdaptScalar(other types.TypeID) types.TypeID {
	if v, ok := u.gpuVecOf(other); ok && v.lane != types.NoType {
		return v.lane
	}
	return adaptTo(u, other)
}

// gpuUnary handles unary `-` on F16 and GPU Vec* types.
func (u *unit) gpuUnary(e *ast.UnaryExpr, t types.TypeID) (types.TypeID, bool) {
	if e.Op != ast.TokMinus {
		return types.NoType, false
	}
	if _, ok := u.isGPUF16(t); ok {
		return u.gpuOpMethod(e, "F16", "Neg", nil, t), true
	}
	if v, ok := u.gpuVecOf(t); ok && (v.isF32 || v.isF16 || v.signed) {
		return u.gpuOpMethod(e, v.name, "Neg", nil, t), true
	}
	return types.NoType, false
}

// gpuAssign handles compound assignments (`+=`, `-=`, `*=`, `/=`) on F16 and
// GPU Vec* places (including `v *= 2.0`).
func (u *unit) gpuAssign(s *ast.AssignStmt, t types.TypeID) bool {
	if _, ok := u.isGPUF16(t); ok {
		u.expr(s.Value, t)
		switch s.Op {
		case ast.TokPlusEq:
			u.gpuOpMethod(s, "F16", "Add", nil, t)
		case ast.TokMinusEq:
			u.gpuOpMethod(s, "F16", "Sub", nil, t)
		case ast.TokStarEq:
			u.gpuOpMethod(s, "F16", "Mul", nil, t)
		case ast.TokSlashEq:
			u.gpuOpMethod(s, "F16", "Div", nil, t)
		default:
			u.noOperator(s.Span(), s.Op, t)
		}
		return true
	}
	v, ok := u.gpuVecOf(t)
	if !ok {
		return false
	}
	want := t
	if isUntyped(s.Value) && v.lane != types.NoType {
		want = v.lane
	}
	valT := u.operand(s.Value, want)
	if valT == types.Poison {
		return true
	}
	if valT == t {
		switch s.Op {
		case ast.TokPlusEq:
			u.gpuOpMethod(s, v.name, "Add", nil, t)
		case ast.TokMinusEq:
			u.gpuOpMethod(s, v.name, "Sub", nil, t)
		case ast.TokStarEq:
			u.gpuOpMethod(s, v.name, "Mul", nil, t)
		case ast.TokSlashEq:
			if v.isF32 || v.isF16 {
				u.gpuOpMethod(s, v.name, "Div", nil, t)
			} else {
				u.noOperator(s.Span(), s.Op, t)
			}
		default:
			u.noOperator(s.Span(), s.Op, t)
		}
		return true
	}
	if valT == v.lane && (v.isF32 || (v.isF16 && s.Op == ast.TokStarEq)) {
		switch s.Op {
		case ast.TokPlusEq:
			u.gpuOpMethod(s, v.name, "AddScalar", nil, t)
		case ast.TokMinusEq:
			u.gpuOpMethod(s, v.name, "SubScalar", nil, t)
		case ast.TokStarEq:
			u.gpuOpMethod(s, v.name, "MulScalar", nil, t)
		case ast.TokSlashEq:
			u.gpuOpMethod(s, v.name, "DivScalar", nil, t)
		default:
			u.noOperator(s.Span(), s.Op, t)
		}
		return true
	}
	u.mismatch(s.Value.Span(), t, valT)
	return true
}

// gpuIndexInfo describes a GPU buffer/workgroup/vector indexing target.
type gpuIndexInfo struct {
	kind     string // "Storage", "StorageMut", "Workgroup", or "Vec2f".."Vec4b"
	elem     types.TypeID
	typeArgs []types.GenericArg // full generic args for Get/Set
	writable bool
	isVec    bool
}

func (u *unit) gpuIndexTarget(xt types.TypeID) (gpuIndexInfo, bool) {
	v, _ := u.deref(xt)
	name, args, ok := u.c.gpuTypeName(v)
	if !ok {
		return gpuIndexInfo{}, false
	}
	switch name {
	case "Storage":
		if len(args) == 3 && !args[2].IsConst {
			return gpuIndexInfo{kind: "Storage", elem: args[2].Type, typeArgs: args, writable: false}, true
		}
	case "StorageMut":
		if len(args) == 3 && !args[2].IsConst {
			return gpuIndexInfo{kind: "StorageMut", elem: args[2].Type, typeArgs: args, writable: true}, true
		}
	case "Workgroup":
		if len(args) == 1 && !args[0].IsConst {
			inner := u.tab.Get(args[0].Type)
			if inner.Kind == types.KArray {
				// Workgroup[[N]E] -> GetAt/SetAt takes [T, E]
				all := []types.GenericArg{args[0], types.TypeArg(inner.Elem)}
				return gpuIndexInfo{kind: "Workgroup", elem: inner.Elem, typeArgs: all, writable: true}, true
			}
		}
	case "Vec2b", "Vec3b", "Vec4b":
		return gpuIndexInfo{kind: name, elem: types.Bool, writable: true, isVec: true}, true
	default:
		if vi, ok := u.gpuVecOf(v); ok && vi.lane != types.NoType {
			return gpuIndexInfo{kind: vi.name, elem: vi.lane, writable: true, isVec: true}, true
		}
	}
	return gpuIndexInfo{}, false
}

// gpuIndex checks `buf[idx]` on Storage, StorageMut, or Workgroup[[N]T].
// Returns (elemType, true) if handled.
func (u *unit) gpuIndex(e *ast.IndexExpr, xt types.TypeID, idx ast.Expr) (types.TypeID, bool) {
	info, ok := u.gpuIndexTarget(xt)
	if !ok {
		return types.NoType, false
	}
	it := u.expr(idx, types.U32)
	if it != types.Poison && it != types.U32 {
		// expr already reported E0301 if mismatched
		return info.elem, true
	}
	method := "Get"
	if info.kind == "Workgroup" {
		method = "GetAt"
	}
	u.gpuOpMethod(e, info.kind, method, info.typeArgs, info.elem)
	return info.elem, true
}

// gpuIndexAssignFinish completes `buf[idx] = val` (and compound `buf[idx] += val`)
// on StorageMut[G, B, T] and Workgroup[[N]T] after assign has already typed s.Target.
func (u *unit) gpuIndexAssignFinish(s *ast.AssignStmt, ix *ast.IndexExpr, info gpuIndexInfo, t types.TypeID) {
	xt := u.b.TypeOf(ix.X.ID())
	if !info.writable {
		u.err(diag.E1301, s.Target.Span(), "cannot write through read-only `gpu.Storage`; use `gpu.StorageMut` in a compute shader")
		u.expr(s.Value, t)
		return
	}
	if info.kind == "Workgroup" && u.tab.Kind(xt) == types.KRef {
		u.err(diag.E0507, s.Target.Span(), "cannot write through shared `&Workgroup`; pass `mut Workgroup`")
		u.expr(s.Value, t)
		return
	}
	if info.isVec {
		if !u.isPlace(ix.X) {
			u.err(diag.E0301, s.Target.Span(), "only a local, a field, an element or a dereference can be assigned").
				Text("reason", "not a place").Text("expected", "a place").Text("found", "an expression")
			u.expr(s.Value, t)
			return
		}
		u.constMutation(ix.X, "assigned")
		if u.tab.Kind(xt) == types.KRef {
			u.err(diag.E0507, s.Target.Span(), "cannot write through shared reference")
			u.expr(s.Value, t)
			return
		}
	}
	method := "Set"
	if info.kind == "Workgroup" {
		method = "SetAt"
	}
	if s.Op == ast.TokAssign {
		u.expr(s.Value, t)
		u.gpuOpMethod(s, info.kind, method, info.typeArgs, types.Void)
		return
	}
	// Compound assignment `buf[i] += v`.
	if _, ok := u.isGPUF16(t); ok {
		u.expr(s.Value, t)
		switch s.Op {
		case ast.TokPlusEq, ast.TokMinusEq, ast.TokStarEq, ast.TokSlashEq:
		default:
			u.noOperator(s.Span(), s.Op, t)
		}
	} else if v, ok := u.gpuVecOf(t); ok {
		want := t
		if isUntyped(s.Value) && v.lane != types.NoType {
			want = v.lane
		}
		valT := u.operand(s.Value, want)
		if valT != types.Poison {
			if valT == t {
				switch s.Op {
				case ast.TokPlusEq, ast.TokMinusEq, ast.TokStarEq:
				case ast.TokSlashEq:
					if !v.isF32 && !v.isF16 {
						u.noOperator(s.Span(), s.Op, t)
					}
				default:
					u.noOperator(s.Span(), s.Op, t)
				}
			} else if valT == v.lane && (v.isF32 || (v.isF16 && s.Op == ast.TokStarEq)) {
				switch s.Op {
				case ast.TokPlusEq, ast.TokMinusEq, ast.TokStarEq, ast.TokSlashEq:
				default:
					u.noOperator(s.Span(), s.Op, t)
				}
			} else {
				u.mismatch(s.Value.Span(), t, valT)
			}
		}
	} else {
		intOnly, shift := compoundKind(s.Op)
		if !(u.isNum(t) && (!intOnly || u.isInt(t))) {
			u.expr(s.Value, types.NoType)
			u.noOperator(s.Span(), s.Op, t)
		} else if shift {
			if y := u.operand(s.Value, types.NoType); y != types.Poison && !u.isInt(y) {
				u.noOperator(s.Span(), s.Op, y)
			}
		} else {
			u.expr(s.Value, numericWant(u, t))
		}
	}
	u.gpuOpMethod(s, info.kind, method, info.typeArgs, types.Void)
}

// gpuIndexBase walks a projected place expression (`buf[i].field`, `buf[i][j]`,
// `buf[i]`) and returns the underlying GPU buffer/workgroup gpuIndexInfo if the
// expression roots at a non-vector GPU index (`Storage`, `StorageMut`,
// `Workgroup`). Mutating through such a projection would otherwise silently
// modify a stack temporary returned by Get(i).
func (u *unit) gpuIndexBase(e ast.Expr) (gpuIndexInfo, bool) {
	for e != nil {
		switch x := e.(type) {
		case *ast.ParenExpr:
			e = x.X
		case *ast.FieldExpr:
			if u.useOf(x.ID()).Kind != UseField {
				return gpuIndexInfo{}, false
			}
			e = x.X
		case *ast.IndexExpr:
			if len(x.Args) == 1 && u.useOf(x.ID()).Kind == UseMethod {
				if info, ok := u.gpuIndexTarget(u.b.TypeOf(x.X.ID())); ok && !info.isVec {
					return info, true
				}
			}
			if u.useOf(x.ID()).Kind != UseNone {
				return gpuIndexInfo{}, false
			}
			e = x.X
		default:
			return gpuIndexInfo{}, false
		}
	}
	return gpuIndexInfo{}, false
}
