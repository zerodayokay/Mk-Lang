// Why: v0.14.0 introduces field initialization shorthand, strict-linearity
// partial destructuring and match rest patterns, expected-type-directed
// explicit reborrowing (with elidable-deref tracking), explicit Zero
// initialization (Zero[T](), Zero(), Zero bound, ..zero, ?Unique and 2-variant
// niche enums), mutable/destructuring BindCond and InHead patterns, and bare
// else jumps.
// What: TestV014FieldShorthand, TestV014PartialDestructureAndMatch,
// TestV014ExplicitReborrow, TestV014ZeroAndRestZero,
// TestV014BindCondInHeadAndBareElse.
// How: checks small bodies through the check harness and verifies diagnostics,
// facts, fixes, Uses, Types, Reborrow and CanElideReborrowDeref side tables.

package check

import (
	"testing"

	"mk/internal/ast"
	"mk/internal/diag"
	"mk/internal/types"
)

func TestV014FieldShorthand(t *testing.T) {
	t.Parallel()
	const decls = "struct Point {\n\tx: int\n\ty: int\n}\n\nenum Shape {\n\tCircle(r: f64)\n\tRect(w: f64, h: f64)\n}\n\nerror Bad(code: int, msg: str)\n\n"
	runBodyCases(t, []bodyCase{
		{"struct shorthand", decls + "F(x: int, y: int): Point {\n\treturn Point(x, y)\n}\n", ""},
		{"mixed shorthand", decls + "F(x: int, y: int): Point {\n\treturn Point(x, y: y + 1)\n}\n", ""},
		{"variant shorthand", decls + "F(w: f64, h: f64): Shape {\n\treturn Shape.Rect(w, h)\n}\n", ""},
		{"error shorthand", decls + "F(code: int, msg: str): Bad {\n\treturn Bad(code, msg)\n}\n", ""},
		{"paren is not shorthand", decls + "F(x: int, y: int): Point {\n\treturn Point((x), y)\n}\n", "E0305@14:9"},
		{"positional literals", decls + "F(): Point {\n\treturn Point(1, 2)\n}\n", "E0305@14:9"},
		{"positional expr", decls + "F(x: int, y: int): Point {\n\treturn Point(x + 1, y)\n}\n", "E0305@14:9"},
		{"positional field", decls + "F(r: Point): Point {\n\treturn Point(r.x, r.y)\n}\n", "E0305@14:9"},
		{"unknown shorthand", decls + "F(a: int, y: int): Point {\n\treturn Point(a, y)\n}\n", "E0305@14:9"},
		{"duplicate shorthand", decls + "F(x: int): Point {\n\treturn Point(x, x)\n}\n", "E0305@14:9"},
		{"duplicate shorthand and named", decls + "F(x: int, y: int): Point {\n\treturn Point(x, x: 1, y)\n}\n", "E0305@14:9"},
	})

	t.Run("unknown shorthand is unknown not positional", func(t *testing.T) {
		w := newWorld(t, true)
		b := checkBody(t, w, "E0305@7:9", pointSrc+"F(a: int, y: int): Point {\n\treturn Point(a, y)\n}\n")
		d := b.bodyDiags(t)[0]
		if fact(d, "reason") == "positional" {
			t.Fatalf("unknown shorthand should not report positional: %s", dump(w, []*diag.Diagnostic{d}))
		}
		if fact(d, "unknown") != "[a]" || fact(d, "missing") != "[x]" {
			t.Errorf("unexpected facts: unknown=%q missing=%q", fact(d, "unknown"), fact(d, "missing"))
		}
	})

	t.Run("UseField on Arg preserves UseLocal on Ident", func(t *testing.T) {
		w := newWorld(t, true)
		b := checkBody(t, w, "", pointSrc+"F(x: int, y: int): Point {\n\treturn Point(x, y)\n}\n")
		body := w.c.Check(b.m, b.item("F"))
		var call *ast.CallExpr
		ast.Inspect(body.Node, func(n ast.Node) bool {
			if c, ok := n.(*ast.CallExpr); ok {
				call = c
			}
			return true
		})
		if call == nil || len(call.Args) != 2 {
			t.Fatalf("missing Point(x, y) call")
		}
		for i, a := range call.Args {
			if u := body.Uses[body.slot(a.ID())]; u.Kind != UseField || u.Index != uint32(i) {
				t.Errorf("arg %d Use = %+v, want UseField index %d", i, u, i)
			}
			id := a.Value.(*ast.Ident)
			if u := body.Uses[body.slot(id.ID())]; u.Kind != UseLocal {
				t.Errorf("ident %d Use = %+v, want UseLocal", i, u)
			}
		}
	})

	t.Run("shorthand reborrowHint suggests x: &x", func(t *testing.T) {
		w := newWorld(t, true)
		src := "struct Wrap {\n\tx: &int\n}\n\nF(x: mut int): Wrap from x {\n\treturn Wrap(x)\n}\n"
		b := checkBody(t, w, "E0301@6:14", src)
		d := b.bodyDiags(t)[0]
		if len(d.Fixes) == 0 || len(d.Fixes[0].Edits) == 0 || d.Fixes[0].Edits[0].Text != "x: &" {
			t.Fatalf("expected shorthand reborrow fix `x: &`, got %+v (%s)", d.Fixes, dump(w, []*diag.Diagnostic{d}))
		}
	})

	t.Run("shorthand slice reborrowHint suggests xs: &xs", func(t *testing.T) {
		w := newWorld(t, true)
		src := "struct SliceWrap {\n\txs: []u8\n}\n\nF(xs: mut []u8): SliceWrap from xs {\n\treturn SliceWrap(xs)\n}\n"
		b := checkBody(t, w, "E0301@6:19", src)
		d := b.bodyDiags(t)[0]
		if len(d.Fixes) == 0 || len(d.Fixes[0].Edits) == 0 || d.Fixes[0].Edits[0].Text != "xs: &" {
			t.Fatalf("expected shorthand slice reborrow fix `xs: &`, got %+v (%s)", d.Fixes, dump(w, []*diag.Diagnostic{d}))
		}
	})
}

