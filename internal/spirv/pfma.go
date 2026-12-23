// Why: Vulkan GPUs frequently execute hardware FP32 GLSL.std.450 Fma in
// flush-to-zero / denorm-are-zero (FTZ/DAZ) mode unless DenormPreserve 32 is
// supported and requested, breaking bit-exact IEEE-754 single-rounding FMA on
// subnormal inputs, intermediates, and outputs.
//
// What: buildPreciseFmaFunc(tt *gpuir.TypeTable) *gpuir.Func constructing a
// pure 32-bit integer IEEE-754 binary32 fmaf(a, b, c) helper identical to
// internal/hlsl's _mk_pfma.
//
// How: lowers to standard gpuir statements/expressions (OpBitcast, GLSLFindUMsb,
// 32-bit u32/i32 arithmetic) emitted via emitter.emitFuncDef only when a module
// actually calls gpu.PreciseFma (MathFma with Precise=true).

package spirv

import "mk/internal/gpuir"

func buildPreciseFmaFunc(tt *gpuir.TypeTable) *gpuir.Func {
	fn := &gpuir.Func{
		Name:    "_mk_pfma",
		RetType: tt.F32,
	}
	addLocal := func(name string, tid gpuir.TypeID, isParam bool) gpuir.LocalID {
		id := gpuir.LocalID(len(fn.Locals))
		fn.Locals = append(fn.Locals, gpuir.Local{Name: name, Type: tid, IsParam: isParam})
		if isParam {
			fn.Params = append(fn.Params, id)
		}
		return id
	}

	// Parameters: (a: f32, b: f32, c: f32)
	pA := addLocal("a", tt.F32, true)
	pB := addLocal("b", tt.F32, true)
	pC := addLocal("c", tt.F32, true)

	// Locals
	ba := addLocal("ba", tt.U32, false)
	bb := addLocal("bb", tt.U32, false)
	bc := addLocal("bc", tt.U32, false)
	sa := addLocal("sa", tt.U32, false)
	sb := addLocal("sb", tt.U32, false)
	sc := addLocal("sc", tt.U32, false)
	ea := addLocal("ea", tt.U32, false)
	eb := addLocal("eb", tt.U32, false)
	ec := addLocal("ec", tt.U32, false)
	ma := addLocal("ma", tt.U32, false)
	mb := addLocal("mb", tt.U32, false)
	mc := addLocal("mc", tt.U32, false)
	ps := addLocal("ps", tt.U32, false)
	az := addLocal("az", tt.Bool, false)
	bz := addLocal("bz", tt.Bool, false)
	cz := addLocal("cz", tt.Bool, false)
	expa := addLocal("expa", tt.I32, false)
	expb := addLocal("expb", tt.I32, false)
	pa := addLocal("pa", tt.U32, false)
	pb := addLocal("pb", tt.U32, false)
	sTmp := addLocal("s", tt.U32, false)
	a0 := addLocal("a0", tt.U32, false)
	a1 := addLocal("a1", tt.U32, false)
	b0 := addLocal("b0", tt.U32, false)
	b1 := addLocal("b1", tt.U32, false)
	p00 := addLocal("p00", tt.U32, false)
	p01 := addLocal("p01", tt.U32, false)
	p10 := addLocal("p10", tt.U32, false)
	p11 := addLocal("p11", tt.U32, false)
	mid := addLocal("mid", tt.U32, false)
	plo := addLocal("plo", tt.U32, false)
	phi := addLocal("phi", tt.U32, false)
	pe := addLocal("pe", tt.I32, false)
	ph := addLocal("ph", tt.U32, false)
	pl := addLocal("pl", tt.U32, false)
	m := addLocal("m", tt.U32, false)
	ze := addLocal("ze", tt.I32, false)
	mc24 := addLocal("mc24", tt.U32, false)
	zs := addLocal("zs", tt.U32, false)
	zh := addLocal("zh", tt.U32, false)
	zl := addLocal("zl", tt.U32, false)
	ts := addLocal("ts", tt.U32, false)
	te := addLocal("te", tt.I32, false)
	th := addLocal("th", tt.U32, false)
	tl := addLocal("tl", tt.U32, false)
	sh := addLocal("sh", tt.U32, false)
	zax := addLocal("zax", tt.U32, false)
	zay := addLocal("zay", tt.U32, false)
	k := addLocal("k", tt.U32, false)
	lost := addLocal("lost", tt.U32, false)
	lo := addLocal("lo", tt.U32, false)
	hi := addLocal("hi", tt.U32, false)
	cb := addLocal("cb", tt.U32, false)
	nz := addLocal("nz", tt.U32, false)
	nx := addLocal("nx", tt.U32, false)
	ny := addLocal("ny", tt.U32, false)
	nsh := addLocal("nsh", tt.U32, false)
	tie := addLocal("tie", tt.Bool, false)

	// Expression helpers
	loc := func(id gpuir.LocalID) *gpuir.Expr {
		return &gpuir.Expr{Kind: gpuir.ExLocal, Type: fn.Locals[id].Type, Local: id}
	}
	u32c := func(v uint32) *gpuir.Expr { return &gpuir.Expr{Kind: gpuir.ExConst, Type: tt.U32, Bits: uint64(v)} }
	i32c := func(v int32) *gpuir.Expr {
		return &gpuir.Expr{Kind: gpuir.ExConst, Type: tt.I32, Bits: uint64(uint32(v))}
	}
	bin := func(op gpuir.BinOp, typ gpuir.TypeID, a, b *gpuir.Expr) *gpuir.Expr {
		return &gpuir.Expr{Kind: gpuir.ExBinary, Type: typ, BinOp: op, A: a, B: b}
	}
	uAdd := func(a, b *gpuir.Expr) *gpuir.Expr { return bin(gpuir.BinAdd, tt.U32, a, b) }
	uSub := func(a, b *gpuir.Expr) *gpuir.Expr { return bin(gpuir.BinSub, tt.U32, a, b) }
	uMul := func(a, b *gpuir.Expr) *gpuir.Expr { return bin(gpuir.BinMul, tt.U32, a, b) }
	uAnd := func(a, b *gpuir.Expr) *gpuir.Expr { return bin(gpuir.BinBitAnd, tt.U32, a, b) }
	uOr := func(a, b *gpuir.Expr) *gpuir.Expr { return bin(gpuir.BinBitOr, tt.U32, a, b) }
	uXor := func(a, b *gpuir.Expr) *gpuir.Expr { return bin(gpuir.BinBitXor, tt.U32, a, b) }
	uShl := func(a, b *gpuir.Expr) *gpuir.Expr { return bin(gpuir.BinShl, tt.U32, a, b) }
	uShr := func(a, b *gpuir.Expr) *gpuir.Expr { return bin(gpuir.BinShr, tt.U32, a, b) }
	iAdd := func(a, b *gpuir.Expr) *gpuir.Expr { return bin(gpuir.BinAdd, tt.I32, a, b) }
	iSub := func(a, b *gpuir.Expr) *gpuir.Expr { return bin(gpuir.BinSub, tt.I32, a, b) }
	eq := func(a, b *gpuir.Expr) *gpuir.Expr { return bin(gpuir.BinEq, tt.Bool, a, b) }
	ne := func(a, b *gpuir.Expr) *gpuir.Expr { return bin(gpuir.BinNe, tt.Bool, a, b) }
	lt := func(a, b *gpuir.Expr) *gpuir.Expr { return bin(gpuir.BinLt, tt.Bool, a, b) }
	gt := func(a, b *gpuir.Expr) *gpuir.Expr { return bin(gpuir.BinGt, tt.Bool, a, b) }
	ge := func(a, b *gpuir.Expr) *gpuir.Expr { return bin(gpuir.BinGe, tt.Bool, a, b) }
	lAnd := func(a, b *gpuir.Expr) *gpuir.Expr { return bin(gpuir.BinLogAnd, tt.Bool, a, b) }
	lOr := func(a, b *gpuir.Expr) *gpuir.Expr { return bin(gpuir.BinLogOr, tt.Bool, a, b) }
	selU := func(cond, t, f *gpuir.Expr) *gpuir.Expr {
		return &gpuir.Expr{Kind: gpuir.ExSelect, Type: tt.U32, A: cond, B: t, C: f}
	}
	f2u := func(x *gpuir.Expr) *gpuir.Expr {
		return &gpuir.Expr{Kind: gpuir.ExCast, Type: tt.U32, CastOp: gpuir.BitcastF32ToU32, A: x}
	}
	u2f := func(x *gpuir.Expr) *gpuir.Expr {
		return &gpuir.Expr{Kind: gpuir.ExCast, Type: tt.F32, CastOp: gpuir.BitcastU32ToF32, A: x}
	}
	u2i := func(x *gpuir.Expr) *gpuir.Expr {
		return &gpuir.Expr{Kind: gpuir.ExCast, Type: tt.I32, CastOp: gpuir.CastU32ToI32, A: x}
	}
	i2u := func(x *gpuir.Expr) *gpuir.Expr {
		return &gpuir.Expr{Kind: gpuir.ExCast, Type: tt.U32, CastOp: gpuir.CastI32ToU32, A: x}
	}
	msb := func(x *gpuir.Expr) *gpuir.Expr {
		return &gpuir.Expr{Kind: gpuir.ExMath, Type: tt.U32, MathOp: gpuir.MathFirstBitHigh, Args: []*gpuir.Expr{x}}
	}
	sticky := func(x *gpuir.Expr) *gpuir.Expr { return selU(ne(x, u32c(0)), u32c(1), u32c(0)) }
	set := func(id gpuir.LocalID, rhs *gpuir.Expr) gpuir.Stmt {
		return gpuir.Stmt{Kind: gpuir.StAssign, LHS: gpuir.LValue{Local: id}, RHS: rhs}
	}
	retBits := func(bits *gpuir.Expr) gpuir.Stmt {
		return gpuir.Stmt{Kind: gpuir.StReturn, HasVal: true, Value: u2f(bits)}
	}
	ifS := func(cond *gpuir.Expr, then []gpuir.Stmt, els ...gpuir.Stmt) gpuir.Stmt {
		return gpuir.Stmt{Kind: gpuir.StIf, Cond: cond, Then: then, Else: els}
	}

	body := []gpuir.Stmt{
		set(ba, f2u(loc(pA))),
		set(bb, f2u(loc(pB))),
		set(bc, f2u(loc(pC))),
		set(sa, uShr(loc(ba), u32c(31))),
		set(sb, uShr(loc(bb), u32c(31))),
		set(sc, uShr(loc(bc), u32c(31))),
		set(ea, uAnd(uShr(loc(ba), u32c(23)), u32c(0xFF))),
		set(eb, uAnd(uShr(loc(bb), u32c(23)), u32c(0xFF))),
		set(ec, uAnd(uShr(loc(bc), u32c(23)), u32c(0xFF))),
		set(ma, uAnd(loc(ba), u32c(0x7FFFFF))),
		set(mb, uAnd(loc(bb), u32c(0x7FFFFF))),
		set(mc, uAnd(loc(bc), u32c(0x7FFFFF))),
		// NaN inputs
		ifS(
			lOr(lOr(lAnd(eq(loc(ea), u32c(0xFF)), ne(loc(ma), u32c(0))),
				lAnd(eq(loc(eb), u32c(0xFF)), ne(loc(mb), u32c(0)))),
				lAnd(eq(loc(ec), u32c(0xFF)), ne(loc(mc), u32c(0)))),
			[]gpuir.Stmt{retBits(u32c(0x7FC00000))},
		),
		set(ps, uXor(loc(sa), loc(sb))),
		set(az, lAnd(eq(loc(ea), u32c(0)), eq(loc(ma), u32c(0)))),
		set(bz, lAnd(eq(loc(eb), u32c(0)), eq(loc(mb), u32c(0)))),
		set(cz, lAnd(eq(loc(ec), u32c(0)), eq(loc(mc), u32c(0)))),
		// Inf in a or b
		ifS(lOr(eq(loc(ea), u32c(0xFF)), eq(loc(eb), u32c(0xFF))), []gpuir.Stmt{
			ifS(lOr(loc(az), loc(bz)), []gpuir.Stmt{retBits(u32c(0x7FC00000))}),
			ifS(lAnd(eq(loc(ec), u32c(0xFF)), ne(loc(ps), loc(sc))), []gpuir.Stmt{retBits(u32c(0x7FC00000))}),
			retBits(uOr(uShl(loc(ps), u32c(31)), u32c(0x7F800000))),
		}),
		// Inf in c
		ifS(eq(loc(ec), u32c(0xFF)), []gpuir.Stmt{
			retBits(uOr(uShl(loc(sc), u32c(31)), u32c(0x7F800000))),
		}),
		// Zero in a or b
		ifS(lOr(loc(az), loc(bz)), []gpuir.Stmt{
			ifS(loc(cz), []gpuir.Stmt{retBits(uShl(uAnd(loc(ps), loc(sc)), u32c(31)))}),
			retBits(loc(bc)),
		}),
		// Normalize a
		ifS(eq(loc(ea), u32c(0)), []gpuir.Stmt{
			set(sTmp, uSub(u32c(23), msb(loc(ma)))),
			set(expa, iSub(i32c(1), u2i(loc(sTmp)))),
			set(pa, uShl(loc(ma), loc(sTmp))),
		},
			set(expa, u2i(loc(ea))),
			set(pa, uOr(loc(ma), u32c(0x800000))),
		),
		// Normalize b
		ifS(eq(loc(eb), u32c(0)), []gpuir.Stmt{
			set(sTmp, uSub(u32c(23), msb(loc(mb)))),
			set(expb, iSub(i32c(1), u2i(loc(sTmp)))),
			set(pb, uShl(loc(mb), loc(sTmp))),
		},
			set(expb, u2i(loc(eb))),
			set(pb, uOr(loc(mb), u32c(0x800000))),
		),
		// Exact 48-bit product pa * pb in (phi, plo)
		set(a0, uAnd(loc(pa), u32c(0xFFFF))),
		set(a1, uShr(loc(pa), u32c(16))),
		set(b0, uAnd(loc(pb), u32c(0xFFFF))),
		set(b1, uShr(loc(pb), u32c(16))),
		set(p00, uMul(loc(a0), loc(b0))),
		set(p01, uMul(loc(a0), loc(b1))),
		set(p10, uMul(loc(a1), loc(b0))),
		set(p11, uMul(loc(a1), loc(b1))),
		set(mid, uAdd(uAdd(loc(p01), loc(p10)), uShr(loc(p00), u32c(16)))),
		set(plo, uOr(uAnd(loc(p00), u32c(0xFFFF)), uShl(loc(mid), u32c(16)))),
		set(phi, uAdd(loc(p11), uShr(loc(mid), u32c(16)))),
		set(pe, iSub(iAdd(loc(expa), loc(expb)), i32c(126))),
		// Normalize product to bit 62 (bit 30 of ph)
		ifS(ne(uAnd(loc(phi), u32c(0x8000)), u32c(0)), []gpuir.Stmt{
			set(ph, uOr(uShl(loc(phi), u32c(15)), uShr(loc(plo), u32c(17)))),
			set(pl, uShl(loc(plo), u32c(15))),
		},
			set(ph, uOr(uShl(loc(phi), u32c(16)), uShr(loc(plo), u32c(16)))),
			set(pl, uShl(loc(plo), u32c(16))),
			set(pe, iSub(loc(pe), i32c(1))),
		),
		// Handle c == 0 vs c != 0
		ifS(loc(cz), []gpuir.Stmt{
			set(pe, iSub(loc(pe), i32c(1))),
			set(m, uOr(loc(ph), sticky(loc(pl)))),
		},
			// Normalize c
			ifS(eq(loc(ec), u32c(0)), []gpuir.Stmt{
				set(sTmp, uSub(u32c(23), msb(loc(mc)))),
				set(ze, iSub(i32c(1), u2i(loc(sTmp)))),
				set(mc24, uShl(loc(mc), loc(sTmp))),
			},
				set(ze, u2i(loc(ec))),
				set(mc24, uOr(loc(mc), u32c(0x800000))),
			),
			set(zs, loc(sc)),
			set(zh, uShl(loc(mc24), u32c(7))),
			set(zl, u32c(0)),
			// Swap so |p| >= |z|
			ifS(lOr(lt(loc(pe), loc(ze)), lAnd(eq(loc(pe), loc(ze)), lt(loc(ph), loc(zh)))), []gpuir.Stmt{
				set(ts, loc(ps)), set(ps, loc(zs)), set(zs, loc(ts)),
				set(te, loc(pe)), set(pe, loc(ze)), set(ze, loc(te)),
				set(th, loc(ph)), set(ph, loc(zh)), set(zh, loc(th)),
				set(tl, loc(pl)), set(pl, loc(zl)), set(zl, loc(tl)),
			}),
			// Exact cancellation -> +0.0
			ifS(lAnd(lAnd(ne(loc(ps), loc(zs)), eq(loc(pe), loc(ze))),
				lAnd(eq(loc(ph), loc(zh)), eq(loc(pl), loc(zl)))), []gpuir.Stmt{
				retBits(u32c(0)),
			}),
			// shr64_sticky((zh, zl), uint(pe - ze)) -> (zax, zay)
			set(sh, i2u(iSub(loc(pe), loc(ze)))),
			ifS(eq(loc(sh), u32c(0)), []gpuir.Stmt{
				set(zax, loc(zh)),
				set(zay, loc(zl)),
			}, ifS(ge(loc(sh), u32c(64)), []gpuir.Stmt{
				set(zax, u32c(0)),
				set(zay, sticky(uOr(loc(zh), loc(zl)))),
			}, ifS(ge(loc(sh), u32c(32)), []gpuir.Stmt{
				set(k, uSub(loc(sh), u32c(32))),
				ifS(eq(loc(k), u32c(0)), []gpuir.Stmt{
					set(lost, loc(zl)),
				},
					set(lost, uOr(loc(zl), uAnd(loc(zh), uSub(uShl(u32c(1), loc(k)), u32c(1))))),
				),
				set(zax, u32c(0)),
				set(zay, uOr(uShr(loc(zh), loc(k)), sticky(loc(lost)))),
			},
				set(lost, uAnd(loc(zl), uSub(uShl(u32c(1), loc(sh)), u32c(1)))),
				set(zax, uShr(loc(zh), loc(sh))),
				set(zay, uOr(uOr(uShr(loc(zl), loc(sh)), uShl(loc(zh), uSub(u32c(32), loc(sh)))), sticky(loc(lost)))),
			))),
			// Add or subtract
			ifS(eq(loc(ps), loc(zs)), []gpuir.Stmt{
				set(lo, uAdd(loc(pl), loc(zay))),
				set(cb, selU(lt(loc(lo), loc(pl)), u32c(1), u32c(0))),
				set(hi, uAdd(uAdd(loc(ph), loc(zax)), loc(cb))),
				ifS(eq(uShr(loc(hi), u32c(31)), u32c(0)), []gpuir.Stmt{
					set(pe, iSub(loc(pe), i32c(1))),
					set(m, uOr(loc(hi), sticky(loc(lo)))),
				},
					set(m, uOr(uShr(loc(hi), u32c(1)), sticky(uOr(uAnd(loc(hi), u32c(1)), loc(lo))))),
				),
			},
				set(lo, uSub(loc(pl), loc(zay))),
				set(cb, selU(lt(loc(pl), loc(zay)), u32c(1), u32c(0))),
				set(hi, uSub(uSub(loc(ph), loc(zax)), loc(cb))),
				ifS(eq(loc(hi), u32c(0)), []gpuir.Stmt{
					set(nz, uAdd(u32c(32), uSub(u32c(31), msb(loc(lo))))),
				},
					set(nz, uSub(u32c(31), msb(loc(hi)))),
				),
				set(pe, iSub(loc(pe), u2i(loc(nz)))),
				// shl64((hi, lo), nz - 1) -> (nx, ny)
				set(nsh, uSub(loc(nz), u32c(1))),
				ifS(eq(loc(nsh), u32c(0)), []gpuir.Stmt{
					set(nx, loc(hi)),
					set(ny, loc(lo)),
				}, ifS(ge(loc(nsh), u32c(32)), []gpuir.Stmt{
					set(nx, uShl(loc(lo), uSub(loc(nsh), u32c(32)))),
					set(ny, u32c(0)),
				},
					set(nx, uOr(uShl(loc(hi), loc(nsh)), uShr(loc(lo), uSub(u32c(32), loc(nsh))))),
					set(ny, uShl(loc(lo), loc(nsh))),
				)),
				set(m, uOr(loc(nx), sticky(loc(ny)))),
			),
		),
		// Overflow check
		ifS(lOr(gt(loc(pe), i32c(253)), lAnd(eq(loc(pe), i32c(253)), eq(uShr(uAdd(loc(m), u32c(0x40)), u32c(31)), u32c(1)))), []gpuir.Stmt{
			retBits(uOr(uShl(loc(ps), u32c(31)), u32c(0x7F800000))),
		}),
		// Subnormal / underflow shift
		ifS(lt(loc(pe), i32c(0)), []gpuir.Stmt{
			set(nsh, i2u(iSub(i32c(0), loc(pe)))),
			ifS(ge(loc(nsh), u32c(31)), []gpuir.Stmt{
				set(m, u32c(1)),
			},
				set(lost, uAnd(loc(m), uSub(uShl(u32c(1), loc(nsh)), u32c(1)))),
				set(m, uOr(uShr(loc(m), loc(nsh)), sticky(loc(lost)))),
			),
			set(pe, i32c(0)),
		}),
		// Round-to-nearest-even and pack
		set(tie, eq(uAnd(loc(m), u32c(0x7F)), u32c(0x40))),
		set(m, uShr(uAdd(loc(m), u32c(0x40)), u32c(7))),
		ifS(loc(tie), []gpuir.Stmt{
			set(m, uAnd(loc(m), u32c(0xFFFFFFFE))),
		}),
		ifS(eq(loc(m), u32c(0)), []gpuir.Stmt{
			set(pe, i32c(0)),
		}),
		retBits(uAdd(uAdd(uShl(loc(ps), u32c(31)), uShl(i2u(loc(pe)), u32c(23))), loc(m))),
	}

	fn.Body = body
	return fn
}
