// Why: `gpu.When[const Enabled: bool, T]` specialization, `gpu var`
// thread-private global collection, dead MIR local filtering, and constant
// byte decoding are isolated here to keep lower.go and intrinsics.go well
// below the 1,200-line file limit.
//
// What: compiler.gpuWhen, compiler.mapStructField, compiler.ensurePrivateVar,
// compiler.decodeConstVal / decodeConstBytes, liveMIRLocals, and
// funcLower.lowerWhenIntrinsic.
//
// How: unwraps enabled `gpu.When[true, T]` transparently, omits disabled
// `gpu.When[false, T]` (reporting E1301 if `.Get`/`.Set`/`.Some` reaches live
// GPUIR), lowers `gpu var` references into `Module.Privates` with decoded
// constant initializers, and filters out unreferenced MIR locals left behind
// by monomorphization dead-branch pruning.

package gpuir

import (
	"encoding/binary"
	"fmt"
	"math"

	"mk/internal/diag"
	"mk/internal/mir"
	"mk/internal/source"
	"mk/internal/types"
)

// gpuWhen reports whether t is `std.gpu.When[Enabled, T]`.
// In GPUIR all types are concrete (post-mono), so Enabled is always known.
func (c *compiler) gpuWhen(t types.TypeID) (elem types.TypeID, enabled bool, ok bool) {
	gname, gargs, isGPU := c.gpuTypeName(t)
	if !isGPU || gname != "When" || len(gargs) != 2 || !gargs[0].IsConst || gargs[1].IsConst {
		return types.NoType, false, false
	}
	elem = gargs[1].Type
	if gargs[0].Const.Kind == types.CAValue && gargs[0].Const.Value != types.NoConst {
		cv := c.env.Consts().Get(gargs[0].Const.Value)
		if len(cv.Bytes) > 0 && cv.Bytes[0] != 0 {
			return elem, true, true
		}
	}
	return elem, false, true
}

// unwrapGPUWhen repeatedly peels nested concrete `std.gpu.When[Enabled, T]`
// wrappers. Returns (types.NoType, false) if any wrapper has Enabled == false.
func (c *compiler) unwrapGPUWhen(t types.TypeID) (types.TypeID, bool) {
	cur := t
	for depth := 0; depth < 32; depth++ {
		elem, enabled, isWhen := c.gpuWhen(cur)
		if !isWhen {
			return cur, true
		}
		if !enabled {
			return types.NoType, false
		}
		cur = elem
	}
	return cur, true
}

// mapStructField translates a Mk struct/record field index into its lowered
// GPUIR field index after omitting zero-sized `When[false, T]` fields.
// Returns (0, false) when the field was omitted.
func (c *compiler) mapStructField(mkT types.TypeID, mkField uint32) (uint32, bool) {
	c.lowerType(mkT)
	if fmap, ok := c.structFieldMap[mkT]; ok {
		if int(mkField) >= len(fmap) {
			return 0, false
		}
		mapped := fmap[mkField]
		if mapped < 0 {
			return 0, false
		}
		return uint32(mapped), true
	}
	return mkField, true
}

// ensurePrivateVar interns a `gpu var` declaration into Module.Privates and
// returns its PrivateVar ID.
func (c *compiler) ensurePrivateVar(it *types.Item, gd *types.GlobalDecl) uint32 {
	if pid, ok := c.privMap[it.ID]; ok {
		return pid
	}
	gt := c.lowerType(gd.Type)
	var initExpr *Expr
	if gd.HasValue && gd.Value != types.NoConst {
		initExpr = c.decodeConstVal(gd.Type, gd.Value)
	} else {
		initExpr = &Expr{Kind: ExZero, Type: gt}
	}
	pid := uint32(len(c.mod.Privates))
	name := sanitizeIdent(c.env.Interner().Str(it.Name))
	if name == "" {
		name = fmt.Sprintf("priv_%d", pid)
	}
	c.mod.Privates = append(c.mod.Privates, PrivateVar{
		ID:   pid,
		Name: name,
		Type: gt,
		Init: initExpr,
	})
	c.privMap[it.ID] = pid
	return pid
}

