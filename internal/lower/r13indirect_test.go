// Why: an operand read directly by its call is read after the call's borrow
// operands are formed, and until then its place keeps every loan of its root
// local live. An element read through a slice, a deref, or a field of a value
// that holds loans must be loaded before those borrows (doc/memory.md, R13),
// or the borrow conflicts with a loan nothing uses again.
// What: TestR13_LoadBeforeBorrow, a table of bodies with the operand that
// must be loaded first or stay direct, TestR13_PushOwnElement, the whole
// order for an append of a container's own element, and
// TestR13_LoadBeforeBorrowEval, the values such bodies compute.
// How: loadedFirst finds the statement or call that takes the borrow the body
// forms last, and reports whether the operand it reads beside that borrow is
// a temporary loaded from a place before the borrow.

package lower

import (
	"strings"
	"testing"

	"mk/internal/mir"
)

const r13IndirectSrc = `struct V {
	s: []int
	n: int
}
struct M {
	s: mut []int
	n: int
}
struct Pair {
	a: int
	b: int
}
struct Out {
	v: int
	r: mut int
}
struct Rev {
	r: mut int
	v: int
}
struct See {
	v: int
	r: &int
}
struct Fns {
	f: fn(mut int)
	g: [2]fn(mut int)
}
MakeV(s: []int): V from s {
	return V(s: s, n: 9)
}
MakeM(s: mut []int): M from s {
	return M(s: s, n: 9)
}
Last(p: mut int, v: int) {
	*p = v
}
First(v: int, p: mut int) {
	*p = v
}
Look(v: int, p: &int): int {
	return v + *p
}
Gen[T: Plain](v: T, p: mut T) {
	*p = v
}
Big(v: [64]int, p: mut int) {
	*p = v[0]
}
Pass(v: V, p: mut int) {
	*p = v.n
}
`

// loadedFirst reports how body reads the operand beside its last borrow: true
// when it is a whole temporary assigned from a projected place before that
// borrow, false when the place itself is the operand.
func loadedFirst(t *testing.T, b *mir.Body) bool {
	t.Helper()
	borrow := mir.NoLocal
	loaded := map[mir.LocalID]bool{}
	result, found := false, false
	see := func(ops []mir.Operand) {
		takes := false
		for _, o := range ops {
			takes = takes || (o.Kind == mir.OpCopy || o.Kind == mir.OpMove) && o.Place.Local == borrow
		}
		if !takes || borrow == mir.NoLocal {
			return
		}
		for _, o := range ops {
			if (o.Kind != mir.OpCopy && o.Kind != mir.OpMove) || o.Place.Local == borrow {
				continue
			}
			found = true
			result = o.Place.Proj.Len == 0 && loaded[o.Place.Local]
		}
	}
	pending := map[mir.LocalID]bool{}
	for bi := range b.Blocks {
		bk := &b.Blocks[bi]
		for si := range bk.Stmts {
			s := &bk.Stmts[si]
			if s.Kind != mir.StAssign {
				continue
			}
			switch s.Rvalue.Kind {
			case mir.RvUse:
				if a := s.Rvalue.A; a.Kind == mir.OpCopy && a.Place.Proj.Len > 0 && s.Place.Proj.Len == 0 {
					pending[s.Place.Local] = true
				}
			case mir.RvRef, mir.RvSlice:
				borrow = s.Place.Local
				for l := range pending {
					loaded[l] = true
				}
			case mir.RvAggregate:
				see(b.Operands[s.Rvalue.Ops.Start:s.Rvalue.Ops.End()])
			}
		}
		if bk.Term.Kind == mir.TermCall {
			var ops []mir.Operand
			if bk.Term.Callee.Kind == mir.CallValue {
				ops = append(ops, bk.Term.Callee.Value)
			}
			for _, a := range b.Args[bk.Term.Args.Start:bk.Term.Args.End()] {
				ops = append(ops, a.Operand)
			}
			see(ops)
		}
	}
	if !found {
		t.Fatal("no operand beside a borrow")
	}
	return result
}

