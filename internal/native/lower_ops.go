// Why: statements, places, operands, unary/binary arithmetic, and string
// comparisons make up the core expression lowering of the direct x86-64 dev
// backend.
//
// What: fnEmit.emitAssign, placeAddrReg, load/store/copy/zero helpers, operand
// loaders, checked unary/binary arithmetic, and string comparison.
//
// How: places compute addresses into a caller-chosen GP register (preserving all
// other live registers using R10/R11 scratch), scalar values pass through
// RAX/RDX or XMM0/XMM1, and checked operations branch to cold panic traps.

package native

import (
	"mk/internal/mir"
	"mk/internal/source"
	"mk/internal/types"
)

func (fe *fnEmit) operandType(o mir.Operand) types.TypeID {
	switch o.Kind {
	case mir.OpCopy, mir.OpMove:
		return fe.b.PlaceType(o.Place)
	case mir.OpConst, mir.OpImm:
		return o.Type
	}
	return types.Void
}

// placeAddrReg computes the runtime address of p into dst (clobbering only dst, R10, R11).
func (fe *fnEmit) placeAddrReg(p mir.Place, dst Reg) {
	a, g := fe.a, fe.pe
	sl := fe.locals[p.Local]
	curT := sl.t
	if sl.size == 0 {
		a.movImm64(dst, uint64(max(sl.align, 1)))
	} else {
		fe.leaLocal(dst, p.Local)
	}
	var variant []types.FieldLayout
	for _, st := range fe.b.Proj(p) {
		switch st.Kind {
		case mir.ProjField:
			if variant == nil && g.tt.Kind(curT) == types.KArray {
				es, _ := g.sizeAlign(st.Type)
				off := uint64(st.A) * es
				if off != 0 {
					fe.addConst64(dst, off)
				}
				break
			}
			fields := variant
			if fields == nil {
				fields = g.fieldsOf(curT)
			}
			off := fields[st.A].Offset
			if off != 0 {
				fe.addConst64(dst, off)
			}
			variant = nil
		case mir.ProjDeref:
			a.movLoad(8, dst, dst, 0)
			variant = nil
		case mir.ProjIndex:
			idxSlot := fe.locals[st.A]
			ir := g.reprOf(idxSlot.t)
			if l, ok := fe.cacheLocal(mir.LocalPlace(mir.LocalID(st.A))); ok {
				fe.loadLocalGP(l, R10, ir.bytes, ir.signed && ir.bytes < 8)
			} else if ir.signed && ir.bytes < 8 {
				a.movsxLoad(ir.bytes, R10, RBP, -idxSlot.off)
			} else {
				a.movLoad(ir.bytes, R10, RBP, -idxSlot.off)
			}
			if g.tt.Get(curT).IsSliceLike() {
				a.movLoad(8, dst, dst, 0)
			}
			es, _ := g.sizeAlign(st.Type)
			if es > 0 {
				a.movImm64(R11, es)
				a.imulRR(64, R10, R11)
				a.addRR(dst, R10)
			}
			variant = nil
		case mir.ProjDowncast:
			variant = fe.downcast(curT, st)
		}
		curT = st.Type
	}
}

func (fe *fnEmit) addConst64(dst Reg, off uint64) {
	if off == 0 {
		return
	}
	if off <= 0x7FFFFFFF {
		fe.a.addImm(dst, int32(off))
		return
	}
	fe.a.movImm64(R11, off)
	fe.a.addRR(dst, R11)
}

func (fe *fnEmit) downcast(t types.TypeID, st mir.Projection) []types.FieldLayout {
	g := fe.pe
	ty := g.tt.Get(t)
	switch st.Sel {
	case mir.SelSome:
		if ty.Kind == types.KOptional && types.NicheOptional(g.tt.Kind(ty.Elem)) {
			return []types.FieldLayout{{Offset: 0, Type: ty.Elem}}
		}
		return g.layout(t).Variants[1].Fields
	case mir.SelOk:
		return g.layout(t).Variants[0].Fields
	case mir.SelEnum:
		return g.layout(t).Variants[st.A].Fields
	case mir.SelCase:
		code := uint64(g.errorCode(types.ItemID(st.A)))
		for _, v := range g.layout(t).Variants {
			if v.Discr == code {
				return v.Fields
			}
		}
	case mir.SelErr:
		return nil
	}
	source.ICEf(fe.spanOf(fe.span), "native: downcast selector %d", st.Sel)
	return nil
}

