// Why: between the move of a value out of its root and the end of the
// statement that moved it, no root holds the value's loans; a later operand
// or the statement's own write could then free or replace what it borrows.
//
// What: TestValueSlotOperand (an operand against an earlier one of the same
// aggregate), TestValueSlotDestination (an assigned value against the place
// written; TestValueSlotFieldDestination, TestValueSlotSliceDestination and
// TestValueSlotCastDestination for a field, a slice and a conversion),
// TestValueSlotCallResult (a call's result against its Dest), and
// TestValueSlotCallResultPool and TestValueSlotPool (how many slots a body
// gets).
//
// How: the MIR shapes lower emits, each rejected body beside the accepted one
// that differs in the place accessed or in when the loan dies.

package borrow

import (
	"strings"
	"testing"

	"mk/internal/diag"
	"mk/internal/mir"
	"mk/internal/types"
)

// slotKit declares Pair{f: mut i32, v: i32}, Node{f: ?mut i32, v: i32},
// Own{f: mut Res, v: Res}, En.V0(f: mut i32, v: i32) and
// Of(a: mut i32): mut i32 from a.
func slotKit(t *testing.T) *kit {
	k := newKit(t)
	mi := k.tab.Mut(types.I32)
	k.structItem(k.main, "Pair", 0, false, false, field("f", mi), field("v", types.I32))
	k.structItem(k.main, "Node", 0, false, false, field("f", k.tab.Optional(mi)), field("v", types.I32))
	k.structItem(k.main, "Own", 0, false, true, field("f", k.tab.Mut(k.Res)), field("v", k.Res))
	k.enumItem("En", 0, []fieldSpec{field("f", mi), field("v", types.I32)})
	k.fn("Of", []types.Param{k.param("a", mi)}, mi, types.EmptyErrors).Flows.Sources = []types.Source{{Param: 1}}
	return k
}

// viaOf appends `t = Of(mut p)` and returns the temporary t.
func (m *mb) viaOf(p mir.Place) mir.LocalID {
	mi := m.k.tab.Mut(types.I32)
	a, r := m.temp(mi), m.temp(mi)
	m.set(a, mutRef(p))
	next := m.block()
	m.call(m.k.item("Of"), nil, []mir.Arg{argMove(m.local(a))}, m.local(r), next)
	m.at(next)
	return r
}

// heldByCause reports whether msg names the holder and then says why it is in
// the way: another part of the literal, or the assigned value.
func heldByCause(msg, holder string) bool {
	_, rest, _ := strings.Cut(msg, " held by ")
	cause, ok := strings.CutPrefix(rest, holder)
	return ok && (strings.HasPrefix(cause, ": another field of the same literal borrows `") ||
		cause == ": the value being assigned borrows the place it replaces" || cause == ", which borrows the place it replaces")
}

// expectHeldBy is expect for one diagnostic, whose holder must be holder.
func (m *mb) expectHeldBy(t *testing.T, code diag.Code, at mir.SpanID, holder string) {
	t.Helper()
	r := m.check(t)
	m.expect(t, r, code, at)
	if msg := r.Diags[0].Message; !heldByCause(msg, holder) {
		t.Errorf("message %q does not name the holder %q and the cause", msg, holder)
	}
}