func TestR13_LoadBeforeBorrow(t *testing.T) {
	t.Parallel()
	for _, c := range []struct {
		name, body string
		load       bool
	}{
		// Through a slice, in either argument order.
		{"SliceThenMut", `	s := a[..]
	First(s[1], mut a[0])
`, true},
		{"MutThenSlice", `	s := a[..]
	Last(mut a[0], s[1])
`, true},
		{"Generic", `	s := a[..]
	Gen(s[1], mut a[0])
`, true},
		{"SliceInRecord", `	s := (w: a[..], k: 1)
	First(s.w[1], mut a[0])
`, true},
		{"SliceInArray", `	s := [a[..], a[..]]
	First(s[1][1], mut a[0])
`, true},
		{"DerefThenField", `	var q := Pair(a: 1, b: 2)
	r := &q
	First(r.b, mut q.a)
`, true},
		// A shared borrow conflicts with an exclusive reference.
		{"DerefThenShared", `	r := mut a[0]
	_ = Look(*r, &a[0])
`, true},
		{"SliceThenShared", `	s := mut a[..]
	_ = Look(s[1], &a[0])
`, true},
		// A plain field of a value that holds loans keeps all of them live.
		{"FieldOfHolder", `	v := MakeV(a[..])
	First(v.n, mut a[0])
`, true},
		{"FieldOfHolderShared", `	v := MakeM(mut a[..])
	_ = Look(v.n, &a[0])
`, true},
		{"FieldOfTemporary", `	First(MakeV(a[..]).n, mut a[0])
`, true},
		{"FieldOfHolderInArray", `	v := [MakeV(a[..])]
	First(v[0].n, mut a[0])
`, true},
		// Constructor and record fields.
		{"ConstructorBorrowLast", `	s := a[..]
	x := Out(v: s[1], r: mut a[0])
	*x.r = x.v
`, true},
		{"ConstructorBorrowFirst", `	s := a[..]
	x := Rev(r: mut a[0], v: s[1])
	*x.r = x.v
`, true},
		{"ConstructorShared", `	s := mut a[..]
	x := See(v: s[1], r: &a[0])
	_ = x.v
`, true},
		{"RecordBorrowFirst", `	s := a[..]
	x := (r: mut a[0], v: s[1])
	*x.r = x.v
`, true},
		// The callee is read before the arguments.
		{"CalleeThroughSlice", `	s := fs[..]
	s[1](mut a[0])
`, true},
		// A borrow of a holder's own field keeps the holder's loan on a.
		{"LentElement", `	var v := MakeM(mut a[..])
	Last(mut v.n, a[1])
`, true},
		{"LentElementConstructor", `	var v := MakeM(mut a[..])
	x := Rev(r: mut v.n, v: a[1])
	*x.r = x.v
`, true},
		// Storage of its own that holds no loan stays a direct operand.
		{"NotLent", `	var v := MakeM(mut a[..])
	Last(mut v.n, b[1])
`, false},
		{"ArrayElement", `	First(b[1], mut a[0])
`, false},
		{"ArrayElementLarge", `	Big(big[1], mut a[0])
`, false},
		{"FieldOfPlain", `	q := Pair(a: 1, b: 2)
	First(q.b, mut a[0])
`, false},
		{"WholeLocal", `	First(k, mut a[0])
`, false},
		// The copy holds what the local holds: loading it ends no loan.
		{"WholeHolder", `	v := MakeV(b[..])
	Pass(v, mut a[0])
`, false},
		// A parameter's loans are the caller's: none is on a local.
		{"ParameterFieldShared", `	_ = Look(p.b, &a[0])
`, false},
		{"ParameterElementShared", `	_ = Look(xs[1], &a[0])
`, false},
		{"ParameterElementMut", `	First(xs[1], mut a[0])
`, false},
		{"ParameterHolder", `	First(h.n, mut a[0])
`, false},
		// A var parameter may hold a loan on a local by now.
		{"VarParameterShared", `	vp = mut a[0]
	_ = Look(*vp, &a[0])
`, true},
	} {
		t.Run(c.name, func(t *testing.T) {
			t.Parallel()
			l := lowerSrc(t, r13IndirectSrc+`H(p: &Pair, xs: []int, h: V, var vp: mut int, fs: [2]fn(mut int)) {
	var a := [3, 4]
	b := [5, 6]
	k := 7
	big: [2][64]int = [[1; 64]; 2]
	_ = b[0] + k + big[0][0] + a[0]
`+c.body+`}
`)
			if got := loadedFirst(t, l.body("H")); got != c.load {
				t.Fatalf("loaded before the borrow: %v, want %v:\n%s", got, c.load, l.print("H"))
			}
		})
	}
}