// loadScalarOperand evaluates scalar operand o into RAX (or XMM0 when o is float).
func (fe *fnEmit) loadScalarOperand(o mir.Operand, dst Reg) {
	a, g := fe.a, fe.pe
	t := fe.operandType(o)
	r := g.reprOf(t)
	if r.kind == rZero {
		return
	}
	switch o.Kind {
	case mir.OpImm:
		if r.class == sFloat {
			a.movImm64(dst, o.Bits)
			if dst == RAX {
				a.movXMMFromGP(r.bytes == 8, XMM0, dst)
			}
		} else {
			a.movImm64(dst, o.Bits)
		}
	case mir.OpConst:
		cv := g.consts.Get(o.Const)
		if r.class == sPtr || r.class == sRaw {
			if len(cv.Relocs) == 1 {
				rl := cv.Relocs[0]
				if rl.Kind == types.RelocData {
					sym := g.constSym(rl.Data)
					a.leaSym(dst, sym, g.symRelocKind(sym), 0)
				} else {
					fi := g.funcIndex(rl.Fn.Item, rl.Fn.Args)
					sym := g.unit.Funcs[fi].Symbol
					g.markExtern(sym)
					a.leaSym(dst, sym, g.symRelocKind(sym), 0)
				}
				return
			}
			var bits uint64
			if len(cv.Bytes) >= 8 {
				bits = types.LoadUint(cv.Bytes, 8)
			}
			if bits == 0 && r.class == sPtr {
				if sz, al := g.sizeAlign(r.pointee); sz == 0 {
					bits = uint64(max(al, 1))
				}
			}
			a.movImm64(dst, bits)
			return
		}
		bits := types.LoadUint(cv.Bytes, r.bytes)
		a.movImm64(dst, bits)
		if r.class == sFloat && dst == RAX {
			a.movXMMFromGP(r.bytes == 8, XMM0, dst)
		}
	case mir.OpCopy, mir.OpMove:
		if l, ok := fe.cacheLocal(o.Place); ok {
			if r.class == sFloat {
				fe.loadLocalXMM(l, XMM0, r.bytes == 8)
			} else {
				fe.loadLocalGP(l, dst, r.bytes, false)
			}
			return
		}
		fe.placeAddrReg(o.Place, dst)
		if r.class == sFloat {
			a.movXMMLoad(r.bytes == 8, XMM0, dst, 0)
		} else {
			a.movLoad(r.bytes, dst, dst, 0)
		}
	}
}

// storeOperandToSlot stores any operand (scalar or aggregate) to [base + disp].
func (fe *fnEmit) storeOperandToSlot(o mir.Operand, base Reg, disp int32) {
	a, g := fe.a, fe.pe
	t := fe.operandType(o)
	r := g.reprOf(t)
	if r.kind == rZero {
		return
	}
	if r.kind == rScalar {
		fe.loadScalarOperand(o, RAX)
		switch {
		case base == RBP && fe.tempDisp(disp, r.bytes) && r.class == sFloat:
			fe.storeTempXMM(r.bytes == 8, disp, XMM0)
		case base == RBP && fe.tempDisp(disp, r.bytes):
			fe.storeTempGP(r.bytes, disp, RAX)
		case r.class == sFloat:
			a.movXMMStore(r.bytes == 8, base, disp, XMM0)
		default:
			a.movStore(r.bytes, base, disp, RAX)
		}
		return
	}
	// Aggregate operand: OpConst or OpCopy/OpMove.
	a.lea(RDI, base, disp)
	switch o.Kind {
	case mir.OpConst:
		sym := g.constSym(o.Const)
		a.leaSym(RSI, sym, g.symRelocKind(sym), 0)
	case mir.OpCopy, mir.OpMove:
		fe.placeAddrReg(o.Place, RSI)
	}
	fe.copyBytes(RDI, 0, RSI, 0, r.size)
}