// liveMIRLocals returns a bitset of MIR locals actually referenced by live
// blocks in cfg.rpo so dead RayQuery / F16 locals inside pruned const-bool
// branches never pollute GPUIR locals or inferred shader capabilities.
func liveMIRLocals(b *mir.Body, cfg *cfgInfo) []bool {
	live := make([]bool, len(b.Locals))
	mark := func(l mir.LocalID) {
		if int(l) < len(live) {
			live[l] = true
		}
	}
	markPlace := func(p mir.Place) {
		mark(p.Local)
		for _, pr := range b.Proj(p) {
			if pr.Kind == mir.ProjIndex {
				mark(mir.LocalID(pr.A))
			}
		}
	}
	markOp := func(o mir.Operand) {
		if o.Kind == mir.OpCopy || o.Kind == mir.OpMove {
			markPlace(o.Place)
		}
	}
	if len(b.Locals) > int(mir.ReturnLocal) && b.Locals[mir.ReturnLocal].Type != types.Void {
		mark(mir.ReturnLocal)
	}
	for _, bid := range cfg.rpo {
		blk := &b.Blocks[bid]
		for si := range blk.Stmts {
			st := &blk.Stmts[si]
			if st.Kind != mir.StAssign {
				continue
			}
			markPlace(st.Place)
			rv := &st.Rvalue
			markOp(rv.A)
			markOp(rv.B)
			if rv.Kind == mir.RvRef || rv.Kind == mir.RvSlice || rv.Kind == mir.RvLen || rv.Kind == mir.RvDiscriminant {
				markPlace(rv.Place)
			}
			if rv.Kind == mir.RvAggregate {
				for _, op := range b.Operands[rv.Ops.Start:rv.Ops.End()] {
					markOp(op)
				}
			}
		}
		t := &blk.Term
		switch t.Kind {
		case mir.TermSwitch:
			markOp(t.On)
		case mir.TermCall, mir.TermTailCall:
			markPlace(t.Dest)
			if t.Callee.Kind == mir.CallValue {
				markOp(t.Callee.Value)
			}
			for _, a := range b.Args[t.Args.Start:t.Args.End()] {
				markOp(a.Operand)
			}
		case mir.TermPanic:
			if t.HasMsg {
				markOp(t.Msg)
			}
		}
	}
	return live
}

