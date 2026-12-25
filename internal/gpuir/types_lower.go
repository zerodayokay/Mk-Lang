// Why: cross-module recursion checking (E1304) and Mk -> GPUIR type
// translation are self-contained compiler front-half passes shared across
// entry decoding, expression lowering, and helper instantiation.
//
// What: compiler.checkRecursion (Tarjan SCC), isStdIntrinsicItem, gpuTypeName,
// constInt, constPair, typeSize, substType, lowerType, and sanitizeIdent.
//
// How: maps Mk concrete types (scalars, vectors, F16, RayQuery, compact
// vertex attributes, structs, optionals, enums, records, arrays) into
// deterministic GPUIR TypeTable entries matching Mk CPU layouts.

package gpuir

import (
	"encoding/binary"
	"fmt"

	"mk/internal/diag"
	"mk/internal/mir"
	"mk/internal/source"
	"mk/internal/types"
)

// --- Cross-module recursion check (E1304) ---

func (c *compiler) checkRecursion(root *Instance) []*diag.Diagnostic {
	type node struct {
		inst *Instance
		sym  string
		span source.Span
	}
	nodes := map[string]*node{}
	var order []string
	edges := map[string][]string{}

	var visit func(inst *Instance)
	visit = func(inst *Instance) {
		if inst == nil || inst.Body == nil {
			return
		}
		if _, seen := nodes[inst.Symbol]; seen {
			return
		}
		sp := source.Span{}
		if it := c.env.Items().Get(inst.Item); it != nil {
			sp = it.Span
		}
		nodes[inst.Symbol] = &node{inst: inst, sym: inst.Symbol, span: sp}
		order = append(order, inst.Symbol)

		seenEdge := map[string]bool{}
		for bi := range inst.Body.Blocks {
			t := &inst.Body.Blocks[bi].Term
			if t.Kind != mir.TermCall || t.Callee.Kind != mir.CallDirect {
				continue
			}
			cit := c.env.Items().Get(t.Callee.Fn.Item)
			if cit == nil || c.isStdIntrinsicItem(cit) {
				continue
			}
			gargs := inst.Body.GenericArgs[t.Callee.Fn.Args.Start:t.Callee.Fn.Args.End()]
			sub, ok := c.env.LookupInstance(t.Callee.Fn.Item, gargs)
			if !ok || sub == nil || sub.Body == nil {
				continue
			}
			if !seenEdge[sub.Symbol] {
				seenEdge[sub.Symbol] = true
				edges[inst.Symbol] = append(edges[inst.Symbol], sub.Symbol)
			}
			visit(sub)
		}
	}
	visit(root)

	// Tarjan SCC.
	var diags []*diag.Diagnostic
	idx := map[string]int{}
	low := map[string]int{}
	onStack := map[string]bool{}
	var stack []string
	counter := 0

	var strong func(v string)
	strong = func(v string) {
		counter++
		idx[v] = counter
		low[v] = counter
		stack = append(stack, v)
		onStack[v] = true
		for _, w := range edges[v] {
			if idx[w] == 0 {
				strong(w)
				if low[w] < low[v] {
					low[v] = low[w]
				}
			} else if onStack[w] && idx[w] < low[v] {
				low[v] = idx[w]
			}
		}
		if low[v] == idx[v] {
			var comp []string
			for {
				w := stack[len(stack)-1]
				stack = stack[:len(stack)-1]
				onStack[w] = false
				comp = append(comp, w)
				if w == v {
					break
				}
			}
			selfLoop := false
			if len(comp) == 1 {
				for _, w := range edges[v] {
					if w == v {
						selfLoop = true
						break
					}
				}
			}
			if len(comp) > 1 || selfLoop {
				nd := nodes[v]
				diags = append(diags, diag.New(diag.E1304, nd.span, fmt.Sprintf("GPU function `%s` is recursive; recursion is not supported on GPU", nd.inst.Name)))
			}
		}
	}
	for _, s := range order {
		if idx[s] == 0 {
			strong(s)
		}
	}
	return diags
}