func (fe *fnEmit) copyBytes(dstBase Reg, dstDisp int32, srcBase Reg, srcDisp int32, size uint64) {
	if size == 0 {
		return
	}
	a := fe.a
	if size <= 32 {
		off := uint64(0)
		for off+8 <= size {
			a.movLoad(8, R10, srcBase, srcDisp+int32(off))
			a.movStore(8, dstBase, dstDisp+int32(off), R10)
			off += 8
		}
		if off+4 <= size {
			a.movLoad(4, R10, srcBase, srcDisp+int32(off))
			a.movStore(4, dstBase, dstDisp+int32(off), R10)
			off += 4
		}
		if off+2 <= size {
			a.movLoad(2, R10, srcBase, srcDisp+int32(off))
			a.movStore(2, dstBase, dstDisp+int32(off), R10)
			off += 2
		}
		if off < size {
			a.movLoad(1, R10, srcBase, srcDisp+int32(off))
			a.movStore(1, dstBase, dstDisp+int32(off), R10)
		}
		return
	}
	if dstBase != RDI || dstDisp != 0 {
		a.lea(RDI, dstBase, dstDisp)
	}
	if srcBase != RSI || srcDisp != 0 {
		a.lea(RSI, srcBase, srcDisp)
	}
	a.movImm64(RCX, size)
	a.repMovsb()
}

func (fe *fnEmit) zeroBytes(base Reg, disp int32, size uint64) {
	if size == 0 {
		return
	}
	a := fe.a
	if size <= 32 {
		off := uint64(0)
		for off+8 <= size {
			a.movStoreImm(8, base, disp+int32(off), 0)
			off += 8
		}
		if off+4 <= size {
			a.movStoreImm(4, base, disp+int32(off), 0)
			off += 4
		}
		if off+2 <= size {
			a.movStoreImm(2, base, disp+int32(off), 0)
			off += 2
		}
		if off < size {
			a.movStoreImm(1, base, disp+int32(off), 0)
		}
		return
	}
	a.lea(RDI, base, disp)
	a.xorRR32(RAX, RAX)
	a.movImm64(RCX, size)
	a.repStosb()
}

