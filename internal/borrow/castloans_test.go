// Why: a rvalue that yields its operand's value but not its loans lets the
// borrowed place change or end while the result still points at it, and a
// kind added to mir later would do so unseen.
//
// What: TestRvalueKeepsLoans (every rvalue, aggregate and cast kind over every
// shape of a type that holds a reference), TestRvalueChecksItsOperand (the same
// rvalues of a value that is exclusively borrowed), TestCastKeeps (every cast kind mir
// may ever name), TestWidenedMove and TestWidenedStored (what a widened value
// keeps besides its held set).
//
// How: d = rv over a value that borrows n, then a write of n while d is live,
// which is E0502 when d holds the loan. A kind that yields no operand's value
// stands in noLoans with the reason.

package borrow

import (
	"strings"
	"testing"

	"mk/internal/diag"
	"mk/internal/mir"
	"mk/internal/types"
)

// noLoans names each rvalue kind whose result holds no loan of what it reads,
// and why.
var noLoans = map[mir.RvalueKind]string{
	mir.RvUnary:        "an operator yields a scalar or a vector of them",
	mir.RvBinary:       "an operator yields a scalar, a bool or a vector of them",
	mir.RvLen:          "an int",
	mir.RvDiscriminant: "an integer",
	mir.RvFnRef:        "code, no carrier",
	mir.RvGlobalRef:    "reads no operand; static",
	mir.RvConstRef:     "reads no operand; static",
	mir.RvSizeOf:       "an int",
	mir.RvAlignOf:      "an int",
	mir.RvFieldCount:   "an int",
	mir.RvTypeIs:       "a bool",
	mir.RvFieldName:    "reads no operand; static",
	mir.RvConstArg:     "reads no operand; static",
	mir.RvZero:         "reads no operand; holds no reference",
}

// scalarCasts are the casts whose result is a scalar.
var scalarCasts = map[mir.CastKind]bool{mir.CastLossless: true, mir.CastChecked: true, mir.CastTrunc: true}

// carrierShapes makes a value of each shape that can hold a reference from r,
// a local of type &i32 that borrows n: it returns the local that holds it.
var carrierShapes = []struct {
	name string
	make func(m *mb, n, r mir.LocalID) mir.LocalID
}{
	{"reference", func(m *mb, _, r mir.LocalID) mir.LocalID { return r }},
	{"exclusive reference", func(m *mb, n, _ mir.LocalID) mir.LocalID {
		x := m.temp(m.k.tab.Mut(types.I32))
		m.set(x, mutRef(m.local(n)))
		return x
	}},
	{"optional", func(m *mb, _, r mir.LocalID) mir.LocalID {
		return m.wrap(mir.AggSome, types.NoItem, m.k.tab.Optional(m.typeOf(r)), r)
	}},
	{"result", func(m *mb, _, r mir.LocalID) mir.LocalID { return m.okOf(r) }},
	{"result of an optional", func(m *mb, _, r mir.LocalID) mir.LocalID {
		return m.okOf(m.wrap(mir.AggSome, types.NoItem, m.k.tab.Optional(m.typeOf(r)), r))
	}},
	{"result of a result", func(m *mb, _, r mir.LocalID) mir.LocalID { return m.okOf(m.okOf(r)) }},
	{"array", func(m *mb, _, r mir.LocalID) mir.LocalID {
		return m.wrap(mir.AggArray, types.NoItem, m.k.tab.Array(m.k.lenArg(1), m.typeOf(r)), r)
	}},
	{"slice of references", func(m *mb, _, r mir.LocalID) mir.LocalID {
		a := m.wrap(mir.AggArray, types.NoItem, m.k.tab.Array(m.k.lenArg(1), m.typeOf(r)), r)
		s := m.temp(m.k.tab.Slice(m.typeOf(r)))
		m.set(s, mir.Rvalue{Kind: mir.RvSlice, Borrow: mir.Shared, Place: m.local(a), Loop: mir.NoLoop})
		return s
	}},
	{"record", func(m *mb, _, r mir.LocalID) mir.LocalID {
		return m.wrap(mir.AggRecord, types.NoItem, m.k.tab.Record([]types.RecordField{{Name: m.k.in.Intern("a"), Type: m.typeOf(r)}}), r)
	}},
	{"struct", func(m *mb, _, r mir.LocalID) mir.LocalID {
		return m.wrap(mir.AggStruct, m.k.item("Has"), m.k.named("Has"), r)
	}},
	{"generic struct", func(m *mb, _, r mir.LocalID) mir.LocalID {
		return m.wrap(mir.AggStruct, m.k.item("G"), m.k.named("G", m.typeOf(r)), r)
	}},
	{"view", func(m *mb, _, r mir.LocalID) mir.LocalID {
		return m.wrap(mir.AggStruct, m.k.item("Vw"), m.k.named("Vw"), r)
	}},
	{"enum payload", func(m *mb, _, r mir.LocalID) mir.LocalID {
		return m.wrap(mir.AggEnum, m.k.item("En"), m.k.named("En"), r)
	}},
	{"type parameter", func(m *mb, _, r mir.LocalID) mir.LocalID {
		p := m.temp(m.k.tab.Param(0))
		m.set(p, mir.Rvalue{Kind: mir.RvCast, Cast: mir.CastNarrow, A: cp(m.local(r)), Type: m.k.tab.Param(0)})
		return p
	}},
}