func (c *compiler) isStdIntrinsicItem(it *types.Item) bool {
	if it == nil {
		return false
	}
	in := c.env.Interner()
	if it.OwnerPrim == types.F32 {
		n := in.Str(it.Name)
		return n == "Bits" || n == "FromBits"
	}
	m := c.env.Items().Module(it.Module)
	if m == nil || m.Path != gpuModPath {
		return false
	}
	if it.Owner != types.NoItem {
		owner := c.env.Items().Get(it.Owner)
		if owner == nil {
			return false
		}
		switch in.Str(owner.Name) {
		case "ComputeCtx", "FragmentCtx", "VertexCtx", "WaveCtx", "IeeeFloatCtx",
			"Uniform", "DynamicUniform", "Storage", "StorageMut", "Immediate", "Workgroup",
			"AccelStruct", "RayQuery",
			"SamplerBind", "CompareSamplerBind",
			"Texture2D", "Texture2DArray", "Texture3D", "TextureCube", "TextureCubeArray", "Texture2DMS",
			"DepthTexture2D", "DepthTexture2DArray", "DepthTextureCube",
			"StorageTex2D", "StorageTex2DMut", "StorageTex2DArray", "StorageTex2DArrayMut",
			"StorageTex3D", "StorageTex3DMut",
			"F16", "When":
			return true
		}
		return false
	}
	switch in.Str(it.Name) {
	case "Abs", "Min", "Max", "Clamp", "Saturate", "Mix", "Lerp", "Step", "SmoothStep", "Sign",
		"Floor", "Ceil", "TruncF32", "Round", "RoundEven", "Fract", "Sqrt", "InvSqrt", "Fma",
		"Pow", "Exp", "Exp2", "Log", "Log2", "Sin", "Cos", "Tan", "Asin", "Acos", "Atan", "Atan2",
		"Sinh", "Cosh", "Tanh", "SelectF32", "SelectU32", "SelectI32",
		"TruncF32ToI32", "TruncF32ToU32", "IsFinite", "IsNan", "IsInf",
		"MinI32", "MaxI32", "ClampI32", "AbsI32", "MinU32", "MaxU32", "ClampU32",
		"CountOnes", "LeadingZeros", "TrailingZeros", "ReverseBits", "FirstBitHigh", "FirstBitLow",
		"F32ToBits", "BitsToF32", "I32ToBits", "BitsToI32", "F16ToBits", "BitsToF16",
		"PackHalf2x16", "UnpackHalf2x16", "PackUnorm2x16", "UnpackUnorm2x16",
		"PackSnorm2x16", "UnpackSnorm2x16", "PackUnorm4x8", "UnpackUnorm4x8",
		"PackSnorm4x8", "UnpackSnorm4x8",
		"PreciseAdd", "PreciseSub", "PreciseMul", "PreciseDiv", "PreciseFma":
		return true
	}
	return false
}

// --- Type lowering ---

func (c *compiler) gpuTypeName(t types.TypeID) (string, []types.GenericArg, bool) {
	if t == types.NoType || t == types.Poison {
		return "", nil, false
	}
	ty := c.env.Table().Get(t)
	if ty.Kind != types.KNamed || ty.Item == types.NoItem {
		return "", nil, false
	}
	it := c.env.Items().Get(ty.Item)
	if it == nil {
		return "", nil, false
	}
	mod := c.env.Items().Module(it.Module)
	if mod == nil || mod.Path != gpuModPath {
		return "", nil, false
	}
	return c.env.Interner().Str(it.Name), ty.Args, true
}

func (c *compiler) constInt(cid types.ConstID) (int64, bool) {
	if cid == types.NoConst {
		return 0, false
	}
	cv := c.env.Consts().Get(cid)
	if len(cv.Bytes) == 8 {
		return int64(binary.LittleEndian.Uint64(cv.Bytes)), true
	}
	if len(cv.Bytes) == 4 {
		return int64(int32(binary.LittleEndian.Uint32(cv.Bytes))), true
	}
	return 0, false
}

func (c *compiler) constArgInt(a types.ConstArg) (int64, bool) {
	switch a.Kind {
	case types.CAValue:
		return c.constInt(a.Value)
	case types.CASizeOf:
		if a.Type != types.NoType && a.Type != types.Poison {
			return int64(c.typeSize(a.Type)), true
		}
	}
	return 0, false
}

func (c *compiler) constPair(args []types.GenericArg) (uint32, uint32) {
	g, _ := c.constArgInt(args[0].Const)
	b, _ := c.constArgInt(args[1].Const)
	return uint32(g), uint32(b)
}