func TestV014PartialDestructureAndMatch(t *testing.T) {
	t.Parallel()
	const decls = `linear struct Lin {
	h: int
}

view struct View {
	v: int
}

struct PlainS {
	a: int
	b: int
}

struct UniqS {
	a: int
	c: Cell[int]
	v: View
	m: mut int
	ms: mut []u8
}

struct LinS {
	a: int
	l: Lin
}

struct OptLinS {
	a: int
	l: ?Lin
}

struct ArrLinS {
	a: int
	ls: [2]Lin
}

struct Inner {
	x: int
	y: Cell[int]
}

struct InnerLin {
	x: int
	l: Lin
}

struct Outer {
	inner: Inner
	b: int
}

struct OuterLin {
	inner: InnerLin
	b: int
}

struct BoxG[T] {
	a: int
	v: T
}

enum ELin {
	Full(l: Lin, n: int)
	Pair(a: int, b: Cell[int])
	Empty
}

enum EGen[T] {
	Val(x: T, n: int)
	None
}

`
	runBodyCases(t, []bodyCase{
		{"all rest plain", decls + "F(p: PlainS) {\n\tPlainS(..) := p\n}\n", ""},
		{"all rest unique", decls + "F(u: UniqS) {\n\tUniqS(..) := u\n}\n", ""},
		{"all rest linear rejected", decls + "F(s: LinS) {\n\tLinS(..) := s\n}\n", "E0408@74:2"},
		{"partial unique allowed", decls + "F(u: UniqS): int {\n\tUniqS(a, ..) := u\n\treturn a\n}\n", ""},
		{"partial linear rejected", decls + "F(s: LinS): int {\n\tLinS(a, ..) := s\n\treturn a\n}\n", "E0408@74:2"},
		{"partial optional linear rejected", decls + "F(s: OptLinS): int {\n\tOptLinS(a, ..) := s\n\treturn a\n}\n", "E0408@74:2"},
		{"partial array linear rejected", decls + "F(s: ArrLinS): int {\n\tArrLinS(a, ..) := s\n\treturn a\n}\n", "E0408@74:2"},
		{"wildcard unique allowed", decls + "F(u: UniqS): int {\n\tUniqS(a, c: _, v: _, m: _, ms: _) := u\n\treturn a\n}\n", ""},
		{"wildcard linear rejected", decls + "F(s: LinS): int {\n\tLinS(a, l: _) := s\n\treturn a\n}\n", "E0408@74:13"},
		{"record wildcard linear rejected", decls + "F(r: (a: int, l: Lin)): int {\n\t(a, l: _) := r\n\treturn a\n}\n", "E0408@74:9"},
		{"nested struct rest allowed", decls + "F(o: Outer): int {\n\tOuter(inner: Inner(x, ..), b) := o\n\treturn x + b\n}\n", ""},
		{"nested struct all rest allowed", decls + "F(o: Outer): int {\n\tOuter(inner: Inner(..), b) := o\n\treturn b\n}\n", ""},
		{"nested struct rest linear rejected", decls + "F(o: OuterLin): int {\n\tOuterLin(inner: InnerLin(x, ..), b) := o\n\treturn x + b\n}\n", "E0408@74:18"},
		{"unbounded generic rest rejected", decls + "F[T](b: BoxG[T]): int {\n\tBoxG(a, ..) := b\n\treturn a\n}\n", "E0408@74:2"},
		{"plain generic rest allowed", decls + "F[T: Plain](b: BoxG[T]): int {\n\tBoxG(a, ..) := b\n\treturn a\n}\n", ""},
		{"zero generic rest allowed", decls + "F[T: Zero](b: BoxG[T]): int {\n\tBoxG(a, ..) := b\n\treturn a\n}\n", ""},
		{"narrowed generic rest allowed", decls + "F[T](b: BoxG[T]): int {\n\tif T is int {\n\t\tBoxG(a, ..) := b\n\t\treturn a\n\t}\n\tBoxG(a, v) := b\n\t_ = v\n\treturn a\n}\n", ""},
		{"match rest unique allowed", decls + "F(e: ELin): int {\n\tmatch e {\n\t\t.Full(l, n) {\n\t\t\t_ = l\n\t\t\treturn n\n\t\t}\n\t\t.Pair(a, ..) {\n\t\t\treturn a\n\t\t}\n\t\t.Empty {\n\t\t\treturn 0\n\t\t}\n\t}\n}\n", ""},
		{"match all rest unique allowed", decls + "F(u: UniqS) {\n\tmatch u {\n\t\tUniqS(..) {\n\t\t}\n\t}\n}\n", ""},
		{"match all rest linear rejected", decls + "F(s: LinS) {\n\tmatch s {\n\t\tLinS(..) {\n\t\t}\n\t}\n}\n", "E0408@75:3"},
		{"match variant all rest linear rejected", decls + "F(e: ELin) {\n\tmatch e {\n\t\t.Full(..) {\n\t\t}\n\t\t.Pair(..) {\n\t\t}\n\t\t.Empty {\n\t\t}\n\t}\n}\n", "E0408@75:3"},
		{"match variant bare linear rejected", decls + "F(e: ELin) {\n\tmatch e {\n\t\t.Full {\n\t\t}\n\t\t.Pair {\n\t\t}\n\t\t.Empty {\n\t\t}\n\t}\n}\n", "E0408@75:3"},
		{"match generic unbounded leftover rejected", decls + "F[T](e: EGen[T]) {\n\tmatch e {\n\t\t.Val(n, ..) {\n\t\t\t_ = n\n\t\t}\n\t\t.None {\n\t\t}\n\t}\n}\n", "E0408@75:3"},
		{"match generic plain leftover allowed", decls + "F[T: Plain](e: EGen[T]) {\n\tmatch e {\n\t\t.Val(n, ..) {\n\t\t\t_ = n\n\t\t}\n\t\t.None {\n\t\t}\n\t}\n}\n", ""},
		{"match by ref allows linear omission", decls + "F(e: ELin) {\n\tmatch &e {\n\t\t.Full(..) {\n\t\t}\n\t\t.Pair(..) {\n\t\t}\n\t\t.Empty {\n\t\t}\n\t}\n}\n", ""},
		{"for struct rest unique allowed", decls + "F(xs: []PlainS): int {\n\tvar sum := 0\n\tfor PlainS(a, ..) in xs {\n\t\tsum += a\n\t}\n\treturn sum\n}\n", ""},
		{"for struct rest linear rejected", decls + "F(xs: []LinS): int {\n\tvar sum := 0\n\tfor LinS(a, ..) in xs {\n\t\tsum += a\n\t}\n\treturn sum\n}\n", "E0408@75:6"},
		{"for array destructure allowed", decls + "F(xs: [][2]int): int {\n\tvar sum := 0\n\tfor [a, b] in xs {\n\t\tsum += a + b\n\t}\n\treturn sum\n}\n", ""},
	})

	t.Run("array wildcard rejects linear element", func(t *testing.T) {
		_, ds := checkNoICE(t, decls+"F(xs: [2]Lin): Lin {\n\t[_, b] := xs\n\treturn b\n}\n")
		found := false
		for _, d := range ds {
			if d.Code == diag.E0408 && fact(d, "reason") == "linear-discard" {
				found = true
			}
		}
		if !found {
			t.Fatalf("expected E0408 linear-discard on [_, b] := xs with linear element, got %+v", ds)
		}
		_, dsU := checkNoICE(t, decls+"F(xs: [2]Cell[int]): Cell[int] {\n\t[_, b] := xs\n\treturn b\n}\n")
		for _, d := range dsU {
			if d.Code == diag.E0408 {
				t.Fatalf("unexpected E0408 on [_, b] := xs with Unique element: %+v", d)
			}
		}
	})

	t.Run("all rest enforces private field visibility", func(t *testing.T) {
		w := newWorld(t, true)
		w.add("lib", opt{}, "export struct Secret {\n\texport a: int\n\tb: int\n}\n")
		checkBody(t, w, "E0204@4:2", "import lib\n\nF(s: lib.Secret) {\n\tlib.Secret(..) := s\n}\n")
	})
}