func (m *mb) typeOf(l mir.LocalID) types.TypeID { return m.b.Locals[l].Type }

// whole is the operand that takes the whole of l: a copy of a plain value.
func (m *mb) whole(l mir.LocalID) mir.Operand {
	if m.k.facts(m.typeOf(l)).Kind == types.Plain {
		return cp(m.local(l))
	}
	return mv(m.local(l))
}

// wrap appends `t = agg(x)` into a temporary t of type ty.
func (m *mb) wrap(agg mir.AggKind, item types.ItemID, ty types.TypeID, x mir.LocalID) mir.LocalID {
	t := m.temp(ty)
	m.set(t, m.agg(agg, item, ty, m.whole(x)))
	return t
}

func (m *mb) okOf(x mir.LocalID) mir.LocalID {
	return m.wrap(mir.AggOk, types.NoItem, m.k.tab.ErrorUnion(m.k.errs("A"), m.typeOf(x)), x)
}

// loanKit is a kit with the shapes' declarations.
func loanKit(t *testing.T) *kit {
	k := newKit(t)
	ri := k.tab.Ref(types.I32)
	k.structItem(k.main, "Has", 0, false, false, field("r", ri))
	k.structItem(k.main, "G", 1, false, false, field("x", k.tab.Param(0)))
	k.structItem(k.main, "Vw", 0, true, false, field("r", ri))
	k.enumItem("En", 0, []fieldSpec{field("r", ri)})
	k.plainParams[0] = true
	return k
}

// rvOver is an rvalue over the value in l and the type of its result.
type rvOver struct {
	name string
	ty   types.TypeID
	rv   mir.Rvalue
}