func (c *compiler) containsResourceOrTokenType(t types.TypeID, seen map[types.TypeID]bool) bool {
	if t == types.NoType || t == types.Poison || seen[t] {
		return false
	}
	seen[t] = true
	tab := c.env.Table()
	ty := tab.Get(t)
	switch ty.Kind {
	case types.KRef, types.KMut, types.KArray, types.KOptional:
		return c.containsResourceOrTokenType(ty.Elem, seen)
	case types.KRecord:
		for _, f := range ty.Fields {
			if c.containsResourceOrTokenType(f.Type, seen) {
				return true
			}
		}
	case types.KNamed:
		if elem, enabled, isWhen := c.gpuWhen(t); isWhen {
			if !enabled {
				return true
			}
			return c.containsResourceOrTokenType(elem, seen)
		}
		if gname, _, ok := c.gpuTypeName(t); ok && (isResourceOrTokenTypeName(gname) || gname == "RayQuery") {
			return true
		}
		it := c.env.Items().Get(ty.Item)
		if it == nil {
			return false
		}
		if sd, ok := it.Decl.(*types.StructDecl); ok {
			for _, f := range sd.Fields {
				if c.containsResourceOrTokenType(c.substFieldType(ty, f.Type), seen) {
					return true
				}
			}
		}
	}
	return false
}

func (c *compiler) typeSize(t types.TypeID) uint32 {
	if l := c.env.Layout(t); l != nil {
		return uint32(l.Shape.Size)
	}
	return c.mod.Types.Get(c.lowerType(t)).Size
}

func (c *compiler) substFieldType(owner *types.Type, ft types.TypeID) types.TypeID {
	if len(owner.Args) == 0 {
		return ft
	}
	return c.substType(ft, owner.Args)
}

func (c *compiler) substType(t types.TypeID, args []types.GenericArg) types.TypeID {
	tab := c.env.Table()
	ty := tab.Get(t)
	switch ty.Kind {
	case types.KParam:
		if int(ty.Index) < len(args) && !args[ty.Index].IsConst {
			return args[ty.Index].Type
		}
	case types.KArray:
		elem := c.substType(ty.Elem, args)
		ln := ty.Len
		if ln.Kind == types.CAParam && int(ln.Param) < len(args) && args[ln.Param].IsConst {
			ln = args[ln.Param].Const
		}
		return tab.Array(ln, elem)
	case types.KOptional:
		return tab.Optional(c.substType(ty.Elem, args))
	case types.KNamed:
		if len(ty.Args) == 0 {
			return t
		}
		na := make([]types.GenericArg, len(ty.Args))
		for i, a := range ty.Args {
			if a.IsConst {
				ca := a.Const
				if ca.Kind == types.CAParam && int(ca.Param) < len(args) && args[ca.Param].IsConst {
					ca = args[ca.Param].Const
				}
				na[i] = types.GenericArg{IsConst: true, Const: ca}
			} else {
				na[i] = types.GenericArg{Type: c.substType(a.Type, args)}
			}
		}
		return tab.Named(ty.Item, na)
	case types.KRecord:
		fs := make([]types.RecordField, len(ty.Fields))
		for i, f := range ty.Fields {
			fs[i] = types.RecordField{Name: f.Name, Type: c.substType(f.Type, args)}
		}
		return tab.Record(fs)
	}
	return t
}