// TestR13_PushOwnElement: the element view and its bounds check, the load,
// the receiver's borrow, then the call with the loaded value.
func TestR13_PushOwnElement(t *testing.T) {
	t.Parallel()
	l := lowerSrc(t, `struct Bag {
	p: *int
	n: int
}
Bag.Push(mut self, x: int) {
	self.n = x
}
impl Slice[int] for Bag {
	Items(&self): []int from self {
		Panic("x")
	}
	ItemsMut(mut self): mut []int from self {
		Panic("x")
	}
}
Own() {
	var b := Zero[Bag]()
	b.Push(b[0])
}
Behind(b: mut Bag) {
	b.Push(b[0])
}
Bounds(xs: []int) {
	var a := [1, 4, 5]
	s := a[..]
	t := mut a[s[0]..]
	t[0] = 1
	_ = xs
}
OwnBounds(xs: []int, v: &[2]int): []int from xs {
	return xs[v[0]..v[1]]
}
`)
	own := l.print("Own")
	wantIn(t, own, "Items", "panic bounds", "= copy _", "[_", "= mut _1", "Bag:Push(move _", ", copy _")
	call := own[strings.Index(own, "Bag:Push(move"):]
	if arg := call[:strings.Index(call, ")")]; strings.Contains(arg, "[") {
		t.Errorf("the element is read by the call:\n%s", own)
	}
	wantIn(t, l.print("Behind"), "Items", "= copy _", "[_", "Bag:Push(reborrow copy _1, copy _")
	// A bound is read before the borrow it limits.
	if b := l.print("Bounds"); strings.Contains(b, "= mut _2[copy _3[") {
		t.Errorf("the bound is read by the borrow:\n%s", b)
	}
	// A parameter's bound needs no temporary.
	wantIn(t, l.print("OwnBounds"), "&_1[copy (*_2)[")
}

// TestR13_LoadBeforeBorrowEval runs the shapes whose value a late read could
// change: each result holds the element from before the callee wrote it.
func TestR13_LoadBeforeBorrowEval(t *testing.T) {
	t.Parallel()
	for _, c := range []struct {
		name, body string
		want       int64
	}{
		{"SliceLast", `	var a := [3, 4]
	s := a[..]
	return Swap2(mut a[0], s[0]) * 100 + a[0]
`, 309},
		{"SliceFirst", `	var a := [3, 4]
	s := a[..]
	return Swap1(s[0], mut a[0]) * 100 + a[0]
`, 309},
		{"DerefShared", `	var n := 5
	r := mut n
	*r = 6
	return Look(*r, &n)
`, 12},
		{"Holder", `	var a := [3, 4]
	v := MakeV(a[..])
	return Swap1(v.n, mut a[0]) * 100 + a[0]
`, 909},
		{"Bounds", `	var a := [1, 4, 5]
	s := a[..]
	t := mut a[s[0]..]
	t[0] = 8
	return a[1] * 10 + t.Len()
`, 82},
		{"IndexOnce", `	var a := [3, 4]
	var calls := 0
	s := a[..]
	x := Swap2(mut a[0], s[Count(mut calls)])
	return calls * 1000 + x * 100 + a[0]
`, 1409},
	} {
		t.Run(c.name, func(t *testing.T) {
			t.Parallel()
			got, err := evalH(t, r13IndirectSrc+`Swap1(v: int, p: mut int): int {
	*p = 9
	return v
}
Swap2(p: mut int, v: int): int {
	*p = 9
	return v
}
Count(calls: mut int): int {
	*calls += 1
	return *calls
}
H(): int {
`+c.body+`}
`)
			if err != nil {
				t.Fatalf("eval: %v", err)
			}
			if got != c.want {
				t.Fatalf("H() = %d, want %d", got, c.want)
			}
		})
	}
}