// lowerWhenIntrinsic lowers std.gpu.When[Enabled, T].{IsPresent,None,Some,Get,Set}.
func (fl *funcLower) lowerWhenIntrinsic(method string, t *mir.Terminator, args []mir.Arg, sp source.Span) ([]Stmt, bool) {
	tt := fl.mod.Types
	gargs := fl.body.GenericArgs[t.Callee.Fn.Args.Start:t.Callee.Fn.Args.End()]
	if len(gargs) != 2 || !gargs[0].IsConst || gargs[1].IsConst {
		fl.c.err(diag.E1301, sp, "gpu.When."+method+" requires concrete generic arguments")
		return nil, true
	}
	enabled := false
	if gargs[0].Const.Kind == types.CAValue && gargs[0].Const.Value != types.NoConst {
		cv := fl.c.env.Consts().Get(gargs[0].Const.Value)
		enabled = len(cv.Bytes) > 0 && cv.Bytes[0] != 0
	}

	switch method {
	case "IsPresent":
		var bit uint64
		if enabled {
			bit = 1
		}
		return fl.assignDest(t.Dest, &Expr{Kind: ExConst, Type: tt.Bool, Bits: bit}, sp), true

	case "None":
		if enabled {
			fl.c.err(diag.E1301, sp, "`gpu.When[true, ...].None()` reached in live GPU code")
			return nil, true
		}
		return nil, true

	case "Some":
		if !enabled {
			fl.c.err(diag.E1301, sp, "`gpu.When[false, ...].Some()` reached in live GPU code (guard with `if Enabled { ... }`)")
			return nil, true
		}
		if len(args) > 0 && (args[0].Operand.Kind == mir.OpCopy || args[0].Operand.Kind == mir.OpMove) && args[0].Operand.Place.Proj.Len == 0 {
			src := fl.locals[args[0].Operand.Place.Local]
			if src.kind == localBindResource || src.kind == localBindWorkgroup ||
				src.kind == localBindImmediate || src.kind == localBindToken ||
				src.kind == localBindRef || src.kind == localBindRayQuery {
				if t.Dest.Proj.Len == 0 {
					fl.bindAlias(t.Dest.Local, src, sp)
					return nil, true
				}
			}
		}
		val := fl.lowerOperand(args[0].Operand)
		return fl.assignDest(t.Dest, val, sp), true

	case "Get":
		if !enabled {
			fl.c.err(diag.E1301, sp, "`gpu.When[false, ...].Get()` reached in live GPU code (guard with `if Enabled { ... }`)")
			return nil, true
		}
		if len(args) > 0 && (args[0].Operand.Kind == mir.OpCopy || args[0].Operand.Kind == mir.OpMove) && args[0].Operand.Place.Proj.Len == 0 {
			lb := fl.locals[args[0].Operand.Place.Local]
			switch lb.kind {
			case localBindResource, localBindWorkgroup, localBindImmediate, localBindToken, localBindRayQuery:
				if t.Dest.Proj.Len == 0 {
					fl.bindAlias(t.Dest.Local, lb, sp)
					return nil, true
				}
			case localBindRef:
				switch lb.refKind {
				case localBindResource, localBindWorkgroup, localBindImmediate, localBindToken:
					if t.Dest.Proj.Len == 0 {
						fl.bindAlias(t.Dest.Local, localBinding{kind: lb.refKind, id: lb.refID}, sp)
						return nil, true
					}
				case localBindRayQuery:
					if t.Dest.Proj.Len == 0 {
						fl.bindAlias(t.Dest.Local, localBinding{kind: localBindRayQuery, local: lb.ref.Local}, sp)
						return nil, true
					}
				case localBindValue:
					ex := fl.lvalueToExpr(lb.ref)
					return fl.assignDest(t.Dest, ex, sp), true
				}
			case localBindValue:
				ex := fl.lvalueToExpr(LValue{Local: lb.local})
				return fl.assignDest(t.Dest, ex, sp), true
			}
		}
		return fl.assignDest(t.Dest, &Expr{Kind: ExZero, Type: fl.c.lowerType(gargs[1].Type)}, sp), true

	case "Set":
		if !enabled {
			fl.c.err(diag.E1301, sp, "`gpu.When[false, ...].Set()` reached in live GPU code (guard with `if Enabled { ... }`)")
			return nil, true
		}
		if len(args) < 2 {
			return nil, true
		}
		val := fl.lowerOperand(args[1].Operand)
		if (args[0].Operand.Kind == mir.OpCopy || args[0].Operand.Kind == mir.OpMove) && args[0].Operand.Place.Proj.Len == 0 {
			lb := fl.locals[args[0].Operand.Place.Local]
			if lb.kind == localBindRef && lb.refKind == localBindValue {
				return []Stmt{{Kind: StAssign, Span: sp, LHS: lb.ref, RHS: val}}, true
			}
			if lb.kind == localBindValue {
				return []Stmt{{Kind: StAssign, Span: sp, LHS: LValue{Local: lb.local}, RHS: val}}, true
			}
		}
		return nil, true
	}
	return nil, false
}

// decodeConstVal decodes a compile-time ConstID into a GPUIR constant Expr.
func (c *compiler) decodeConstVal(mkT types.TypeID, cid types.ConstID) *Expr {
	if cid == types.NoConst {
		return &Expr{Kind: ExZero, Type: c.lowerType(mkT)}
	}
	cv := c.env.Consts().Get(cid)
	return c.decodeConstBytes(mkT, cv.Bytes, 0)
}