func (c *compiler) lowerType(t types.TypeID) TypeID {
	if id, ok := c.typeMap[t]; ok {
		return id
	}
	tt := c.mod.Types
	if t == types.NoType || t == types.Poison || t == types.Void {
		return tt.Void
	}
	tab := c.env.Table()
	ty := tab.Get(t)
	var id TypeID
	switch ty.Kind {
	case types.KVoid:
		id = tt.Void
	case types.KBool:
		id = tt.Bool
	case types.KFloat:
		id = tt.F32
	case types.KInt, types.KIntPtr:
		if ty.Signed {
			id = tt.I32
		} else {
			id = tt.U32
		}
	case types.KChar:
		id = tt.U32
	case types.KRef, types.KMut:
		// References are substituted in place; return inner type for sizing queries.
		return c.lowerType(ty.Elem)
	case types.KArray:
		elem := c.lowerType(ty.Elem)
		if elem == tt.Void {
			id = tt.Void
			c.typeMap[t] = id
			return id
		}
		n, _ := c.constArgInt(ty.Len)
		if n < 0 {
			n = 0
		}
		stride := c.typeSize(ty.Elem)
		id = tt.Array(elem, uint32(n), stride)
	case types.KOptional:
		elem := c.lowerType(ty.Elem)
		if elem == tt.Void {
			id = tt.Struct(fmt.Sprintf("Opt_%d", len(tt.List)), []StructField{
				{Name: "tag", Type: tt.U32, Offset: 0},
			}, 4, 4)
		} else {
			eSize := tt.Get(elem).Size
			id = tt.Struct(fmt.Sprintf("Opt_%d", len(tt.List)), []StructField{
				{Name: "tag", Type: tt.U32, Offset: 0},
				{Name: "val", Type: elem, Offset: 4},
			}, 4+eSize, 4)
		}
	case types.KRecord:
		in := c.env.Interner()
		lay := c.env.Layout(t)
		fmap := make([]int32, len(ty.Fields))
		fields := make([]StructField, 0, len(ty.Fields))
		var off uint32
		for i, f := range ty.Fields {
			ft := c.lowerType(f.Type)
			if ft == tt.Void {
				fmap[i] = -1
				continue
			}
			fo := off
			if lay != nil && i < len(lay.Fields) {
				fo = uint32(lay.Fields[i].Offset)
			}
			fmap[i] = int32(len(fields))
			fields = append(fields, StructField{Name: in.Str(f.Name), Type: ft, Offset: fo})
			off = fo + tt.Get(ft).Size
		}
		c.structFieldMap[t] = fmap
		if len(fields) == 0 {
			id = tt.Void
			c.typeMap[t] = id
			return id
		}
		sz, al := off, uint32(4)
		if lay != nil {
			sz, al = uint32(lay.Shape.Size), uint32(lay.Shape.Align)
		}
		id = tt.Struct(fmt.Sprintf("Rec_%d", len(tt.List)), fields, sz, al)
	case types.KNamed:
		if elem, enabled, isWhen := c.gpuWhen(t); isWhen {
			if !enabled {
				id = tt.Void
			} else {
				id = c.lowerType(elem)
			}
			c.typeMap[t] = id
			return id
		}
		if gname, _, ok := c.gpuTypeName(t); ok {
			switch gname {
			case "F16":
				id = tt.F16
			case "RayQuery":
				id = tt.RayQuery
			case "Vec2f":
				id = tt.Vec(tt.F32, 2)
			case "Vec3f":
				id = tt.Vec(tt.F32, 3)
			case "Vec4f":
				id = tt.Vec(tt.F32, 4)
			case "Vec2i":
				id = tt.Vec(tt.I32, 2)
			case "Vec3i":
				id = tt.Vec(tt.I32, 3)
			case "Vec4i":
				id = tt.Vec(tt.I32, 4)
			case "Vec2u":
				id = tt.Vec(tt.U32, 2)
			case "Vec3u":
				id = tt.Vec(tt.U32, 3)
			case "Vec4u":
				id = tt.Vec(tt.U32, 4)
			case "Vec2b":
				id = tt.Vec(tt.Bool, 2)
			case "Vec3b":
				id = tt.Vec(tt.Bool, 3)
			case "Vec4b":
				id = tt.Vec(tt.Bool, 4)
			case "Vec2h":
				id = tt.Vec(tt.F16, 2)
			case "Vec3h":
				id = tt.Vec(tt.F16, 3)
			case "Vec4h":
				id = tt.Vec(tt.F16, 4)
			// Compact hardware-unpacked vertex formats map to unpacked vectors in shader code.
			case "Unorm8x2", "Snorm8x2", "Unorm16x2", "Snorm16x2", "Float16x2":
				id = tt.Vec(tt.F32, 2)
			case "Unorm8x4", "Snorm8x4", "Unorm16x4", "Snorm16x4", "Float16x4":
				id = tt.Vec(tt.F32, 4)
			case "Uint8x2":
				id = tt.Vec(tt.U32, 2)
			case "Uint8x4":
				id = tt.Vec(tt.U32, 4)
			case "Sint8x2":
				id = tt.Vec(tt.I32, 2)
			case "Sint8x4":
				id = tt.Vec(tt.I32, 4)
			}
			if id != 0 || gname == "F16" {
				c.typeMap[t] = id
				return id
			}
		}
		it := c.env.Items().Get(ty.Item)
		in := c.env.Interner()
		switch d := it.Decl.(type) {
		case *types.StructDecl:
			lay := c.env.Layout(t)
			fmap := make([]int32, len(d.Fields))
			fields := make([]StructField, 0, len(d.Fields))
			var off uint32
			for i, f := range d.Fields {
				ft := c.substFieldType(ty, f.Type)
				gft := c.lowerType(ft)
				if gft == tt.Void {
					fmap[i] = -1
					continue
				}
				fo := off
				if lay != nil && i < len(lay.Fields) {
					fo = uint32(lay.Fields[i].Offset)
				}
				fname := in.Str(f.Name)
				if fname == "" {
					fname = fmt.Sprintf("f%d", i)
				}
				fmap[i] = int32(len(fields))
				fields = append(fields, StructField{Name: fname, Type: gft, Offset: fo})
				off = fo + tt.Get(gft).Size
			}
			c.structFieldMap[t] = fmap
			if len(fields) == 0 {
				id = tt.Void
				c.typeMap[t] = id
				return id
			}
			sz, al := off, uint32(4)
			if lay != nil {
				sz, al = uint32(lay.Shape.Size), uint32(lay.Shape.Align)
			}
			if sz == 0 {
				sz = 4
			}
			if al == 0 {
				al = 1
			}
			id = tt.Struct(fmt.Sprintf("%s_%d", sanitizeIdent(in.Str(it.Name)), len(tt.List)), fields, sz, al)
		case *types.EnumDecl:
			fields := []StructField{{Name: "tag", Type: tt.U32, Offset: 0}}
			off := uint32(4)
			for vi, v := range d.Variants {
				for fi, f := range v.Fields {
					ft := c.substFieldType(ty, f.Type)
					gft := c.lowerType(ft)
					if gft == tt.Void {
						continue
					}
					fields = append(fields, StructField{
						Name:   fmt.Sprintf("v%d_f%d", vi, fi),
						Type:   gft,
						Offset: off,
					})
					off += tt.Get(gft).Size
				}
			}
			if len(fields) == 1 {
				id = tt.U32
			} else {
				id = tt.Struct(fmt.Sprintf("%s_%d", sanitizeIdent(in.Str(it.Name)), len(tt.List)), fields, off, 4)
			}
		default:
			id = tt.U32
		}
	default:
		id = tt.U32
	}
	c.typeMap[t] = id
	return id
}