// rvaluesOver is every rvalue of kind kind that takes, borrows or slices the
// value in l.
func rvaluesOver(m *mb, kind mir.RvalueKind, l mir.LocalID) []rvOver {
	tab, ty := m.k.tab, m.typeOf(l)
	switch kind {
	case mir.RvUse:
		return []rvOver{{"use", ty, use(m.whole(l))}}
	case mir.RvRef:
		return []rvOver{{"&", tab.Ref(ty), ref(m.local(l))}, {"mut", tab.Mut(ty), mutRef(m.local(l))}}
	case mir.RvSlice:
		et := tab.Get(ty)
		if et.Kind != types.KSlice && et.Kind != types.KArray {
			return nil
		}
		return []rvOver{{"slice", tab.Slice(et.Elem), mir.Rvalue{Kind: mir.RvSlice, Borrow: mir.Shared, Place: m.local(l), Loop: mir.NoLoop}}}
	case mir.RvRepeat:
		if m.k.facts(ty).Kind != types.Plain {
			return nil
		}
		n := m.k.lenArg(3)
		return []rvOver{{"repeat", tab.Array(n, ty), mir.Rvalue{Kind: mir.RvRepeat, A: cp(m.local(l)), Len: n}}}
	case mir.RvCast:
		var out []rvOver
		for c := range mir.CastKind(16) {
			if scalarCasts[c] {
				continue
			}
			to := ty
			if c == mir.CastWidenErrors {
				if tab.Kind(ty) != types.KErrorUnion {
					continue
				}
				to = tab.ErrorUnion(m.k.errs("A", "B"), tab.Get(ty).Elem)
			}
			out = append(out, rvOver{"cast", to, mir.Rvalue{Kind: mir.RvCast, Cast: c, A: m.whole(l), Type: to}})
		}
		return out
	case mir.RvAggregate:
		rec := tab.Record([]types.RecordField{{Name: m.k.in.Intern("a"), Type: ty}})
		arr, res := tab.Array(m.k.lenArg(1), ty), tab.ErrorUnion(m.k.errs("A"), ty)
		g := m.k.named("G", ty)
		out := []rvOver{
			{"struct literal", g, m.agg(mir.AggStruct, m.k.item("G"), g, m.whole(l))},
			{"record literal", rec, m.agg(mir.AggRecord, types.NoItem, rec, m.whole(l))},
			{"array literal", arr, m.agg(mir.AggArray, types.NoItem, arr, m.whole(l))},
			{"some", tab.Optional(ty), m.agg(mir.AggSome, types.NoItem, tab.Optional(ty), m.whole(l))},
			{"ok", res, m.agg(mir.AggOk, types.NoItem, res, m.whole(l))},
		}
		if tab.Kind(ty) == types.KRef {
			out = append(out, rvOver{"enum literal", m.k.named("En"), m.agg(mir.AggEnum, m.k.item("En"), m.k.named("En"), m.whole(l))})
		}
		return out
	}
	return nil
}

func TestRvalueKeepsLoans(t *testing.T) {
	t.Parallel()
	for kind := mir.RvalueKind(0); !strings.HasPrefix(kind.String(), "rvalue("); kind++ {
		covered := false
		for _, sh := range carrierShapes {
			// The number of rvalues does not depend on the body.
			for i := 0; ; i++ {
				k := loanKit(t)
				m := k.body(k.genFn("F", nil, types.Void))
				m.b.GenericCount = 1
				n := m.user("n", types.I32, true)
				m.set(n, use(imm(types.I32, 1)))
				var r mir.LocalID
				if sh.name != "exclusive reference" {
					r = m.temp(k.tab.Ref(types.I32))
					m.set(r, ref(m.local(n)))
				}
				x := sh.make(m, n, r)
				rvs := rvaluesOver(m, kind, x)
				if i >= len(rvs) {
					break
				}
				covered = true
				rv := rvs[i]
				d := m.temp(rv.ty)
				m.set(d, rv.rv)
				at := m.set(n, use(imm(types.I32, 2)))
				dr := m.temp(k.tab.Ref(rv.ty))
				m.set(dr, ref(m.local(d)))
				m.ret(mir.ExitNormal)
				if res := m.check(t); len(res.Diags) != 1 || res.Diags[0].Code != diag.E0502 || spanOf(res.Diags[0].At) != at {
					t.Errorf("%s (%s) of a %s that borrows n: got %v, want E0502@%d\n%s", kind, rv.name, sh.name, got(res), at, m.print())
				}
			}
		}
		if why, ok := noLoans[kind]; ok == covered || ok && why == "" {
			t.Errorf("rvalue kind %s: give it a case in rvaluesOver, or a reason in noLoans", kind)
		}
	}
}