func TestV014ExplicitReborrow(t *testing.T) {
	t.Parallel()
	const decls = `TakeRef(x: &int) { }
TakeMut(x: mut int) { }
TakeSlice(xs: []u8) { }
TakeMutSlice(xs: mut []u8) { }
Swap[T](a: mut T, b: mut T) { }
RawOf[T](x: &T): *T {
	unsafe "test" {
		return RawStub[T](x)
	}
}
RawStub[T](x: &T): *T {
	Panic("stub")
}

`
	runBodyCases(t, []bodyCase{
		{"amp mut to ref", decls + "F(w: mut int) {\n\tTakeRef(&w)\n}\n", ""},
		{"amp ref to ref", decls + "F(r: &int) {\n\tTakeRef(&r)\n}\n", ""},
		{"mut mut to mut", decls + "F(w: mut int) {\n\tTakeMut(mut w)\n}\n", ""},
		{"amp mut slice to slice", decls + "F(s: mut []u8) {\n\tTakeSlice(&s)\n}\n", ""},
		{"amp mut array ref to slice", decls + "F(a: mut [3]u8) {\n\tTakeSlice(&a)\n}\n", ""},
		{"amp ref array ref to slice", decls + "F(a: &[3]u8) {\n\tTakeSlice(&a)\n}\n", ""},
		{"mut mut slice to mut slice", decls + "F(s: mut []u8) {\n\tTakeMutSlice(mut s)\n}\n", ""},
		{"mut mut array ref to mut slice", decls + "F(a: mut [3]u8) {\n\tTakeMutSlice(mut a)\n}\n", ""},
		{"mut on shared ref rejected", decls + "F(r: &int) {\n\tTakeMut(mut r)\n}\n", "E0301@16:10"},
		{"mut on shared array ref rejected", decls + "F(a: &[3]u8) {\n\tTakeMutSlice(mut a)\n}\n", "E0301@16:15"},
		{"amp value if returning mut", decls + "F(c: bool, a: mut int, b: mut int) {\n\tTakeRef(&if c { a } else { b })\n}\n", ""},
		{"amp paren value if returning mut", decls + "F(c: bool, a: mut int, b: mut int) {\n\tTakeRef(&(if c { a } else { b }))\n}\n", ""},
		{"mut paren value if returning mut", decls + "F(c: bool, a: mut int, b: mut int) {\n\tTakeMut(mut (if c { a } else { b }))\n}\n", ""},
		{"open generic Swap preserved", decls + "F(var ra: mut int, var rc: mut int) {\n\tSwap(mut ra, mut rc)\n}\n", ""},
		{"concrete Swap reborrows", decls + "F(ra: mut int, rc: mut int) {\n\tSwap[int](mut ra, mut rc)\n}\n", ""},
		{"explicit ref to ref does not reborrow", decls + "F(r: &int) {\n\tx: &&int = &r\n\t_ = x\n}\n", ""},
		{"explicit mut to mut does not reborrow", decls + "F(var w: mut int) {\n\tx: mut mut int = mut w\n\t_ = x\n}\n", ""},
		{"inferred let amp does not reborrow", decls + "F(w: mut int) {\n\tx := &w\n\ty: &(mut int) = x\n\t_ = y\n}\n", ""},
		{"const param fn literal reborrow mut", `Apply(const f: fn()) { f() }
F(r: mut int, s: mut []u8) {
	Apply(fn() {
		TakeMut(mut r)
		TakeMutSlice(mut s)
	})
}
` + decls, ""},
		{"mut deref of mut mut ref reborrows", decls + "F(ps: mut mut int) {\n\tTakeMut(mut *ps)\n}\n", ""},
		{"mut double deref of mut mut ref", decls + "F(ps: mut mut int) {\n\tTakeMut(mut **ps)\n}\n", ""},
		{"mut deref of mut mut slice reborrows", decls + "F(ps: mut mut []u8) {\n\tTakeMutSlice(mut *ps)\n}\n", ""},
		{"mut deref of mut mut array ref reborrows", decls + "F(ps: mut mut [3]u8) {\n\tTakeMutSlice(mut *ps)\n}\n", ""},
		{"mut deref of shared ref to mut rejected", decls + "F(ps: &(mut int)) {\n\tTakeMut(mut *ps)\n}\n", "E0301@16:10"},
	})

	t.Run("ReborrowKind and CanElideReborrowDeref side tables", func(t *testing.T) {
		w := newWorld(t, true)
		src := decls + `F(w: mut int, s: mut []u8, a: mut [3]u8, p: *int, var ra: mut int, var rc: mut int) {
	TakeRef(&w)
	TakeMut(mut w)
	TakeSlice(&s)
	TakeMutSlice(mut s)
	TakeSlice(&a)
	TakeMutSlice(mut a)
	TakeRef(&*w)
	TakeMut(mut *w)
	TakeMutSlice(mut *s)
	_ = RawOf(&*w)
	_ = &*w
	Swap(mut *ra, mut *rc)
	unsafe "raw" {
		TakeMut(mut *p)
	}
}
`
		b := checkBody(t, w, "", src)
		body := w.c.Check(b.m, b.item("F"))
		var reborrows []ReborrowKind
		var elides []bool
		ast.Inspect(body.Node, func(n ast.Node) bool {
			un, ok := n.(*ast.UnaryExpr)
			if !ok || (un.Op != ast.TokAmp && un.Op != ast.TokMut) {
				return true
			}
			if rb := body.Reborrow(un.ID()); rb != ReborrowNone {
				reborrows = append(reborrows, rb)
			}
			if d, ok := un.X.(*ast.UnaryExpr); ok && d.Op == ast.TokStar {
				elides = append(elides, body.CanElideReborrowDeref(un.ID()))
			}
			return true
		})
		wantRB := []ReborrowKind{ReborrowRef, ReborrowMut, ReborrowSlice, ReborrowMutSlice, ReborrowSlice, ReborrowMutSlice}
		if len(reborrows) != len(wantRB) {
			t.Fatalf("reborrows = %v, want %v", reborrows, wantRB)
		}
		for i := range wantRB {
			if reborrows[i] != wantRB[i] {
				t.Errorf("reborrow[%d] = %v, want %v", i, reborrows[i], wantRB[i])
			}
		}
		// Order of &* / mut *:
		// 0: TakeRef(&*w) -> true
		// 1: TakeMut(mut *w) -> true
		// 2: TakeMutSlice(mut *s) -> true
		// 3: RawOf(&*w) -> false (open generic)
		// 4: _ = &*w -> false (NoType)
		// 5: Swap(mut *ra, ...) -> false (open generic)
		// 6: Swap(..., mut *rc) -> true (T=int already bound by first arg)
		// 7: TakeMut(mut *p) -> false (raw pointer)
		wantElide := []bool{true, true, true, false, false, false, true, false}
		if len(elides) != len(wantElide) {
			t.Fatalf("elides = %v, want %v", elides, wantElide)
		}
		for i := range wantElide {
			if elides[i] != wantElide[i] {
				t.Errorf("elide[%d] = %v, want %v", i, elides[i], wantElide[i])
			}
		}
	})
}