func sanitizeIdent(s string) string {
	out := make([]byte, 0, len(s))
	for i := 0; i < len(s); i++ {
		ch := s[i]
		if (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9') || ch == '_' {
			out = append(out, ch)
		} else {
			out = append(out, '_')
		}
	}
	if len(out) == 0 {
		return "S"
	}
	return string(out)
}

func (c *compiler) mustInline(inst *Instance) bool {
	b := inst.Body
	if len(b.Blocks) <= 2 && len(b.Blocks[0].Stmts) <= 12 {
		return true
	}
	for p := uint32(1); p <= b.ParamCount; p++ {
		pt := b.Locals[p].Type
		k := c.env.Table().Kind(pt)
		if k == types.KRef || k == types.KMut {
			return true
		}
		if c.containsResourceOrTokenType(pt, map[types.TypeID]bool{}) {
			return true
		}
	}
	if len(b.Locals) > int(mir.ReturnLocal) && c.containsResourceOrTokenType(b.Locals[mir.ReturnLocal].Type, map[types.TypeID]bool{}) {
		return true
	}
	return false
}

func (fl *funcLower) inlineHelper(sub *Instance, args []mir.Arg, dest mir.Place, sp source.Span) []Stmt {
	sb := sub.Body
	subCFG := analyzeCFG(sb)
	if subCFG.irreducible {
		fl.c.err(diag.E1306, sp, fmt.Sprintf("GPU helper `%s` contains an irreducible loop", sub.Name))
		return nil
	}
	subFL := &funcLower{
		c:             fl.c,
		mod:           fl.mod,
		fn:            fl.fn,
		body:          sb,
		cfg:           subCFG,
		isEntry:       false,
		locals:        make([]localBinding, len(sb.Locals)),
		aliasAssigned: make([]bool, len(sb.Locals)),
		inlined:       true,
	}
	var setup []Stmt
	for i, a := range args {
		p := uint32(i + 1)
		if int(p) >= len(subFL.locals) {
			break
		}
		if (a.Operand.Kind == mir.OpCopy || a.Operand.Kind == mir.OpMove) && a.Operand.Place.Proj.Len == 0 {
			callerLB := fl.locals[a.Operand.Place.Local]
			if callerLB.kind == localBindResource || callerLB.kind == localBindWorkgroup ||
				callerLB.kind == localBindImmediate || callerLB.kind == localBindToken ||
				callerLB.kind == localBindRef || callerLB.kind == localBindRayQuery {
				subFL.locals[p] = callerLB
				continue
			}
		}
		if fl.c.lowerType(sb.Locals[p].Type) == fl.mod.Types.Void {
			subFL.locals[p] = localBinding{kind: localBindNone}
			continue
		}
		val := fl.lowerOperand(a.Operand)
		lid := fl.addTempLocal("_arg", val.Type)
		setup = append(setup, Stmt{Kind: StAssign, Span: sp, LHS: LValue{Local: lid}, RHS: val})
		subFL.locals[p] = localBinding{kind: localBindValue, local: lid}
	}
	subFL.initNonParamLocals()

	retMkT := sb.Locals[mir.ReturnLocal].Type
	retLocal := LocalID(0xffffffff)
	if retMkT != types.Void && fl.body.PlaceType(dest) != types.Void && fl.c.lowerType(retMkT) != fl.mod.Types.Void {
		retLocal = fl.addTempLocal("_inret", fl.c.lowerType(retMkT))
	}
	var inlined []Stmt
	if subCFG.needsInlineExitLoop() {
		exitFrame := &loopFrame{
			exit:         inlineExitBlock,
			isInlineExit: true,
		}
		body := subFL.emitRegion(subCFG.resolve(mir.EntryBlock), mir.NoBlock, []*loopFrame{exitFrame}, retLocal, true)
		body = append(body, Stmt{Kind: StBreak, Span: sp})
		inlined = []Stmt{{Kind: StLoop, Span: sp, Body: body}}
	} else {
		inlined = subFL.emitRegion(subCFG.resolve(mir.EntryBlock), mir.NoBlock, nil, retLocal, true)
	}
	out := append(setup, inlined...)
	if retLocal != LocalID(0xffffffff) {
		out = append(out, fl.assignDest(dest, &Expr{Kind: ExLocal, Type: fl.fn.Locals[retLocal].Type, Local: retLocal}, sp)...)
	}
	return out
}