func (c *compiler) decodeConstBytes(mkT types.TypeID, data []byte, off int) *Expr {
	tt := c.mod.Types
	if elem, enabled, isWhen := c.gpuWhen(mkT); isWhen {
		if !enabled {
			return &Expr{Kind: ExZero, Type: tt.Void}
		}
		return c.decodeConstBytes(elem, data, off)
	}
	gt := c.lowerType(mkT)
	if gt == tt.Void {
		return &Expr{Kind: ExZero, Type: tt.Void}
	}
	tab := c.env.Table()
	ty := tab.Get(mkT)
	switch ty.Kind {
	case types.KBool:
		v := uint64(0)
		if off < len(data) && data[off] != 0 {
			v = 1
		}
		return &Expr{Kind: ExConst, Type: tt.Bool, Bits: v}
	case types.KFloat:
		if ty.Bits == 32 && off+4 <= len(data) {
			return &Expr{Kind: ExConst, Type: tt.F32, Bits: uint64(binary.LittleEndian.Uint32(data[off:]))}
		}
		if ty.Bits == 64 && off+8 <= len(data) {
			f := float32(math.Float64frombits(binary.LittleEndian.Uint64(data[off:])))
			return &Expr{Kind: ExConst, Type: tt.F32, Bits: uint64(math.Float32bits(f))}
		}
	case types.KInt, types.KIntPtr:
		var bits uint64
		sz := int(ty.Bits / 8)
		if ty.Kind == types.KIntPtr {
			sz = 8
		}
		if sz == 1 && off < len(data) {
			if ty.Signed {
				bits = uint64(uint32(int32(int8(data[off]))))
			} else {
				bits = uint64(data[off])
			}
		} else if sz == 2 && off+2 <= len(data) {
			u := binary.LittleEndian.Uint16(data[off:])
			if ty.Signed {
				bits = uint64(uint32(int32(int16(u))))
			} else {
				bits = uint64(u)
			}
		} else if sz == 4 && off+4 <= len(data) {
			bits = uint64(binary.LittleEndian.Uint32(data[off:]))
		} else if sz == 8 && off+8 <= len(data) {
			bits = uint64(uint32(binary.LittleEndian.Uint64(data[off:])))
		}
		return &Expr{Kind: ExConst, Type: gt, Bits: bits}
	case types.KArray:
		n, _ := c.constArgInt(ty.Len)
		stride := int(c.typeSize(ty.Elem))
		elems := make([]*Expr, n)
		for i := 0; i < int(n); i++ {
			elems[i] = c.decodeConstBytes(ty.Elem, data, off+i*stride)
		}
		return &Expr{Kind: ExConstruct, Type: gt, Args: elems}
	case types.KRecord:
		lay := c.env.Layout(mkT)
		var args []*Expr
		for i, f := range ty.Fields {
			if _, live := c.mapStructField(mkT, uint32(i)); !live {
				continue
			}
			fo := 0
			if lay != nil && i < len(lay.Fields) {
				fo = int(lay.Fields[i].Offset)
			}
			args = append(args, c.decodeConstBytes(f.Type, data, off+fo))
		}
		return &Expr{Kind: ExConstruct, Type: gt, Args: args}
	case types.KNamed:
		if gname, _, ok := c.gpuTypeName(mkT); ok && gname == "F16" {
			if off+2 <= len(data) {
				return &Expr{Kind: ExConst, Type: tt.F16, Bits: uint64(binary.LittleEndian.Uint16(data[off:]))}
			}
		}
		it := c.env.Items().Get(ty.Item)
		if sd, ok := it.Decl.(*types.StructDecl); ok {
			lay := c.env.Layout(mkT)
			var args []*Expr
			for i, f := range sd.Fields {
				if _, live := c.mapStructField(mkT, uint32(i)); !live {
					continue
				}
				ft := c.substFieldType(ty, f.Type)
				fo := 0
				if lay != nil && i < len(lay.Fields) {
					fo = int(lay.Fields[i].Offset)
				}
				args = append(args, c.decodeConstBytes(ft, data, off+fo))
			}
			return &Expr{Kind: ExConstruct, Type: gt, Args: args}
		}
		if _, ok := it.Decl.(*types.EnumDecl); ok && tt.Get(gt).Kind == TyU32 {
			var v uint32
			sz := c.typeSize(mkT)
			switch {
			case sz == 1 && off < len(data):
				v = uint32(data[off])
			case sz == 2 && off+2 <= len(data):
				v = uint32(binary.LittleEndian.Uint16(data[off:]))
			case off+4 <= len(data):
				v = binary.LittleEndian.Uint32(data[off:])
			case off < len(data):
				v = uint32(data[off])
			}
			return &Expr{Kind: ExConst, Type: tt.U32, Bits: uint64(v)}
		}
	}
	return &Expr{Kind: ExZero, Type: gt}
}