func TestV014ZeroAndRestZero(t *testing.T) {
	t.Parallel()
	const decls = `struct Point {
	x: i32
	y: i32
}

struct Named {
	name: str
	count: i32
	flags: u8
}

struct Pair[A, B] {
	first: A
	second: B
}

linear struct Lin {
	h: int
}

struct WithLin {
	a: i32
	l: Lin
}

struct Pos {
	n: i32
	invariant n > 0
}

enum OptStr {
	Some(s: str)
	None
}

enum OptStrTag: u8 {
	Some(s: str)
	None
}

enum Tagged {
	A(x: i32, y: str)
	Empty
}

error Bad
error PayloadErr(code: i32, msg: str)

`
	runBodyCases(t, []bodyCase{
		{"Zero explicit", decls + "F(): Point {\n\treturn Zero[Point]()\n}\n", ""},
		{"Zero inferred return", decls + "F(): Point {\n\treturn Zero()\n}\n", ""},
		{"Zero inferred bind", decls + "F(): i32 {\n\tx: i32 = Zero()\n\treturn x\n}\n", ""},
		{"Zero inferred if arm", decls + "F(c: bool): Point {\n\treturn if c { Zero() } else { Point(x: 1, y: 2) }\n}\n", ""},
		{"Zero uninferred error", decls + "F() {\n\tx := Zero()\n\t_ = x\n}\n", "E0304@50:7"},
		{"Zero value arg error", decls + "F(): i32 {\n\treturn Zero[i32](1)\n}\n", "E0305@50:9"},
		{"Zero rest zero error", decls + "F(): i32 {\n\treturn Zero[i32](..zero)\n}\n", "E0305@50:19"},
		{"Zero str rejected", decls + "F(): str {\n\treturn Zero[str]()\n}\n", "E0701@50:9"},
		{"Zero ref rejected", decls + "F(): &i32 {\n\treturn Zero[&i32]()\n}\n", "E0701@50:9"},
		{"Zero linear rejected", decls + "F(): Lin {\n\treturn Zero[Lin]()\n}\n", "E0701@50:9"},
		{"Zero opt linear rejected", decls + "F(): ?Lin {\n\treturn Zero[?Lin]()\n}\n", "E0701@50:9"},
		{"Zero opt mut ref allowed", decls + "F(): ?mut i32 {\n\treturn Zero[?mut i32]()\n}\n", ""},
		{"Zero opt mut slice allowed", decls + "F(): ?mut []u8 {\n\treturn Zero[?mut []u8]()\n}\n", ""},
		{"Zero invariant rejected", decls + "F(): Pos {\n\treturn Zero[Pos]()\n}\n", "E0701@50:9"},
		{"Zero error union rejected", decls + "F(): Bad!i32 {\n\treturn Zero[Bad!i32]()\n}\n", "E0701@50:9"},
		{"Zero 2-variant niche enum allowed", decls + "F(): OptStr {\n\treturn Zero[OptStr]()\n}\n", ""},
		{"Zero explicit tag 2-variant rejected", decls + "F(): OptStrTag {\n\treturn Zero[OptStrTag]()\n}\n", "E0701@50:9"},
		{"Zero generic T: Zero", decls + "Make[T: Zero](): T {\n\treturn Zero[T]()\n}\nF(): i32 {\n\treturn Make[i32]()\n}\n", ""},
		{"Zero generic pair and opt of T: Zero", decls + "Make[T: Zero](): (a: T, b: ?T) {\n\treturn Zero()\n}\n", ""},
		{"Zero generic T: Plain rejected", decls + "Make[T: Plain](): T {\n\treturn Zero[T]()\n}\n", "E0701@50:9"},
		{"Zero does not imply Plain", decls + "Dup[T: Plain](x: T): T {\n\treturn x\n}\nF[T: Zero](x: T): T {\n\treturn Dup(x)\n}\n", "E0701@53:9"},
		{"Zero bound failure at call", decls + "Make[T: Zero](): T {\n\treturn Zero[T]()\n}\nF(): str {\n\treturn Make[str]()\n}\n", "E0701@53:9"},
		{"Fields[Zero] bound", decls + "Check[T: Fields[Zero]](x: &T) {\n\t_ = x\n}\nstruct PubOk {\n\texport a: i32\n}\nstruct PubBad {\n\texport s: str\n}\nF(a: &PubOk, b: &PubBad) {\n\tCheck(a)\n\tCheck(b)\n}\n", "E0701@60:2"},
		{"const and global Zero", decls + "const C = Zero[Point]()\nconst C2: Point = Zero()\nvar G: Point = Zero()\nF(): i32 {\n\treturn C.x + C2.y + G.x\n}\n", ""},
		{"rest zero explicit str", decls + "F(): Named {\n\treturn Named(name: \"hi\", ..zero)\n}\n", ""},
		{"rest zero omitted str rejected", decls + "F(): Named {\n\treturn Named(count: 1, ..zero)\n}\n", "E0701@50:25"},
		{"rest zero all zero valid", decls + "F(): Point {\n\treturn Point(..zero)\n}\n", ""},
		{"rest zero generic pair", decls + "F(): Pair[str, i32] {\n\treturn Pair[str, i32](first: \"hi\", ..zero)\n}\n", ""},
		{"rest zero omitted linear rejected", decls + "F(): WithLin {\n\treturn WithLin(a: 1, ..zero)\n}\n", "E0701@50:23"},
		{"rest zero explicit linear allowed", decls + "F(l: Lin): WithLin {\n\treturn WithLin(l, ..zero)\n}\n", ""},
		{"rest zero variant valid", decls + "F(): Tagged {\n\treturn Tagged.A(y: \"ok\", ..zero)\n}\n", ""},
		{"rest zero variant invalid", decls + "F(): Tagged {\n\treturn Tagged.A(x: 1, ..zero)\n}\n", "E0701@50:24"},
		{"rest zero error valid", decls + "F(): PayloadErr {\n\treturn PayloadErr(msg: \"bad\", ..zero)\n}\n", ""},
		{"rest zero error invalid", decls + "F(): PayloadErr {\n\treturn PayloadErr(code: 1, ..zero)\n}\n", "E0701@50:29"},
		{"rest zero on fn call rejected", decls + "Add(a: i32): i32 {\n\treturn a\n}\nF(): i32 {\n\treturn Add(1, ..zero)\n}\n", "E0305@53:16"},
		{"rest zero on conversion rejected", decls + "F(): i32 {\n\treturn i32(1, ..zero)\n}\n", "E0305@50:16"},
		{"rest zero generic T: Zero field", decls + "Make[T: Zero](): Pair[str, T] {\n\treturn Pair[str, T](first: \"hi\", ..zero)\n}\n", ""},
		{"rest zero generic unbounded T field", decls + "Make[T](): Pair[str, T] {\n\treturn Pair[str, T](first: \"hi\", ..zero)\n}\n", "E0701@50:35"},
	})

	t.Run("impl Zero rejected", func(t *testing.T) {
		w := newWorld(t, true)
		checkCodes(t, w, "m", opt{}, "E0704@5:1", "struct P {\n\tx: i32\n}\n\nimpl Zero for P {}\n")
	})

	t.Run("rest zero enforces private fields", func(t *testing.T) {
		w := newWorld(t, true)
		w.add("lib", opt{}, "export struct Priv {\n\texport a: i32\n\tb: i32\n}\n")
		checkBody(t, w, "E0204@4:9", "import lib\n\nF(): lib.Priv {\n\treturn lib.Priv(a: 1, ..zero)\n}\n")
	})

	t.Run("Zero builtin Use and Type recorded", func(t *testing.T) {
		w := newWorld(t, true)
		b := checkBody(t, w, "", "F(): i32 {\n\treturn Zero()\n}\n")
		body := w.c.Check(b.m, b.item("F"))
		var call *ast.CallExpr
		ast.Inspect(body.Node, func(n ast.Node) bool {
			if c, ok := n.(*ast.CallExpr); ok {
				call = c
			}
			return true
		})
		if call == nil {
			t.Fatal("missing Zero() call")
		}
		if u := body.Uses[body.slot(call.ID())]; u.Kind != UseBuiltin || Builtin(u.Index) != BuiltinZero {
			t.Errorf("Zero() Use = %+v, want UseBuiltin(BuiltinZero)", u)
		}
		if got := body.TypeOf(call.ID()); got != types.I32 {
			t.Errorf("Zero() Type = %v, want i32", got)
		}
	})
}