// TestRvalueChecksItsOperand: taking, copying, borrowing or converting a value
// while an exclusive loan on it is live conflicts, whatever the kind.
func TestRvalueChecksItsOperand(t *testing.T) {
	t.Parallel()
	for kind := mir.RvalueKind(0); !strings.HasPrefix(kind.String(), "rvalue("); kind++ {
		for _, sh := range carrierShapes {
			for i := 0; ; i++ {
				k := loanKit(t)
				m := k.body(k.genFn("F", nil, types.Void))
				m.b.GenericCount = 1
				n := m.user("n", types.I32, true)
				m.set(n, use(imm(types.I32, 1)))
				var r mir.LocalID
				if sh.name != "exclusive reference" {
					r = m.temp(k.tab.Ref(types.I32))
					m.set(r, ref(m.local(n)))
				}
				x := sh.make(m, n, r)
				rvs := rvaluesOver(m, kind, x)
				if i >= len(rvs) {
					break
				}
				rv := rvs[i]
				e := m.temp(k.tab.Mut(m.typeOf(x)))
				m.set(e, mutRef(m.local(x)))
				d := m.temp(rv.ty)
				at := m.set(d, rv.rv)
				for _, l := range []mir.LocalID{d, e} {
					u := m.temp(k.tab.Ref(m.typeOf(l)))
					m.set(u, ref(m.local(l)))
				}
				m.ret(mir.ExitNormal)
				res := m.check(t)
				if len(res.Diags) == 0 || spanOf(res.Diags[0].At) != at ||
					res.Diags[0].Code != diag.E0501 && res.Diags[0].Code != diag.E0503 && res.Diags[0].Code != diag.E0504 {
					t.Errorf("%s (%s) of a %s under an exclusive loan: got %v, want a conflict @%d\n%s", kind, rv.name, sh.name, got(res), at, m.print())
				}
			}
		}
	}
}

func TestCastKeeps(t *testing.T) {
	t.Parallel()
	for i := range 256 {
		if k := mir.CastKind(i); castKeeps(k) == scalarCasts[k] {
			t.Errorf("castKeeps(%d) = %v", i, castKeeps(k))
		}
	}
}

// widened is the widening of the A!T in x to A|B!T, and that type.
func (m *mb) widened(x mir.LocalID) (types.TypeID, mir.Rvalue) {
	to := m.k.tab.ErrorUnion(m.k.errs("A", "B"), m.k.tab.Get(m.typeOf(x)).Elem)
	return to, mir.Rvalue{Kind: mir.RvCast, Cast: mir.CastWidenErrors, A: m.whole(x), Type: to}
}

// TestWidenedMove: widening takes a linear value as any move does, so the
// obligation passes to the result.
func TestWidenedMove(t *testing.T) {
	t.Parallel()
	for _, reuse := range []bool{true, false} {
		k := newKit(t)
		m := k.body(k.sig("F", nil, types.Void, types.EmptyErrors))
		x := m.user("x", k.Res, false)
		m.acquire(x)
		r := m.okOf(x)
		wt, rv := m.widened(r)
		w := m.temp(wt)
		m.set(w, rv)
		var at mir.SpanID
		if reuse {
			at = m.set(m.temp(m.typeOf(r)), use(mv(m.local(r))))
		}
		m.end(r)
		end := m.b.Locals[w].Span
		m.end(w, x)
		m.ret(mir.ExitNormal)
		res := m.check(t)
		if reuse {
			if !strings.Contains(strings.Join(got(res), " "), want(diag.E0401, at)[0]) {
				t.Errorf("a second move of a widened value: got %v, want E0401@%d", got(res), at)
			}
		} else {
			m.expect(t, res, diag.E0402, end)
		}
	}
}

// TestWidenedStored: a loan a store put into the value's memory stays one the
// value does not hold as its own, so an `ends` call may drop it. Only a cast
// that keeps the value carries it.
func TestWidenedStored(t *testing.T) {
	t.Parallel()
	k := newKit(t)
	m := k.body(k.sig("F", nil, types.Void, types.EmptyErrors))
	n := m.user("n", types.I32, true)
	r := m.temp(k.tab.Ref(types.I32))
	m.set(n, use(imm(types.I32, 1)))
	m.set(r, ref(m.local(n)))
	x := m.okOf(r)
	_, rv := m.widened(x)
	m.ret(mir.ExitNormal)
	c := newChecker(m.b, k.env(m.sig))
	c.setup()
	st := newState(len(c.roots))
	S := c.sets.of(uint32(c.siteLoans[siteKey{0, 1}]))
	c.put(st, rootID(x), entry{init: initI, held: S, stored: S})
	if got := c.rvalueStored(st, &rv); got != S {
		t.Errorf("WidenErrors: stored = %v, want %v", c.sets.get(got), c.sets.get(S))
	}
	rv.Cast = mir.CastTrunc
	if got := c.rvalueStored(st, &rv); got != emptySet {
		t.Errorf("Trunc: stored = %v, want none", c.sets.get(got))
	}
}