func (fe *fnEmit) emitAssign(dst mir.Place, rv *mir.Rvalue) error {
	a, g := fe.a, fe.pe
	dt := fe.b.PlaceType(dst)
	dr := g.reprOf(dt)

	switch rv.Kind {
	case mir.RvUse:
		if dr.kind == rZero {
			return nil
		}
		if dr.kind == rScalar {
			fe.loadScalarOperand(rv.A, RAX)
			if dr.class == sFloat {
				fe.storeResultXMM(dst, dr.bytes == 8)
			} else {
				fe.storeResultGP(dst, dr.bytes, false)
			}
			return nil
		}
		// Copy aggregate safely via temp if source & dest could alias.
		if rv.A.Kind != mir.OpConst && (rv.A.Place.Local == dst.Local || placeHasDerefOrIndex(fe.b, dst) || placeHasDerefOrIndex(fe.b, rv.A.Place)) {
			tmp := fe.allocTemp(dr.size, dr.align)
			fe.storeOperandToSlot(rv.A, RBP, -tmp)
			fe.placeAddrReg(dst, RDI)
			a.lea(RSI, RBP, -tmp)
			fe.copyBytes(RDI, 0, RSI, 0, dr.size)
			return nil
		}
		fe.placeAddrReg(dst, RDI)
		switch rv.A.Kind {
		case mir.OpConst:
			sym := g.constSym(rv.A.Const)
			a.leaSym(RSI, sym, g.symRelocKind(sym), 0)
		default:
			fe.placeAddrReg(rv.A.Place, RSI)
		}
		fe.copyBytes(RDI, 0, RSI, 0, dr.size)

	case mir.RvRef:
		fe.placeAddrReg(rv.Place, RAX)
		fe.storeResultGP(dst, 8, false)

	case mir.RvFnRef:
		args := fe.b.GenericArgs[rv.Fn.Args.Start:rv.Fn.Args.End()]
		fi := g.funcIndex(rv.Fn.Item, args)
		sym := g.unit.Funcs[fi].Symbol
		g.markExtern(sym)
		a.leaSym(RAX, sym, g.symRelocKind(sym), 0)
		fe.storeResultGP(dst, 8, false)

	case mir.RvGlobalRef:
		sym := g.globalSym(rv.Item)
		a.leaSym(RAX, sym, g.symRelocKind(sym), 0)
		fe.storeResultGP(dst, 8, false)

	case mir.RvConstRef:
		cd := g.items.Get(rv.Item).Decl.(*types.ConstDecl)
		return fe.emitAssign(dst, &mir.Rvalue{Kind: mir.RvUse, A: mir.Const(dt, cd.Value), Type: dt})

	case mir.RvSizeOf:
		sz, _ := g.sizeAlign(rv.Type)
		fe.storeImmScalar(dst, dr, sz)

	case mir.RvAlignOf:
		_, al := g.sizeAlign(rv.Type)
		fe.storeImmScalar(dst, dr, uint64(al))

	case mir.RvFieldCount:
		n := uint64(len(g.fieldsOf(rv.Type)))
		fe.storeImmScalar(dst, dr, n)

	case mir.RvTypeIs:
		eq := uint64(0)
		if g.tt.Get(rv.Type) == g.tt.Get(g.bTypeParam(fe.b, rv.Param)) {
			eq = 1
		}
		fe.storeImmScalar(dst, dr, eq)

	case mir.RvFieldName:
		names := g.fieldNames(rv.Type)
		name := ""
		if int(rv.Field.Index) < len(names) {
			name = names[rv.Field.Index]
		}
		sym := g.strLitSym(name)
		a.leaSym(RSI, sym, g.symRelocKind(sym), 0)
		fe.placeAddrReg(dst, RDI)
		fe.copyBytes(RDI, 0, RSI, 0, 16)

	case mir.RvConstArg:
		cv := g.consts.Get(rv.Len.Value)
		bits := types.LoadUint(cv.Bytes, len(cv.Bytes))
		fe.storeImmScalar(dst, dr, bits)

	case mir.RvLen:
		fe.placeAddrReg(rv.Place, RSI)
		srcT := fe.b.PlaceType(rv.Place)
		if ty := g.tt.Get(srcT); ty.Kind == types.KArray {
			cv := g.consts.Get(ty.Len.Value)
			fe.storeImmScalar(dst, dr, types.LoadUint(cv.Bytes, len(cv.Bytes)))
			return nil
		}
		a.movLoad(8, RAX, RSI, 8)
		fe.storeResultGP(dst, 8, false)

	case mir.RvDiscriminant:
		fe.emitDiscriminant(dst, rv.Place)

	case mir.RvSlice:
		fe.emitSlice(dst, rv)

	case mir.RvUnary:
		fe.emitUnary(dst, dr, rv)

	case mir.RvBinary:
		fe.emitBinary(dst, dr, rv)

	case mir.RvCast:
		fe.emitCast(dst, dt, dr, rv)

	case mir.RvAggregate:
		fe.emitAggregate(dst, dt, dr, rv)

	case mir.RvRepeat:
		fe.emitRepeat(dst, dt, dr, rv)

	case mir.RvZero:
		if dr.kind == rZero {
			return nil
		}
		fe.placeAddrReg(dst, RDI)
		fe.zeroBytes(RDI, 0, dr.size)
	}
	return nil
}

func (g *packEmit) bTypeParam(b *mir.Body, idx uint32) types.TypeID {
	if int(idx) < len(b.GenericArgs) {
		return b.GenericArgs[idx].Type
	}
	return types.Void
}

func (fe *fnEmit) storeImmScalar(dst mir.Place, dr *repr, val uint64) {
	if dr.kind == rZero {
		return
	}
	fe.a.movImm64(RAX, val)
	fe.storeResultGP(dst, dr.bytes, false)
}