func TestValueSlotOperand(t *testing.T) {
	t.Parallel()
	i32 := types.I32
	// Every aggregate that joins a reference to n and a read of n.
	for _, c := range []struct {
		name string
		agg  mir.AggKind
	}{{"struct", mir.AggStruct}, {"record", mir.AggRecord}, {"enum", mir.AggEnum}} {
		t.Run(c.name, func(t *testing.T) {
			t.Parallel()
			for _, same := range []bool{true, false} {
				k := slotKit(t)
				m := k.body(k.sig("F", nil, types.Void, types.EmptyErrors))
				n, o := m.user("n", i32, true), m.user("o", i32, true)
				m.set(n, use(imm(i32, 1)))
				m.set(o, use(imm(i32, 2)))
				r := m.viaOf(m.local(n))
				read := o
				if same {
					read = n
				}
				st, item := k.named("Pair"), k.item("Pair")
				switch c.agg {
				case mir.AggRecord:
					st, item = k.tab.Record([]types.RecordField{{Name: k.in.Intern("f"), Type: k.tab.Mut(i32)}, {Name: k.in.Intern("v"), Type: i32}}), types.NoItem
				case mir.AggEnum:
					st, item = k.named("En"), k.item("En")
				}
				s := m.user("s", st, false)
				at := m.set(s, m.agg(c.agg, item, st, mv(m.local(r)), cp(m.local(read))))
				m.end(s)
				m.set(n, use(imm(i32, 3))) // the slot ended with its statement
				m.end(o, n)
				m.ret(mir.ExitNormal)
				if same {
					m.expectHeldBy(t, diag.E0504, at, "this temporary")
				} else {
					m.expect(t, m.check(t))
				}
			}
		})
	}

	t.Run("move of the borrowed owner", func(t *testing.T) {
		t.Parallel()
		// x := mut r; w := Own(f: x, v: r)
		k := slotKit(t)
		m := k.body(k.sig("F", nil, k.named("Own"), types.EmptyErrors))
		r := m.user("r", k.Res, true)
		m.acquire(r)
		x := m.user("x", k.tab.Mut(k.Res), false)
		m.set(x, mutRef(m.local(r)))
		w := m.temp(k.named("Own"))
		at := m.set(w, m.agg(mir.AggStruct, k.item("Own"), k.named("Own"), mv(m.local(x)), mv(m.local(r))))
		m.set(mir.ReturnLocal, use(mv(m.local(w))))
		m.end(w, x, r)
		m.ret(mir.ExitNormal)
		res := m.check(t)
		if len(res.Diags) == 0 || res.Diags[0].Code != diag.E0503 || spanOf(res.Diags[0].At) != at || !heldByCause(res.Diags[0].Message, "x") {
			t.Fatalf("got %v, want E0503@%d held by x first", res.Diags, at)
		}
	})

	t.Run("through another local", func(t *testing.T) {
		t.Parallel()
		// c := mut n; x := mut c; s := (x, n): x reaches the loan on n
		// through c, which nothing uses again.
		k := slotKit(t)
		mi := k.tab.Mut(i32)
		mmi := k.tab.Mut(mi)
		rec := k.tab.Record([]types.RecordField{{Name: k.in.Intern("f"), Type: mmi}, {Name: k.in.Intern("v"), Type: i32}})
		m := k.body(k.sig("F", nil, types.Void, types.EmptyErrors))
		n := m.user("n", i32, true)
		m.set(n, use(imm(i32, 1)))
		c := m.user("c", mi, true)
		m.set(c, mutRef(m.local(n)))
		x := m.user("x", mmi, false)
		m.set(x, mutRef(m.local(c)))
		s := m.user("s", rec, false)
		at := m.set(s, m.agg(mir.AggRecord, types.NoItem, rec, mv(m.local(x)), cp(m.local(n))))
		m.end(s, x, c, n)
		m.ret(mir.ExitNormal)
		m.expectHeldBy(t, diag.E0504, at, "x")
	})

	t.Run("loan replaced before the literal", func(t *testing.T) {
		t.Parallel()
		// var x := mut n; x = mut o; s := Pair(f: x, v: n)
		k := slotKit(t)
		mi := k.tab.Mut(i32)
		m := k.body(k.sig("F", nil, types.Void, types.EmptyErrors))
		n, o := m.user("n", i32, true), m.user("o", i32, true)
		m.set(n, use(imm(i32, 1)))
		m.set(o, use(imm(i32, 2)))
		x := m.user("x", mi, true)
		m.set(x, mutRef(m.local(n)))
		m.set(x, mutRef(m.local(o)))
		s := m.user("s", k.named("Pair"), false)
		m.set(s, m.agg(mir.AggStruct, k.item("Pair"), k.named("Pair"), mv(m.local(x)), cp(m.local(n))))
		m.end(s, x, o, n)
		m.ret(mir.ExitNormal)
		m.expect(t, m.check(t))
	})
}