func TestV014BindCondInHeadAndBareElse(t *testing.T) {
	t.Parallel()
	const decls = `struct S {
	a: int
	b: int
}

linear struct Lin {
	h: int
}

struct LinS {
	a: int
	l: Lin
}

error E1(code: int)
error E2

Fall(): E1!int {
	return 1
}

OptS(): ?S {
	return some(S(a: 1, b: 2))
}

OptInt(): ?int {
	return some(1)
}

`
	runBodyCases(t, []bodyCase{
		{"if var name", decls + "F(opt: ?int): int {\n\tif var x := opt {\n\t\tx += 1\n\t\treturn x\n\t}\n\treturn 0\n}\n", ""},
		{"for var name", decls + "F(): int {\n\tvar sum := 0\n\tfor var x := OptInt() {\n\t\tx += 1\n\t\tsum += x\n\t}\n\treturn sum\n}\n", ""},
		{"if destructure rest", decls + "F(opt: ?S): int {\n\tif S(a, ..) := opt {\n\t\treturn a\n\t}\n\treturn 0\n}\n", ""},
		{"for var destructure rest", decls + "F(): int {\n\tvar sum := 0\n\tfor var S(a, ..) := OptS() {\n\t\ta += 1\n\t\tsum += a\n\t}\n\treturn sum\n}\n", ""},
		{"if array destructure", decls + "F(opt: ?[2]int): int {\n\tif var [a, b] := opt {\n\t\ta += b\n\t\treturn a\n\t}\n\treturn 0\n}\n", ""},
		{"if destructure ref rejected", decls + "F(opt: ?S): int {\n\tif S(a, ..) := &opt {\n\t\treturn a\n\t}\n\treturn 0\n}\n", "E0306@31:17"},
		{"if destructure mut rejected", decls + "F(var opt: ?S): int {\n\tif S(a, ..) := mut opt {\n\t\treturn a\n\t}\n\treturn 0\n}\n", "E0306@31:17"},
		{"if destructure not optional", decls + "F(s: S): int {\n\tif S(a, ..) := s {\n\t\treturn a\n\t}\n\treturn 0\n}\n", "E0307@31:17"},
		{"if destructure linear skipped rejected", decls + "F(opt: ?LinS): int {\n\tif LinS(a, ..) := opt {\n\t\treturn a\n\t}\n\treturn 0\n}\n", "E0408@31:5"},
		{"bare else return", decls + "F(): int {\n\tx := Fall() else return 0\n\treturn x\n}\n", ""},
		{"bare else err return", decls + "F(): int {\n\tx := Fall() else e return e.code\n\treturn x\n}\n", ""},
		{"bare else fail", decls + "F(): E1|E2!int {\n\tx := Fall() else fail E2\n\treturn x\n}\n", ""},
		{"bare else err fail", decls + "F(): E1!int {\n\tx := Fall() else e fail e\n\treturn x\n}\n", ""},
		{"bare else break and continue", decls + "F(): int {\n\touter: for {\n\t\ta := Fall() else break outer\n\t\tb := Fall() else continue outer\n\t\treturn a + b\n\t}\n\treturn 0\n}\n", ""},
		{"bare else on opt without err", decls + "F(opt: ?int): int {\n\tx := opt else return 0\n\treturn x\n}\n", ""},
		{"bare else on opt with err E0307", decls + "F(opt: ?int): int {\n\tx := opt else e return 0\n\treturn x\n}\n", "E0307@31:16"},
		{"bare else fail unlisted E0801", decls + "F(): E2!int {\n\tx := Fall() else e fail e\n\treturn x\n}\n", "E0801@31:21"},
		{"bare else return type mismatch", decls + "F(): int {\n\tx := Fall() else return\n\treturn x\n}\n", "E0301@31:19"},
		{"bare else return in defer E0806", decls + "F() {\n\tdefer {\n\t\t_ = Fall() else return\n\t}\n}\n", "E0806@32:19"},
	})
}