func (fe *fnEmit) emitUnary(dst mir.Place, dr *repr, rv *mir.Rvalue) {
	a, g := fe.a, fe.pe
	at := fe.operandType(rv.A)
	ar := g.reprOf(at)
	fe.loadScalarOperand(rv.A, RAX)
	switch rv.Un {
	case mir.Neg:
		if ar.class == sFloat {
			// Flip sign bit in XMM0 via GP xor!
			if ar.bytes == 4 {
				a.movGPFromXMM(false, RAX, XMM0)
				a.movImm64(RCX, 0x80000000)
				a.aluRR(32, 0x31, RAX, RCX)
				a.movXMMFromGP(false, XMM0, RAX)
			} else {
				a.movGPFromXMM(true, RAX, XMM0)
				a.movImm64(RCX, 0x8000000000000000)
				a.xorRR(RAX, RCX)
				a.movXMMFromGP(true, XMM0, RAX)
			}
			fe.storeResultXMM(dst, ar.bytes == 8)
			return
		}
		bits := ar.bytes * 8
		if !g.cfg.NoOverflowChecks {
			if !ar.signed {
				a.testRR(bits, RAX, RAX)
				fe.trapIf(CCNE, types.PanicOverflow)
			} else {
				a.negR(bits, RAX)
				fe.trapIf(CCO, types.PanicOverflow)
			}
		} else {
			a.negR(bits, RAX)
		}
	case mir.Not:
		a.aluImm(8, 6, RAX, 1) // xor al, 1
	case mir.BitNot:
		a.notR(ar.bytes*8, RAX)
	}
	fe.storeResultGP(dst, dr.bytes, false)
}

func (fe *fnEmit) emitBinary(dst mir.Place, dr *repr, rv *mir.Rvalue) {
	a, g := fe.a, fe.pe
	at := fe.operandType(rv.A)
	ar := g.reprOf(at)
	if g.tt.Kind(at) == types.KStr {
		fe.emitStrCompare(dst, rv.Bin, rv.A, rv.B)
		return
	}
	if ar.class == sFloat {
		fe.emitFloatBinary(dst, rv.Bin, rv.A, rv.B, ar)
		return
	}

	// Stage left in tmp, load right into RCX, load left into RAX.
	bTmp := fe.allocTemp(8, 8)
	fe.storeOperandToSlot(rv.B, RBP, -bTmp)
	fe.loadScalarOperand(rv.A, RAX)
	a.movLoad(ar.bytes, RCX, RBP, -bTmp)

	bits := ar.bytes * 8
	op := rv.Bin
	if op.IsCompare() {
		a.cmpRR(bits, RAX, RCX)
		a.setcc(intCondCC(op, ar.signed && ar.class == sInt), RAX)
		a.extZ(8, RAX, RAX)
		fe.storeResultGP(dst, 1, true)
		return
	}

	checked := !g.cfg.NoOverflowChecks
	switch op {
	case mir.Add, mir.AddWrap, mir.AddNoWrap:
		a.aluRR(bits, 0x01, RAX, RCX)
		if op == mir.Add && checked {
			fe.trapIf(overflowCC(ar.signed), types.PanicOverflow)
		}
	case mir.Sub, mir.SubWrap, mir.SubNoWrap:
		a.aluRR(bits, 0x29, RAX, RCX)
		if op == mir.Sub && checked {
			fe.trapIf(overflowCC(ar.signed), types.PanicOverflow)
		}
	case mir.Mul, mir.MulWrap, mir.MulNoWrap:
		if op == mir.Mul && checked {
			a.mul1(bits, ar.signed, RCX)
			fe.trapIf(overflowCC(ar.signed), types.PanicOverflow)
		} else {
			if bits == 8 {
				a.mul1(8, ar.signed, RCX)
			} else {
				a.imulRR(bits, RAX, RCX)
			}
		}
	case mir.BitAnd:
		a.aluRR(bits, 0x21, RAX, RCX)
	case mir.BitOr:
		a.aluRR(bits, 0x09, RAX, RCX)
	case mir.BitXor:
		a.aluRR(bits, 0x31, RAX, RCX)
	case mir.Div, mir.Rem:
		fe.emitDivRem(op == mir.Div, ar, bits)
	case mir.Shl, mir.Shr:
		br := g.reprOf(fe.operandType(rv.B))
		// Check shift amount >= bits (treating signed negative shift as huge unsigned >= bits).
		if br.signed && br.bytes < 8 {
			a.movsxLoad(br.bytes, RCX, RBP, -bTmp)
		} else {
			a.movLoad(br.bytes, RCX, RBP, -bTmp)
		}
		a.cmpImm(64, RCX, int32(bits))
		fe.trapIf(CCAE, types.PanicShiftAmount)
		switch {
		case op == mir.Shl:
			a.shiftCL(bits, 4, RAX)
		case ar.signed:
			a.shiftCL(bits, 7, RAX)
		default:
			a.shiftCL(bits, 5, RAX)
		}
	}
	fe.storeResultGP(dst, dr.bytes, false)
}