func TestValueSlotDestination(t *testing.T) {
	t.Parallel()
	i32 := types.I32
	// p := Node(none, 1); then p, p.f or q is assigned a value that holds
	// an exclusive loan on p.v.
	for _, c := range []struct {
		name string
		// moved assigns `x := Node(some(t), 2); dst = move x` instead of
		// the literal itself.
		moved  bool
		dst    string
		holder string
	}{
		{"literal over its operand's place", false, "p", "this temporary"},
		{"moved value over its place", true, "p", "x"},
		{"literal elsewhere", false, "q", ""},
		{"moved value elsewhere", true, "q", ""},
		{"disjoint field", false, "p.f", ""},
	} {
		t.Run(c.name, func(t *testing.T) {
			t.Parallel()
			k := slotKit(t)
			node, opt := k.named("Node"), k.tab.Optional(k.tab.Mut(i32))
			m := k.body(k.sig("F", nil, types.Void, types.EmptyErrors))
			p, q := m.user("p", node, true), m.user("q", node, true)
			for _, l := range []mir.LocalID{p, q} {
				m.set(l, m.agg(mir.AggStruct, k.item("Node"), node, mv(m.none(opt)), imm(i32, 1)))
			}
			r := m.viaOf(m.pl(p, fld(1, i32)))
			o := m.temp(opt)
			m.set(o, m.agg(mir.AggSome, types.NoItem, opt, mv(m.local(r))))
			dst := m.local(p)
			if c.dst == "q" {
				dst = m.local(q)
			}
			lit := func() mir.Rvalue {
				return m.agg(mir.AggStruct, k.item("Node"), node, mv(m.local(o)), imm(i32, 2))
			}
			var at mir.SpanID
			switch {
			case c.dst == "p.f":
				at = m.assign(m.pl(p, fld(0, opt)), use(mv(m.local(o))))
			case c.moved:
				x := m.user("x", node, false)
				m.set(x, lit())
				at = m.assign(dst, use(mv(m.local(x))))
			default:
				at = m.assign(dst, lit())
			}
			m.end(q, p)
			m.ret(mir.ExitNormal)
			if c.holder != "" {
				m.expectHeldBy(t, diag.E0502, at, c.holder)
			} else {
				m.expect(t, m.check(t))
			}
		})
	}

	t.Run("borrow formed by the assignment", func(t *testing.T) {
		t.Parallel()
		// struct Link { next: &Link }: q.next = &q, and q.next = &p.
		for _, self := range []bool{true, false} {
			k := newKit(t)
			id := k.structItem(k.main, "Link", 0, false, false, field("next", types.I32))
			link := k.named("Link")
			k.items.Get(id).Decl.(*types.StructDecl).Fields[0].Type = k.tab.Ref(link)
			clear(k.memo)
			m := k.body(k.sig("F", []types.Param{k.param("a", link), k.param("b", link)}, types.Void, types.EmptyErrors))
			q := m.user("q", link, true)
			m.set(q, use(cp(m.local(1))))
			from := mir.LocalID(2)
			if self {
				from = q
			}
			at := m.assign(m.pl(q, fld(0, k.tab.Ref(link))), ref(m.local(from)))
			m.end(q)
			m.ret(mir.ExitNormal)
			if self {
				m.expectHeldBy(t, diag.E0502, at, "the value being assigned")
			} else {
				m.expect(t, m.check(t))
			}
		}
	})
}

// TestValueSlotFieldDestination: a literal assigned to a field is written
// while its operands hold their loans, as one assigned to a whole local is.
func TestValueSlotFieldDestination(t *testing.T) {
	t.Parallel()
	for _, self := range []bool{true, false} {
		k := slotKit(t)
		node, opt := k.named("Node"), k.tab.Optional(k.tab.Mut(types.I32))
		k.structItem(k.main, "Two", 0, false, false, field("a", node), field("b", node))
		two := k.named("Two")
		m := k.body(k.sig("F", []types.Param{k.param("in", two)}, types.Void, types.EmptyErrors))
		p := m.user("p", two, true)
		m.set(p, use(mv(m.local(1))))
		r := m.viaOf(m.pl(p, fld(0, node), fld(1, types.I32)))
		o := m.temp(opt)
		m.set(o, m.agg(mir.AggSome, types.NoItem, opt, mv(m.local(r))))
		dst := uint32(1)
		if self {
			dst = 0
		}
		at := m.assign(m.pl(p, fld(dst, node)), m.agg(mir.AggStruct, k.item("Node"), node, mv(m.local(o)), imm(types.I32, 2)))
		m.end(p)
		m.ret(mir.ExitNormal)
		if self {
			m.expectHeldBy(t, diag.E0502, at, "this temporary")
		} else {
			m.expect(t, m.check(t))
		}
	}
}