func TestV014DuplicatePatternFields(t *testing.T) {
	t.Parallel()
	const decls = `linear struct Lin {
	h: int
}

struct Holder {
	a: Lin
	b: int
}

struct MutWrap {
	r: mut int
}

enum E {
	V(a: Lin, b: int)
	None
}

error Bad(code: int, msg: str)

`
	cases := []struct {
		name  string
		src   string
		field string
	}{
		{
			name:  "destructure duplicate renamed",
			src:   decls + "F(h: Holder) {\n\tHolder(a: p, a: q, ..) := h\n\t_ = p\n\t_ = q\n}\n",
			field: "a",
		},
		{
			name:  "destructure shorthand then renamed",
			src:   decls + "F(h: Holder) {\n\tHolder(a, a: q, ..) := h\n\t_ = a\n\t_ = q\n}\n",
			field: "a",
		},
		{
			name:  "destructure renamed then shorthand",
			src:   decls + "F(h: Holder) {\n\tHolder(a: p, a, ..) := h\n\t_ = p\n\t_ = a\n}\n",
			field: "a",
		},
		{
			name:  "record destructure duplicate",
			src:   decls + "F(r: (a: Lin, b: int)) {\n\t(a: p, a: q, ..) := r\n\t_ = p\n\t_ = q\n}\n",
			field: "a",
		},
		{
			name:  "match struct duplicate",
			src:   decls + "F(x: MutWrap) {\n\tmatch x {\n\t\tMutWrap(r: p, r: q) {\n\t\t\t_ = p\n\t\t\t_ = q\n\t\t}\n\t}\n}\n",
			field: "r",
		},
		{
			name:  "if bind destructure duplicate",
			src:   decls + "F(opt: ?MutWrap) {\n\tif MutWrap(r, r: q) := opt {\n\t\t_ = r\n\t\t_ = q\n\t}\n}\n",
			field: "r",
		},
		{
			name:  "for in destructure duplicate",
			src:   decls + "F(xs: []MutWrap) {\n\tfor MutWrap(r, r: q) in xs {\n\t\t_ = r\n\t\t_ = q\n\t}\n}\n",
			field: "r",
		},
		{
			name:  "match enum variant duplicate",
			src:   decls + "F(e: E) {\n\tmatch e {\n\t\t.V(a: p, a: q, ..) {\n\t\t\t_ = p\n\t\t\t_ = q\n\t\t}\n\t\t.None {}\n\t}\n}\n",
			field: "a",
		},
		{
			name:  "match error payload duplicate",
			src:   decls + "F(e: Bad): int {\n\treturn match e {\n\t\tBad(code: p, code: q) { p + q }\n\t}\n}\n",
			field: "code",
		},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()
			w, ds := checkNoICE(t, tc.src)
			if len(ds) != 1 || ds[0].Code != diag.E0305 {
				t.Fatalf("want single E0305 (no cascading errors), got:\n%s", dump(w, ds))
			}
			if fact(ds[0], "reason") != "repeated" || fact(ds[0], "field") != tc.field {
				t.Errorf("unexpected facts: reason=%q field=%q (%s)", fact(ds[0], "reason"), fact(ds[0], "field"), dump(w, ds))
			}
		})
	}
}