func overflowCC(signed bool) CC {
	if signed {
		return CCO
	}
	return CCB // CF=1 (unsigned carry/borrow/high-mul bits set)
}

func intCondCC(op mir.BinOp, signed bool) CC {
	switch op {
	case mir.Eq:
		return CCE
	case mir.Ne:
		return CCNE
	case mir.Lt:
		if signed {
			return CCL
		}
		return CCB
	case mir.Le:
		if signed {
			return CCLE
		}
		return CCBE
	case mir.Gt:
		if signed {
			return CCG
		}
		return CCA
	default:
		if signed {
			return CCGE
		}
		return CCAE
	}
}

func (fe *fnEmit) emitDivRem(isDiv bool, ar *repr, bits int) {
	a := fe.a
	a.testRR(bits, RCX, RCX)
	fe.trapIf(CCE, types.PanicDivideByZero)
	if ar.signed {
		minVal := uint64(1) << uint(bits-1)
		a.movImm64(R11, minVal)
		a.cmpRR(bits, RAX, R11)
		notMin := a.newLabel()
		a.jcc(CCNE, notMin)
		a.cmpImm(bits, RCX, -1)
		fe.trapIf(CCE, types.PanicDivideByZero)
		a.bind(notMin)
	}
	dbits := bits
	if dbits < 32 {
		// Zero/sign extend both operands to 32 bits to avoid 8/16-bit AH/DX rules.
		if ar.signed {
			a.extS(bits, RAX, RAX)
			a.extS(bits, RCX, RCX)
		} else {
			a.extZ(bits, RAX, RAX)
			a.extZ(bits, RCX, RCX)
		}
		dbits = 32
	}
	if ar.signed {
		if dbits == 64 {
			a.cqo()
		} else {
			a.cdq()
		}
	} else {
		a.xorRR32(RDX, RDX)
	}
	a.div1(dbits, ar.signed, RCX)
	if !isDiv {
		a.movRR(RAX, RDX)
	}
}

func (fe *fnEmit) emitFloatBinary(dst mir.Place, op mir.BinOp, oa, ob mir.Operand, ar *repr) {
	a := fe.a
	f64 := ar.bytes == 8
	if op == mir.Rem {
		fe.emitFloatRem(dst, oa, ob, f64)
		return
	}
	tmpB := fe.allocTemp(8, 8)
	fe.storeOperandToSlot(ob, RBP, -tmpB)
	fe.loadScalarOperand(oa, RAX)
	a.movXMMLoad(f64, XMM1, RBP, -tmpB)
	if op.IsCompare() {
		a.ucomis(f64, XMM0, XMM1)
		if op == mir.Ne {
			// FUNE: ZF=0 or PF=1 (NaN) -> setne || setp
			a.setcc(CCNE, RAX)
			a.setcc(CCP, RCX)
			a.aluRR(8, 0x09, RAX, RCX)
		} else {
			// Ordered compares: require !PF (ordered) and condition. For Gt/Ge,
			// ucomisd clears PF on ordered and sets CF=0,ZF=0 (CCA) or CF=0 (CCAE)!
			// For Lt/Le, swap XMM0 <-> XMM1 so we reuse CCA/CCAE (no PF bug!).
			switch op {
			case mir.Eq:
				a.setcc(CCE, RAX)
				a.setcc(CCNP, RCX)
				a.aluRR(8, 0x21, RAX, RCX)
			case mir.Gt:
				a.setcc(CCA, RAX)
			case mir.Ge:
				a.setcc(CCAE, RAX)
			case mir.Lt:
				a.ucomis(f64, XMM1, XMM0)
				a.setcc(CCA, RAX)
			case mir.Le:
				a.ucomis(f64, XMM1, XMM0)
				a.setcc(CCAE, RAX)
			}
		}
		a.extZ(8, RAX, RAX)
		fe.storeResultGP(dst, 1, true)
		return
	}
	var sseOp byte
	switch op {
	case mir.Add:
		sseOp = 0x58
	case mir.Sub:
		sseOp = 0x5C
	case mir.Mul:
		sseOp = 0x59
	case mir.Div:
		sseOp = 0x5E
	}
	a.sseBin(f64, sseOp, XMM0, XMM1)
	fe.storeResultXMM(dst, f64)
}