func (c *compiler) ensureHelperFunc(inst *Instance) uint32 {
	if idx, ok := c.helperFunc[inst.Symbol]; ok {
		return idx
	}
	sb := inst.Body
	retT := c.lowerType(sb.Locals[mir.ReturnLocal].Type)
	fn := &Func{
		Name:    fmt.Sprintf("h_%d_%s", len(c.mod.Funcs), sanitizeIdent(c.env.Interner().Str(c.env.Items().Get(inst.Item).Name))),
		RetType: retT,
	}
	idx := uint32(len(c.mod.Funcs))
	c.mod.Funcs = append(c.mod.Funcs, fn)
	c.helperFunc[inst.Symbol] = idx
	subCFG := analyzeCFG(sb)
	if subCFG.irreducible {
		c.err(diag.E1306, c.mod.Span, fmt.Sprintf("GPU helper `%s` contains an irreducible loop", inst.Name))
		return idx
	}
	fl := &funcLower{
		c:             c,
		mod:           c.mod,
		fn:            fn,
		body:          sb,
		cfg:           subCFG,
		isEntry:       false,
		locals:        make([]localBinding, len(sb.Locals)),
		aliasAssigned: make([]bool, len(sb.Locals)),
	}
	in := c.env.Interner()
	for p := uint32(1); p <= sb.ParamCount; p++ {
		pt := c.lowerType(sb.Locals[p].Type)
		pname := in.Str(sb.Locals[p].Name)
		if pname == "" {
			pname = fmt.Sprintf("p%d", p)
		}
		lid := LocalID(len(fn.Locals))
		fn.Locals = append(fn.Locals, Local{Name: sanitizeIdent(pname), Type: pt, IsParam: true})
		fn.Params = append(fn.Params, lid)
		fl.locals[p] = localBinding{kind: localBindValue, local: lid}
	}
	fl.initNonParamLocals()
	fn.Body = fl.emitRegion(subCFG.resolve(mir.EntryBlock), mir.NoBlock, nil, LocalID(0xffffffff), false)
	return idx
}