func TestV014CrossModuleOpaqueLinearMatch(t *testing.T) {
	t.Parallel()
	const libSrc = `export linear struct Handle {
	export id: int
	fd: int
}

export linear struct OpenHandle {
	export id: int
	export tag: int
}

export struct PlainSecret {
	export id: int
	priv: int
}

InsideRest(h: Handle): int {
	return match h {
		Handle(id, ..) { id }
	}
}

InsideOpt(opt: ?Handle): int {
	return match opt {
		some(Handle(..)) { 1 }
		none { 0 }
	}
}
`
	t.Run("inside lib succeeds", func(t *testing.T) {
		t.Parallel()
		w := newWorld(t, true)
		checkBody(t, w, "", libSrc)
	})
	for _, tc := range []struct{ name, src, want string }{
		{
			name: "match handle with rest rejected",
			src:  "import lib\n\nF(h: lib.Handle) {\n\tmatch h {\n\t\tlib.Handle(id, ..) {\n\t\t\t_ = id\n\t\t}\n\t}\n}\n",
			want: "E0204@5:3",
		},
		{
			name: "match opt handle all rest rejected",
			src:  "import lib\n\nF(opt: ?lib.Handle) {\n\tmatch opt {\n\t\tsome(lib.Handle(..)) {}\n\t\tnone {}\n\t}\n}\n",
			want: "E0204@5:8",
		},
		{
			name: "match handle omitting private without rest rejected",
			src:  "import lib\n\nF(h: lib.Handle) {\n\tmatch h {\n\t\tlib.Handle(id) {\n\t\t\t_ = id\n\t\t}\n\t}\n}\n",
			want: "E0204@5:3",
		},
		{
			name: "match handle empty parens rejected",
			src:  "import lib\n\nF(h: lib.Handle) {\n\tmatch h {\n\t\tlib.Handle() {}\n\t}\n}\n",
			want: "E0204@5:3",
		},
		{
			name: "match handle by ref allowed",
			src:  "import lib\n\nF(h: &lib.Handle): int {\n\treturn match h {\n\t\tlib.Handle(id, ..) { *id }\n\t}\n}\n",
			want: "",
		},
		{
			name: "all exported linear struct allowed",
			src:  "import lib\n\nF(h: lib.OpenHandle, opt: ?lib.OpenHandle): int {\n\ta := match h {\n\t\tlib.OpenHandle(id, ..) { id }\n\t}\n\tb := match opt {\n\t\tsome(lib.OpenHandle(..)) { 1 }\n\t\tnone { 0 }\n\t}\n\treturn a + b\n}\n",
			want: "",
		},
		{
			name: "non-linear struct exported field match allowed",
			src:  "import lib\n\nF(s: lib.PlainSecret): int {\n\treturn match s {\n\t\tlib.PlainSecret(id, ..) { id }\n\t}\n}\n",
			want: "",
		},
	} {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()
			w := newWorld(t, true)
			w.add("lib", opt{}, libSrc)
			b := checkBody(t, w, tc.want, tc.src)
			for _, d := range b.bodyDiags(t) {
				if d.Code == diag.E0204 && d.Phase != diag.PhaseTypes {
					t.Errorf("E0204 phase %v, want types", d.Phase)
				}
			}
		})
	}
}