// TestValueSlotSliceDestination: struct Tree { kids: []Tree }, and
// q[0].kids = q[..] or p[..], a slice the assignment itself forms.
func TestValueSlotSliceDestination(t *testing.T) {
	t.Parallel()
	for _, self := range []bool{true, false} {
		k := newKit(t)
		id := k.structItem(k.main, "Tree", 0, false, false, field("kids", types.I32))
		tree := k.named("Tree")
		kids := k.tab.Slice(tree)
		k.items.Get(id).Decl.(*types.StructDecl).Fields[0].Type = kids
		clear(k.memo)
		arr := k.tab.Array(k.lenArg(2), tree)
		m := k.body(k.sig("F", []types.Param{k.param("a", arr), k.param("b", arr)}, types.Void, types.EmptyErrors))
		q := m.user("q", arr, true)
		m.set(q, use(cp(m.local(1))))
		i := m.temp(types.Int)
		m.set(i, use(imm(types.Int, 0)))
		from := mir.LocalID(2)
		if self {
			from = q
		}
		at := m.assign(m.pl(q, index(i, tree), fld(0, kids)),
			mir.Rvalue{Kind: mir.RvSlice, Borrow: mir.Shared, Place: m.local(from), Loop: mir.NoLoop})
		m.end(q)
		m.ret(mir.ExitNormal)
		if self {
			m.expectHeldBy(t, diag.E0502, at, "the value being assigned")
		} else {
			m.expect(t, m.check(t))
		}
	}
}

// TestValueSlotCastDestination: x: A!Node borrows the payload of p: A|B!Node,
// and p = Widen(move x) replaces it. No literal sizes the pool here.
func TestValueSlotCastDestination(t *testing.T) {
	t.Parallel()
	for _, self := range []bool{true, false} {
		k := slotKit(t)
		node, mn := k.named("Node"), k.tab.Mut(k.named("Node"))
		to := k.tab.ErrorUnion(k.errs("A", "B"), node)
		k.fn("Link", []types.Param{k.param("n", mn)}, node, types.EmptyErrors).Flows.Sources = []types.Source{{Param: 1}}
		m := k.body(k.sig("F", []types.Param{k.param("a", to), k.param("b", to)}, types.Void, types.EmptyErrors))
		p, q := m.temp(to), m.temp(to)
		m.set(p, use(mv(m.local(1))))
		m.set(q, use(mv(m.local(2))))
		a, y := m.temp(mn), m.temp(node)
		m.set(a, mutRef(m.pl(p, down(mir.SelOk, 0, to), fld(0, node))))
		next := m.block()
		m.call(k.item("Link"), nil, []mir.Arg{argMove(m.local(a))}, m.local(y), next)
		m.at(next)
		x := m.okOf(y)
		dst := q
		if self {
			dst = p
		}
		at := m.set(dst, mir.Rvalue{Kind: mir.RvCast, Cast: mir.CastWidenErrors, A: mv(m.local(x)), Type: to})
		m.end(a, q, p)
		m.ret(mir.ExitNormal)
		if self {
			m.expectHeldBy(t, diag.E0502, at, "this temporary")
		} else {
			m.expect(t, m.check(t))
		}
	}
}

// none appends `t = none` into a fresh temporary and returns its place.
func (m *mb) none(opt types.TypeID) mir.Place {
	t := m.temp(opt)
	m.set(t, m.agg(mir.AggNone, types.NoItem, opt))
	return m.local(t)
}