func (fe *fnEmit) emitFloatRem(dst mir.Place, oa, ob mir.Operand, f64 bool) {
	k := keyRem64
	if !f64 {
		k = keyRem32
	}
	id, ok := fe.pe.items.ByKey(k)
	if !ok {
		source.ICEf(fe.spanOf(fe.span), "native: missing runtime entry %s", k)
	}
	fi := fe.pe.funcIndex(id, nil)
	fe.pe.markExtern(fe.pe.unit.Funcs[fi].Symbol)
	tmpB := fe.allocTemp(8, 8)
	fe.storeOperandToSlot(ob, RBP, -tmpB)
	fe.loadScalarOperand(oa, RAX)
	fe.a.movXMMLoad(f64, XMM1, RBP, -tmpB)
	if fe.win {
		fe.needOut(32)
	}
	fe.a.callSym(fe.pe.unit.Funcs[fi].Symbol)
	fe.storeResultXMM(dst, f64)
}

func (fe *fnEmit) emitStrCompare(dst mir.Place, op mir.BinOp, oa, ob mir.Operand) {
	a := fe.a
	sa := fe.allocTemp(16, 8)
	sb := fe.allocTemp(16, 8)
	fe.storeOperandToSlot(oa, RBP, -sa)
	fe.storeOperandToSlot(ob, RBP, -sb)
	fe.pe.markExtern("memcmp")
	if fe.win {
		fe.needOut(32)
	}
	a.movLoad(8, R10, RBP, -sa+8) // la
	a.movLoad(8, R11, RBP, -sb+8) // lb

	if op == mir.Eq || op == mir.Ne {
		falseLbl, done := a.newLabel(), a.newLabel()
		a.cmpRR(64, R10, R11)
		a.jcc(CCNE, falseLbl)
		if fe.win {
			a.movLoad(8, RCX, RBP, -sa)
			a.movLoad(8, RDX, RBP, -sb)
			a.movRR(R8, R10)
		} else {
			a.movLoad(8, RDI, RBP, -sa)
			a.movLoad(8, RSI, RBP, -sb)
			a.movRR(RDX, R10)
		}
		a.callSym("memcmp")
		a.testRR(32, RAX, RAX)
		if op == mir.Eq {
			a.setcc(CCE, RAX)
		} else {
			a.setcc(CCNE, RAX)
		}
		a.jmp(done)
		a.bind(falseLbl)
		if op == mir.Eq {
			a.xorRR32(RAX, RAX)
		} else {
			a.movImm64(RAX, 1)
		}
		a.bind(done)
		fe.storeResultGP(dst, 1, false)
		return
	}

	// Ordering: n = min(la, lb); c = memcmp(pa, pb, n); c == 0 ? cmp(la, lb) : cmp(c, 0).
	a.movRR(RAX, R10)
	a.cmpRR(64, R10, R11)
	keep := a.newLabel()
	a.jcc(CCB, keep)
	a.movRR(RAX, R11)
	a.bind(keep)
	if fe.win {
		a.movLoad(8, RCX, RBP, -sa)
		a.movLoad(8, RDX, RBP, -sb)
		a.movRR(R8, RAX)
	} else {
		a.movLoad(8, RDI, RBP, -sa)
		a.movLoad(8, RSI, RBP, -sb)
		a.movRR(RDX, RAX)
	}
	a.callSym("memcmp")
	useLen, done := a.newLabel(), a.newLabel()
	a.testRR(32, RAX, RAX)
	a.jcc(CCE, useLen)
	a.cmpImm(32, RAX, 0)
	a.setcc(intCondCC(op, true), RAX)
	a.jmp(done)
	a.bind(useLen)
	a.movLoad(8, R10, RBP, -sa+8)
	a.movLoad(8, R11, RBP, -sb+8)
	a.cmpRR(64, R10, R11)
	a.setcc(intCondCC(op, false), RAX)
	a.bind(done)
	a.extZ(8, RAX, RAX)
	fe.storeResultGP(dst, 1, true)
}