func TestV014ControlTransferContext(t *testing.T) {
	t.Parallel()
	const decls = `error Err

Fall(): Err!int {
	return 1
}

`
	runBodyCases(t, []bodyCase{
		{"const else return wrong type", decls + "const C: int = Fall() else return \"bad\"\n", "E0806@7:28"},
		{"const else fail", decls + "const C: int = Fall() else fail Err\n", "E0801@7:28"},
		{"const else bare return", decls + "const C: int = Fall() else return\n", "E0806@7:28"},
		{"const try", decls + "const C: int = try Fall()\n", "E0801@7:16"},
		{"global else return", decls + "var G: int = Fall() else return 0\n", "E0806@7:26"},
		{"global else fail", decls + "var G: int = Fall() else fail Err\n", "E0801@7:26"},
		{"contract else return", decls + "F(x: int): int\n\trequires (Fall() else return 0) > 0\n{\n\treturn x\n}\n", "E0101@8:24"},
		{"contract else fail", decls + "F(x: int): int\n\trequires (Fall() else fail Err) > 0\n{\n\treturn x\n}\n", "E0101@8:24"},
		{"invariant else return", decls + "struct S {\n\tx: int\n\tinvariant (Fall() else return 0) > 0\n}\n", "E0101@9:25"},
		{"invariant else fail", decls + "struct S {\n\tx: int\n\tinvariant (Fall() else fail Err) > 0\n}\n", "E0101@9:25"},
		{"test bare return allowed", decls + "test \"ret\" {\n\treturn\n}\n", ""},
		{"test fail allowed", decls + "test \"fail\" {\n\tfail Err\n}\n", ""},
		{"test return value rejected", decls + "test \"ret val\" {\n\treturn 1\n}\n", "E0301@8:9"},
	})
}
