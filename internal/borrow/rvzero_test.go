// Why: mir.RvZero initializes its destination while reading no places and
// holding no loans, and by-value destructuring of a linear struct with Unique
// fields relies on moving one Unique field out of a temporary to consume the
// linear temporary when no Linear field remains.
//
// What: TestRvZeroInitializesAndHoldsNoLoans and
// TestLinearStructTakeUniqueField.
//
// How: hand-built MIR bodies checked through mb.check (Validate + Check +
// fixpoint stability).

package borrow

import (
	"testing"

	"mk/internal/diag"
	"mk/internal/mir"
	"mk/internal/types"
)

func TestRvZeroInitializesAndHoldsNoLoans(t *testing.T) {
	t.Parallel()
	k := newKit(t)
	ri := refI32(k)
	optRef := k.tab.Optional(ri)
	arrT := k.tab.Array(k.lenArg(4), types.U8)

	// Return ?&i32 initialized via RvZero while a local borrow exists and is
	// overwritten by RvZero: RvZero initializes its destination, reads nothing,
	// holds no loans, and kills prior loans on a whole-local overwrite.
	m := k.body(k.sig("ZeroAll", nil, optRef, types.EmptyErrors))
	n := m.user("n", types.I32, true)
	m.set(n, use(imm(types.I32, 1)))
	x := m.user("x", types.I32, false)
	m.set(x, mir.Rvalue{Kind: mir.RvZero, Type: types.I32})
	arr := m.user("arr", arrT, false)
	m.set(arr, mir.Rvalue{Kind: mir.RvZero, Type: arrT})
	// o first borrows n, then is overwritten by RvZero, which must kill the loan.
	o := m.user("o", optRef, true)
	r := m.temp(ri)
	m.set(r, ref(m.local(n)))
	m.set(o, m.agg(mir.AggSome, types.NoItem, optRef, cp(m.local(r))))
	m.end(r)
	m.set(o, mir.Rvalue{Kind: mir.RvZero, Type: optRef})
	// n is now unborrowed and mutable; x and arr are initialized (no E0403).
	m.set(n, mir.Rvalue{Kind: mir.RvBinary, Bin: mir.Add, A: cp(m.local(x)), B: imm(types.I32, 2)})
	m.useRef(m.local(arr), arrT)
	m.set(0, use(cp(m.local(o))))
	m.end(o, arr, x, n)
	m.ret(mir.ExitNormal)
	m.expect(t, m.check(t))
}

func TestLinearStructTakeUniqueField(t *testing.T) {
	t.Parallel()
	t.Run("unique_only_move_consumes", func(t *testing.T) {
		t.Parallel()
		k := newKit(t)
		ms := k.tab.MutSlice(types.U8)
		k.structItem(k.main, "Buf", 0, false, true,
			field("a", ms),
			field("b", ms),
			field("n", types.Int),
		)
		bufT := k.named("Buf")
		m := k.body(k.sig("TakeOne", []types.Param{k.param("s", bufT)}, types.Void, types.EmptyErrors))
		tm := m.temp(bufT)
		m.set(tm, use(mv(m.local(1))))
		a := m.user("a", ms, false)
		m.set(a, use(mv(m.pl(tm, fld(0, ms)))))
		m.end(a, tm)
		m.ret(mir.ExitNormal)
		m.expect(t, m.check(t))
	})

	t.Run("unique_only_discard_temp_consumes", func(t *testing.T) {
		t.Parallel()
		k := newKit(t)
		ms := k.tab.MutSlice(types.U8)
		k.structItem(k.main, "Buf", 0, false, true,
			field("a", ms),
			field("b", ms),
		)
		bufT := k.named("Buf")
		m := k.body(k.sig("DropAll", []types.Param{k.param("s", bufT)}, types.Void, types.EmptyErrors))
		tm := m.temp(bufT)
		m.set(tm, use(mv(m.local(1))))
		drop := m.temp(ms)
		m.set(drop, use(mv(m.pl(tm, fld(0, ms)))))
		m.end(drop, tm)
		m.ret(mir.ExitNormal)
		m.expect(t, m.check(t))
	})

	t.Run("linear_field_still_reports_E0402", func(t *testing.T) {
		t.Parallel()
		k := newKit(t)
		ms := k.tab.MutSlice(types.U8)
		k.structItem(k.main, "WithLin", 0, false, true,
			field("a", ms),
			field("r", k.Res),
		)
		wlT := k.named("WithLin")
		m := k.body(k.sig("LeakRes", []types.Param{k.param("s", wlT)}, types.Void, types.EmptyErrors))
		tm := m.temp(wlT)
		m.set(tm, use(mv(m.local(1))))
		a := m.user("a", ms, false)
		m.set(a, use(mv(m.pl(tm, fld(0, ms)))))
		m.end(a, tm)
		m.ret(mir.ExitNormal)
		m.expect(t, m.check(t), diag.E0402, m.b.Locals[tm].Span)
	})

	t.Run("linear_field_taken_ok", func(t *testing.T) {
		t.Parallel()
		k := newKit(t)
		ms := k.tab.MutSlice(types.U8)
		k.structItem(k.main, "WithLin", 0, false, true,
			field("a", ms),
			field("r", k.Res),
		)
		wlT := k.named("WithLin")
		m := k.body(k.sig("ConsumeBoth", []types.Param{k.param("s", wlT)}, types.Void, types.EmptyErrors))
		tm := m.temp(wlT)
		m.set(tm, use(mv(m.local(1))))
		a := m.user("a", ms, false)
		m.set(a, use(mv(m.pl(tm, fld(0, ms)))))
		r := m.user("r", k.Res, false)
		m.set(r, use(mv(m.pl(tm, fld(1, k.Res)))))
		m.close(r)
		m.end(r, a, tm)
		m.ret(mir.ExitNormal)
		m.expect(t, m.check(t))
	})
}