// TestValueSlotCallResult: a call whose result borrows the place it is
// assigned to writes that place under the loan.
func TestValueSlotCallResult(t *testing.T) {
	t.Parallel()
	for _, self := range []bool{true, false} {
		k := slotKit(t)
		node, opt := k.named("Node"), k.tab.Optional(k.tab.Mut(types.I32))
		k.fn("Link", []types.Param{k.param("n", k.tab.Mut(node))}, node, types.EmptyErrors).Flows.Sources = []types.Source{{Param: 1}}
		m := k.body(k.sig("F", nil, types.Void, types.EmptyErrors))
		p, q := m.user("p", node, true), m.user("q", node, true)
		for _, l := range []mir.LocalID{p, q} {
			m.set(l, m.agg(mir.AggStruct, k.item("Node"), node, mv(m.none(opt)), imm(types.I32, 1)))
		}
		a := m.temp(k.tab.Mut(node))
		m.set(a, mutRef(m.local(p)))
		dst := q
		if self {
			dst = p
		}
		next := m.block()
		at := m.call(k.item("Link"), nil, []mir.Arg{argMove(m.local(a))}, m.local(dst), next)
		m.at(next)
		m.end(a, q, p)
		m.ret(mir.ExitNormal)
		if self {
			m.expectHeldBy(t, diag.E0502, at, "the value being assigned")
		} else {
			m.expect(t, m.check(t))
		}
	}
}

// TestValueSlotCallResultPool: a body whose one value slot is a call's
// result, so nothing else makes the pool.
func TestValueSlotCallResultPool(t *testing.T) {
	t.Parallel()
	k := slotKit(t)
	node := k.named("Node")
	k.fn("Link", []types.Param{k.param("n", k.tab.Mut(node))}, node, types.EmptyErrors).Flows.Sources = []types.Source{{Param: 1}}
	in := k.param("p", node)
	in.Var = true
	m := k.body(k.sig("F", []types.Param{in}, types.Void, types.EmptyErrors))
	const p = mir.LocalID(1) // a parameter: assigning a local its first value would make a slot
	a := m.temp(k.tab.Mut(node))
	m.set(a, mutRef(m.local(p)))
	next := m.block()
	at := m.call(k.item("Link"), nil, []mir.Arg{argMove(m.local(a))}, m.local(p), next)
	m.at(next)
	m.end(a)
	m.ret(mir.ExitNormal)
	ck := newChecker(m.b, k.env(m.sig))
	ck.setup()
	if got := len(ck.roots) - int(ck.values); got != 1 {
		t.Errorf("%d value slots, want 1", got)
	}
	m.expectHeldBy(t, diag.E0502, at, "the value being assigned")
}

// TestValueSlotPool: a literal needs slots only for the operands before the
// last one that reads a borrowed root, besides one for the value a statement
// assigns to a borrowed place, and statements share the pool.
func TestValueSlotPool(t *testing.T) {
	t.Parallel()
	const n = 40
	for _, c := range []struct {
		name string
		read bool // the literals end in a read of a borrowed local
		want int
	}{{"operands nothing borrows", false, 0}, {"a borrowed local last", true, n}} {
		k := newKit(t)
		mi := k.tab.Mut(types.I32)
		at := k.tab.Array(k.lenArg(n+1), mi)
		m := k.body(k.sig("F", nil, types.Void, types.EmptyErrors))
		for range 2 {
			var ops []mir.Operand
			for range n + 1 {
				x := m.user("x", types.I32, true)
				m.set(x, use(imm(types.I32, 1)))
				r := m.temp(mi)
				m.set(r, mutRef(m.local(x)))
				ops = append(ops, mv(m.local(r)))
			}
			if c.read {
				b := m.temp(k.tab.Mut(mi))
				m.set(b, mutRef(m.local(ops[n].Place.Local)))
			}
			xs := m.user("xs", at, false)
			m.set(xs, m.agg(mir.AggArray, types.NoItem, at, ops...))
		}
		m.ret(mir.ExitNormal)
		m.expect(t, m.check(t))
		ck := newChecker(m.b, k.env(m.sig))
		ck.setup()
		if got := len(ck.roots) - int(ck.values); got != c.want {
			t.Errorf("%s: %d value slots, want %d", c.name, got, c.want)
		}
	}
}
