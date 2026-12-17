// Why: name resolution inside signatures and bodies decides what every
// identifier refers to, and each scope rule needs a case.
// What: tests of signatures, readings, bodies, patterns, literals and the
// E0208 unused-name rule.
// How: parses small Mk modules with the helpers_test.go harness, resolves
// them and checks the readings and diagnostics.

package resolve

import (
	"strings"
	"testing"

	"mk/internal/ast"
	"mk/internal/diag"
	"mk/internal/types"
)

func TestFlowNamesParameter(t *testing.T) {
	t.Parallel()
	w := newWorld(t, true)
	b := w.add("main", opt{}, `struct Buf {
    data: []u8
}
First(a: &Buf, b: &Buf): &u8 from a.data { return &a.data[0] }
Put(a: mut List[int], x: int into a) { }
Bad(a: &Buf): &u8 from c { return &a.data[0] }
Ends(a: &Buf, b: mut Buf) ends b { }
Store(a: mut Buf, b: &u8) *b into a { }
`)
	b.want(t, "E0201@6:24")
	if d := b.diags[0]; fact(d, "expected") != "parameter" {
		t.Errorf("%s", b.dump())
	}
	if r := b.ref("a", 1); r.Kind != RefParam {
		t.Errorf("from a: %+v", r)
	}
}

// TestReceiverFlowNamesParameter: a receiver's `into q` binds q as a
// parameter's does, so the method and the free function with the receiver
// as its first parameter name the same index.
func TestReceiverFlowNamesParameter(t *testing.T) {
	t.Parallel()
	w := newWorld(t, true)
	b := w.add("main", opt{}, `struct Names {
    all: List[str]
}
Names.Keys(&self into arena, arena: &Arena) { }
Keys(n: &Names into arena, arena: &Arena) { }
Names.Own(mut self into self) { }
Names.Bad(self into c) { }
`)
	b.want(t, "E0201@7:21")
	for k := 0; k < 2; k++ {
		if r := b.ref("arena", 2*k); r.Kind != RefParam || r.A != 2 {
			t.Errorf("into arena #%d: %+v", k, r)
		}
	}
	if r := b.ref("self", 0); r.Kind != RefParam || r.A != 1 {
		t.Errorf("self into self: %+v", r)
	}
}

func TestSelfWithoutReceiver(t *testing.T) {
	t.Parallel()
	w := newWorld(t, false)
	b := w.add("main", opt{}, "struct P {\n    x: int\n}\nP.Get(&self): &int from self { return &self.x }\nF(p: &P): &int from self { return &p.x }\n")
	b.want(t, "E0201@5:21")
}

func TestFnTypeFlowScope(t *testing.T) {
	t.Parallel()
	w := newWorld(t, false)
	b := w.add("main", opt{}, "F(g: fn(x: &i32): &i32 from x) { }\nG(g: fn(&i32): &i32 from y) { }\n")
	b.want(t, "E0201@2:26")
	if r := b.ref("x", 1); r.Kind != RefParam || r.A != 1 || r.B != 0 {
		t.Errorf("fn type flow: %+v", r)
	}
}

func TestEnsuresResult(t *testing.T) {
	t.Parallel()
	w := newWorld(t, false)
	b := w.add("main", opt{}, "Abs(x: int): int\n    requires x > -100\n    ensures result >= 0\n{\n    return x\n}\nG(): int { return result }\n")
	b.want(t, "E0201@7:19")
	r := b.ref("result", 0)
	if r.Kind != RefResult || types.ItemID(r.B) != w.item("main.Abs").ID {
		t.Errorf("result: %+v", r)
	}
	if r := b.ref("x", 1); r.Kind != RefParam || r.A != 1 || types.ItemID(r.B) != w.item("main.Abs").ID {
		t.Errorf("x in requires: %+v", r)
	}
}

func TestParamNamedResult(t *testing.T) {
	t.Parallel()
	w := newWorld(t, false)
	b := w.add("main", opt{}, "F(result: int): int\n    ensures result > 0\n{\n    return 1\n}\n")
	b.want(t, "E0206@1:3")
}

func TestInvariantSeesFields(t *testing.T) {
	t.Parallel()
	w := newWorld(t, false)
	b := w.add("main", opt{}, "struct Span {\n    lo: int\n    hi: int\n    invariant lo <= hi && self.lo >= 0\n}\n")
	b.want(t)
	if r := b.ref("lo", 1); r.Kind != RefField || r.A != 0 {
		t.Errorf("lo: %+v", r)
	}
	if r := b.ref("hi", 1); r.Kind != RefField || r.A != 1 {
		t.Errorf("hi: %+v", r)
	}
	if r := b.ref("self", 0); r.Kind != RefParam || types.ItemID(r.B) != w.item("main.Span#invariant0").ID {
		t.Errorf("self: %+v", r)
	}
}

func TestContractItems(t *testing.T) {
	t.Parallel()
	w := newWorld(t, false)
	w.add("main", opt{}, "F(x: int): int\n    requires x > 0\n    requires x < 9\n    ensures result > 0\n{\n    return x\n}\n").want(t)
	for _, k := range []string{"main.F#requires0", "main.F#requires1", "main.F#ensures0"} {
		if it := w.item(k); it.Owner != w.item("main.F").ID || it.Kind != types.KindFunc {
			t.Errorf("%s: %+v", k, it)
		}
	}
}

func TestTypeOrExprByParamKind(t *testing.T) {
	t.Parallel()
	w := newWorld(t, false)
	b := w.add("main", opt{}, "struct Buf[const N: int] {\n    x: [N]u8\n}\nstruct Stack2[T] {\n    x: T\n}\nF(n: int) {\n    _ = Cast[i32](n)\n    _ = Buf[16]()\n    _ = Stack2[int]()\n}\n")
	b.want(t)
	got := readings(b)
	want := map[string]Reading{"Cast[i32]": ReadGeneric, "Buf[16]": ReadGeneric, "Stack2[int]": ReadGeneric,
		"i32": ReadType, "16": ReadExpr, "int": ReadType}
	for k, v := range want {
		if got[k] != v {
			t.Errorf("%s: %v, want %v (all %v)", k, got[k], v, got)
		}
	}
}

func TestImportedConstGeneric(t *testing.T) {
	t.Parallel()
	w := newWorld(t, true)
	w.add("m", opt{}, "export struct Buf[const N: int] {\n    x: [N]u8\n}\n")
	b := w.add("main", opt{}, "import m\n\nF(b: m.Buf[16], xs: List[int]) { }\n")
	b.want(t)
	got := readings(b)
	if got["16"] != ReadExpr || got["int"] != ReadType {
		t.Errorf("readings %v", got)
	}
}

func TestIndexIsIndex(t *testing.T) {
	t.Parallel()
	w := newWorld(t, false)
	b := w.add("main", opt{}, "F(xs: []int, i: int): int { return xs[i] }\n")
	b.want(t)
	if got := readings(b); got["xs[i]"] != ReadIndex || got["i"] != ReadExpr {
		t.Errorf("readings %v", got)
	}
}

func TestReadUndecidedOnMember(t *testing.T) {
	t.Parallel()
	w := newWorld(t, false)
	b := w.add("main", opt{}, "struct P {}\nF(p: P) { _ = p.M[int]() }\n")
	b.want(t)
	if got := readings(b); got["p.M[int]"] != ReadUndecided {
		t.Errorf("readings %v", got)
	}
}

func TestGenArgsReadings(t *testing.T) {
	t.Parallel()
	w := newWorld(t, false)
	w.add("std.derive", opt{std: true}, "export Eq(g: int)\n")
	b := w.add("main", opt{noSettle: true}, "import std.derive\n\nstruct User {}\ngen derive.Eq(User, 3, -1, &User)\n")
	got := readings(b)
	if got["User"] != ReadType || got["3"] != ReadExpr || got["-1"] != ReadExpr || got["&User"] != ReadType {
		t.Errorf("readings %v", got)
	}
	b.settle()
	b.want(t)
}

func TestBracketUnaryAsType(t *testing.T) {
	t.Parallel()
	w := newWorld(t, true)
	b := w.add("main", opt{}, "struct G[T] {\n    x: T\n}\nF() {\n    _ = G[&int]()\n    _ = G[mut int]()\n    _ = G[OutOfMemory|Canceled!int]()\n    _ = G[1 + 2]()\n}\n")
	b.want(t, "E0101@8:11")
	if b.diags[0].Phase != diag.PhaseNames {
		t.Error("E0101 not in names")
	}
}

func TestE0206_LocalShadowsLocal(t *testing.T) {
	t.Parallel()
	w := newWorld(t, false)
	b := w.add("main", opt{}, "F(x: int) {\n    y := x\n    if x > 0 {\n        y := 2\n        _ = y\n    }\n    _ = y\n    X := 1\n    _ = X\n}\n")
	b.want(t, "E0206@4:9", "E0206@8:5", "E0207@8:5")
}

func TestSiblingBlocksReuseName(t *testing.T) {
	t.Parallel()
	w := newWorld(t, false)
	b := w.add("main", opt{}, "F(c: bool) {\n    if c {\n        y := 1\n        _ = y\n    } else {\n        y := 2\n        _ = y\n    }\n}\n")
	b.want(t)
}

func TestBindReadsOuterFirst(t *testing.T) {
	t.Parallel()
	w := newWorld(t, false)
	b := w.add("main", opt{}, "F() {\n    x := x + 1\n}\n")
	b.want(t, "E0201@2:10", "E0208@2:5")
}

func TestLabels(t *testing.T) {
	t.Parallel()
	w := newWorld(t, false)
	b := w.add("main", opt{}, "F() {\n    outer: for {\n        inner: for {\n            break outer\n        }\n        Outer: for { continue inner }\n    }\n}\n")
	b.want(t, "E0201@6:31", "E0206@6:9", "E0207@6:9")
	if r := b.ref("outer", 1); r.Kind != RefLabel {
		t.Errorf("break outer: %+v", r)
	}
}

// TestLoopHeadLabel: a loop's head is outside the loop, so a break or
// continue there that names the loop's own label is E0201, the same as any
// unknown label; with an outer loop of that name it names the outer loop,
// and the inner label is still a duplicate.
func TestLoopHeadLabel(t *testing.T) {
	t.Parallel()
	for _, tc := range []struct {
		name, src string
		want      []string
	}{
		{"break in a bind head", "F(c: ?int) {\n    for {\n        inner: for x := (c else break inner) { _ = x }\n    }\n}\n", []string{"E0201@3:39"}},
		{"continue in a bind head", "F(c: ?int) {\n    for {\n        inner: for x := (c else continue inner) { _ = x }\n    }\n}\n", []string{"E0201@3:42"}},
		{"break in a condition head", "F(c: ?bool) {\n    for {\n        inner: for (c else break inner) { }\n    }\n}\n", []string{"E0201@3:34"}},
		{"break in a range head", "F(c: ?int) {\n    for {\n        inner: for i in 0..(c else break inner) { _ = i }\n    }\n}\n", []string{"E0201@3:42"}},
		{"outer loop of the same name", "F(c: ?int) {\n    inner: for {\n        inner: for x := (c else break inner) { _ = x }\n    }\n}\n", []string{"E0206@3:9"}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()
			w := newWorld(t, false)
			b := w.add("main", opt{}, tc.src)
			b.want(t, tc.want...)
			if tc.want[0] == "E0206@3:9" {
				// Idents: the outer label, the inner label, the break's.
				if r, outer := b.ref("inner", 2), b.ref("inner", 0); r.Kind != RefLabel || r.A != outer.A {
					t.Errorf("break inner: %+v, want the outer loop's %+v\n%s", r, outer, b.dump())
				}
			}
		})
	}
}

func TestUnknownLabel(t *testing.T) {
	t.Parallel()
	w := newWorld(t, false)
	b := w.add("main", opt{}, "F() {\n    for { break nowhere }\n}\n")
	b.want(t, "E0201@2:17")
	if fact(b.diags[0], "expected") != "label" {
		t.Errorf("%s", b.dump())
	}
}

func TestIsNeedsTypeParam(t *testing.T) {
	t.Parallel()
	w := newWorld(t, false)
	b := w.add("main", opt{}, "struct P {}\nF[T](x: T) {\n    if T is u8 { }\n    if P is u8 { }\n}\n")
	b.want(t, "E0201@4:8")
	if fact(b.diags[0], "expected") != "type parameter" {
		t.Errorf("%s", b.dump())
	}
}

func TestDestructureBindings(t *testing.T) {
	t.Parallel()
	w := newWorld(t, false)
	b := w.add("main", opt{}, "struct Point {\n    x: int\n    y: int\n}\nF(p: Point) {\n    Point(x, y) := p\n    var (a, b) := (a: 1, b: 2)\n    _ = x + y + a + b\n}\n")
	b.want(t)
	body := itemInfo(b, "main.F").Body
	if len(body.Locals) != 6 || body.Locals[2].Kind != LocalDestr || !body.Locals[4].Var {
		t.Errorf("locals %+v", body.Locals)
	}
}

func TestRecordLitBareFieldIsUse(t *testing.T) {
	t.Parallel()
	w := newWorld(t, false)
	b := w.add("main", opt{}, "F(x: int) {\n    r := (x)\n    _ = r\n    _ = (a: 1, A: 2)\n}\n")
	b.want(t, "E0206@4:16")
	if r := b.ref("x", 1); r.Kind != RefParam {
		t.Errorf("(x): %+v", r)
	}
}

func TestElseBinding(t *testing.T) {
	t.Parallel()
	w := newWorld(t, true)
	b := w.add("main", opt{}, "G(): OutOfMemory!int { return 1 }\nF(): int {\n    v := G() else e { return 0 }\n    return v\n}\n")
	b.want(t, "E0208@3:19")
	b2 := w.add("m2", opt{}, "G(): OutOfMemory!int { return 1 }\nF(): int {\n    v := G() else e { _ = e\n return 0 }\n    return v\n}\n")
	b2.want(t)
}

func TestScopeBinding(t *testing.T) {
	t.Parallel()
	w := newWorld(t, true)
	b := w.add("main", opt{}, "W() { }\nF(io: Io) {\n    scope s := io.Scope() {\n        s.go W()\n    }\n}\n")
	b.want(t)
}

func TestErrorTypeTest(t *testing.T) {
	t.Parallel()
	w := newWorld(t, true)
	b := w.add("main", opt{}, "error Full\nF(x: Full|OutOfMemory!int) {\n    match x {\n        err(Full) { }\n        err(OutOfMemory) { }\n        ok(v) { _ = v }\n    }\n}\n")
	b.want(t)
	if r := b.ref("Full", 2); r.Kind != RefItem {
		t.Errorf("err(Full): %+v", r)
	}
}

// TestConstIsAValueTest: a const in a pattern, bare, in an alternative or
// nested, names the const (a value test), never a binding.
func TestConstIsAValueTest(t *testing.T) {
	t.Parallel()
	w := newWorld(t, false)
	b := w.add("main", opt{}, "const Max = 3\nF(x: int, y: ?int) {\n    match x {\n        Max { }\n        1 | Max { }\n        _ { }\n    }\n    match y {\n        some(Max) { }\n        _ { }\n    }\n}\n")
	b.want(t)
	for n := 1; n <= 3; n++ {
		if r := b.ref("Max", n); r.Kind != RefItem {
			t.Errorf("Max #%d: %+v", n, r)
		}
	}
}

func TestBareOkIsE0101(t *testing.T) {
	t.Parallel()
	w := newWorld(t, true)
	b := w.add("main", opt{}, "F(x: OutOfMemory!int) {\n    match x {\n        ok { }\n        _ { }\n    }\n}\n")
	b.want(t, "E0101@3:9")
}

// A pattern binding that is not snake_case is E0207, at the top of an arm
// or in a payload, used or not, with no proven recase: the arm it stands in
// matches every value. A const is a value test and a snake_case name a
// binding, neither of them a diagnostic. A recase that is not declarable
// (`None` to `none`) is not offered.
func TestPascalBindingIsE0207(t *testing.T) {
	t.Parallel()
	w := newWorld(t, false)
	b := w.add("main", opt{}, "enum Color { Red\n Green }\nconst Limit = 3\nF(c: Color, x: int, y: ?int): int {\n    match c {\n        Red { }\n        other { _ = other }\n    }\n    match y {\n        some(Lmit) { return Lmit }\n        none { }\n    }\n    return match x {\n        Limit { 1 }\n        Color { Color }\n    }\n}\nG(y: ?int): int {\n    return match y {\n        some(v) { v }\n        None { 0 }\n    }\n}\n")
	b.want(t, "E0207@6:9", "E0207@10:14", "E0207@15:9", "E0207@21:9")
	for _, d := range b.info.Diags {
		if len(d.Fixes) != 0 && d.Fixes[0].Class == diag.Proven {
			t.Errorf("%s: a proven fix %+v", d.Message, d.Fixes[0])
		}
		for _, a := range d.Alternatives {
			if strings.Contains(a, "`none`") {
				t.Errorf("%s: offers an undeclarable name: %s", d.Message, a)
			}
		}
	}
}

// A binding spelled as a const generic in scope is E0206, a pattern's with
// no proven rename. A binding that differs from it in case only is no
// shadow, nor is one spelled as a type parameter.
func TestBindingShadowsConstParam(t *testing.T) {
	t.Parallel()
	w := newWorld(t, false)
	b := w.add("main", opt{}, "F[const N: int, const k: int, T](x: int, t: T): int {\n    n := x\n    match x {\n        N { return N }\n        _ { }\n    }\n    k := n\n    _ = t\n    return k\n}\nG[const k: int](k: int) { }\n")
	b.want(t, "E0206@4:9", "E0206@7:5", "E0206@11:17")
	for _, d := range b.info.Diags {
		if d.At.Start == b.info.Diags[0].At.Start && len(d.Fixes) != 0 && d.Fixes[0].Class == diag.Proven {
			t.Errorf("pattern E0206 has a proven fix %+v", d.Fixes[0])
		}
	}
}

// A destructure cannot fail: a binding of one, nested or not, in a
// statement or a loop head, keeps a local's E0207 with its proven recase,
// and an unused one in a loop head keeps E0208's hint to write `_`.
func TestDestructureBindingKeepsRecase(t *testing.T) {
	t.Parallel()
	w := newWorld(t, false)
	b := w.add("main", opt{}, "struct P { x: int\n y: int }\nF(p: P, q: (a: int, b: P), rs: [](c: int, d: int)): int {\n    P(X, y) := p\n    (a, b: P(x: Z, y: _)) := q\n    var s := X + y + a + Z\n    for (c, d: W) in rs {\n        s += c + W\n    }\n    for (c, d: e) in rs {\n        s += c\n    }\n    return s\n}\n")
	b.want(t, "E0207@4:7", "E0207@5:17", "E0207@7:16", "E0208@10:16")
	for _, d := range b.info.Diags {
		if d.Code == diag.E0208 {
			if len(d.Alternatives) == 0 || !strings.Contains(d.Alternatives[0], "`_`") {
				t.Errorf("%s: no hint to write `_`: %v", d.Message, d.Alternatives)
			}
			continue
		}
		if len(d.Fixes) == 0 || d.Fixes[0].Class != diag.Proven {
			t.Errorf("%s: no proven recase", d.Message)
		}
	}
}

// An `if x := e` binding always binds, so it takes a local's rules: E0207
// with the proven recase, and over a const generic E0206 with the proven
// rename.
func TestIfBindingKeepsCaseRule(t *testing.T) {
	t.Parallel()
	w := newWorld(t, false)
	b := w.add("main", opt{}, "F(o: ?int): int {\n    if X := o {\n        return X\n    }\n    return 0\n}\nG[const n: int](o: ?int): int {\n    if n := o {\n        return n\n    }\n    return 0\n}\n")
	b.want(t, "E0207@2:8", "E0206@8:8")
	for _, d := range b.info.Diags {
		if len(d.Fixes) == 0 || d.Fixes[0].Class != diag.Proven {
			t.Errorf("%s: no proven fix", d.Message)
		}
	}
}

func TestBindingShadowsLocal(t *testing.T) {
	t.Parallel()
	w := newWorld(t, false)
	b := w.add("main", opt{}, "F(x: ?int) {\n    v := 1\n    match x {\n        some(v) { _ = v }\n        none { }\n    }\n    _ = v\n}\n")
	b.want(t, "E0206@4:14")
	if d := b.info.Diags[0]; len(d.Fixes) == 0 || d.Fixes[0].Class != diag.Proven {
		t.Errorf("a snake_case binding over a local lost its proven rename: %+v", d)
	}
}

func TestAltNameMustResolve(t *testing.T) {
	t.Parallel()
	w := newWorld(t, true)
	b := w.add("main", opt{}, "error Full\nF(x: Full|OutOfMemory!int) {\n    match x {\n        err(Full | Nope) { }\n        _ { }\n    }\n}\n")
	b.want(t, "E0201@4:20")
}

func TestAltPatternSharedBindings(t *testing.T) {
	t.Parallel()
	w := newWorld(t, false)
	b := w.add("main", opt{}, `enum Move {
    Walk(dx: int)
    Jump(dx: int)
    Pair(a: int, b: int)
    Rest
}
F(m: Move): int {
    match m {
        .Walk(dx) | .Jump(dx) if dx > 0 { return dx }
        _ { return 0 }
    }
}
`)
	b.want(t)
	r0 := b.ref("dx", 2)
	r1 := b.ref("dx", 3)
	ru := b.ref("dx", 4)
	rb := b.ref("dx", 5)
	if r0.Kind != RefLocal || r0 != r1 || r0 != ru || r0 != rb {
		t.Errorf("alt refs differ: %+v %+v %+v %+v", r0, r1, ru, rb)
	}
}

func TestAltPatternBindingErrors(t *testing.T) {
	t.Parallel()
	// Missing binding in second alternative.
	w := newWorld(t, false)
	w.add("main", opt{}, "enum M {\n    A(dx: int)\n    B\n}\nF(m: M) {\n    match m {\n        .A(dx) | .B { }\n    }\n}\n").want(t, "E0101@7:18")

	// Different binding names across alternatives.
	w2 := newWorld(t, false)
	w2.add("main", opt{}, "enum M {\n    A(dx: int)\n    B(dy: int)\n}\nF(m: M) {\n    match m {\n        .A(dx) | .B(dy) { }\n    }\n}\n").want(t, "E0101@7:9", "E0101@7:18")

	// Duplicate binding within one alternative still reports E0206.
	w3 := newWorld(t, false)
	w3.add("main", opt{}, "enum M {\n    P(a: int, b: int)\n    Q(a: int)\n}\nF(m: M) {\n    match m {\n        .P(a: x, b: x) | .Q(a: x) { _ = x }\n    }\n}\n").want(t, "E0206@7:21", "E0208@7:21")

	// Shadowing outer local still reports E0206 once.
	w4 := newWorld(t, false)
	w4.add("main", opt{}, "enum M {\n    A(dx: int)\n    B(dx: int)\n}\nF(m: M) {\n    dx := 1\n    _ = dx\n    match m {\n        .A(dx) | .B(dx) { _ = dx }\n    }\n}\n").want(t, "E0206@9:12")

	// Unused shared binding reports E0208 once.
	w5 := newWorld(t, false)
	w5.add("main", opt{}, "enum M {\n    A(dx: int)\n    B(dx: int)\n}\nF(m: M) {\n    match m {\n        .A(dx) | .B(dx) { }\n    }\n}\n").want(t, "E0208@7:12")
}

func TestMultiScrutineeAndGuardScope(t *testing.T) {
	t.Parallel()
	w := newWorld(t, false)
	w.add("main", opt{}, "enum E {\n    Int(x: int)\n    None\n}\nF(a: E, b: E): int {\n    match a, b {\n        .Int(x), .Int(y) if x > y { return x }\n        _, _ { return 0 }\n    }\n}\n").want(t)

	// Guard marks binding as used even if body doesn't mention it.
	w2 := newWorld(t, false)
	w2.add("main", opt{}, "F(a: int, b: int): int {\n    match a, b {\n        x, y if x > y { return 1 }\n        _, _ { return 0 }\n    }\n}\n").want(t)

	// Same binding name in two columns of one arm is E0206.
	w3 := newWorld(t, false)
	w3.add("main", opt{}, "F(a: int, b: int) {\n    match a, b {\n        x, x { _ = x }\n    }\n}\n").want(t, "E0208@3:9", "E0206@3:12")
}

func TestTrueFalsePatterns(t *testing.T) {
	t.Parallel()
	w := newWorld(t, false)
	b := w.add("main", opt{}, "F(c: bool) {\n    match c {\n        true { }\n        false { }\n    }\n}\n")
	b.want(t)
	if r := b.ref("true", 0); r.Kind != RefUniverse {
		t.Errorf("true: %+v", r)
	}
}

func TestLiteralParamShadows(t *testing.T) {
	t.Parallel()
	w := newWorld(t, false)
	b := w.add("main", opt{}, "F(x: int) {\n    g := fn(x: int): int { return x }\n    _ = g\n}\n")
	b.want(t, "E0206@2:13")
}

func TestLiteralKeys(t *testing.T) {
	t.Parallel()
	w := newWorld(t, false)
	w.add("main", opt{}, "F() {\n    a := fn() { b := fn() { }\n b() }\n    c := fn() { }\n    a()\n    c()\n}\n").want(t)
	for _, k := range []string{"main.F#fn0", "main.F#fn0#fn0", "main.F#fn1"} {
		w.item(k)
	}
}

func TestLabelsDoNotCrossLiteral(t *testing.T) {
	t.Parallel()
	w := newWorld(t, false)
	b := w.add("main", opt{parseErrors: true}, "F() {\n    outer: for {\n        g := fn() { for { break outer } }\n        g()\n    }\n}\n")
	if len(b.only(diag.E0201)) != 1 {
		t.Errorf("%s", b.dump())
	}
}

func TestE0208_UnusedLocal(t *testing.T) {
	t.Parallel()
	w := newWorld(t, false)
	b := w.add("main", opt{}, "F(p: int) {\n    x := 1\n    y := p\n    z := G()\n}\nG(): int { return 1 }\n")
	b.want(t, "E0208@2:5", "E0208@3:5", "E0208@4:5")
	if len(b.diags[0].Fixes) != 1 || len(b.diags[2].Fixes) != 0 {
		t.Errorf("%s", b.dump())
	}
}

func TestE0208_UnusedLoopBinding(t *testing.T) {
	t.Parallel()
	w := newWorld(t, false)
	b := w.add("main", opt{}, "F(xs: []int) {\n    for i, x in xs { _ = x }\n}\n")
	b.want(t, "E0208@2:9")
	if len(b.diags[0].Alternatives) == 0 {
		t.Errorf("%s", b.dump())
	}
}

func TestE0208_ParametersExempt(t *testing.T) {
	t.Parallel()
	w := newWorld(t, false)
	w.add("main", opt{}, "Use[T](x: &T) { }\nstruct P {}\nP.Override(&self, n: int) { }\n").want(t)
}

func TestE0208_TestPreludeExempt(t *testing.T) {
	t.Parallel()
	w := newWorld(t, false)
	b := w.add("main", opt{testPrelude: "Helper() {\n    unused := 1\n}\n"}, "F() { Helper() }\n")
	b.want(t)
}

func TestE0208_AssignmentCounts(t *testing.T) {
	t.Parallel()
	w := newWorld(t, false)
	w.add("main", opt{}, "F() {\n    var x := 1\n    x = 2\n}\n").want(t)
}

func TestE0208_PhaseIsTypes(t *testing.T) {
	t.Parallel()
	w := newWorld(t, false)
	b := w.add("main", opt{}, "F() {\n    x := 1\n}\n")
	if b.diags[0].Phase != diag.PhaseTypes {
		t.Errorf("phase %v", b.diags[0].Phase)
	}
}

// itemInfo finds an ItemInfo by key.
func itemInfo(b *built, key string) *ItemInfo {
	for _, it := range b.info.Items {
		if b.w.items.Get(it.Item).Key.String() == key {
			return it
		}
	}
	b.w.t.Fatalf("no item info %s", key)
	return nil
}

// readings maps each node with a reading to it, by its source text.
func readings(b *built) map[string]Reading {
	out := map[string]Reading{}
	for _, fi := range b.info.Files {
		text := b.w.sm.File(fi.FileID).Text
		ast.Inspect(fi.File, func(n ast.Node) bool {
			if n == nil {
				return false
			}
			if r := fi.Readings[n.ID()]; r != ReadingNone {
				s := n.Span()
				out[text[s.Start:s.End]] = r
			}
			return true
		})
	}
	return out
}

// TestPerFieldClauseNames: a per-field clause's sources name
// parameters (E0201 otherwise), on a signature and on a fn type; the field
// names are check's (E0203), so resolve binds none of them.
func TestPerFieldClauseNames(t *testing.T) {
	t.Parallel()
	w := newWorld(t, false)
	b := w.add("main", opt{}, "struct P {\n    a: &i32\n    b: &i32\n}\nF(a: &i32, x: &i32): P from (a: x, b: zz) { return P(a: x, b: x) }\nG(g: fn(x: &i32, y: &i32): P from (a: x, b: q)) { }\n")
	b.want(t, "E0201@5:39 E0201@6:45")
	if r := b.ref("x", 1); r.Kind != RefParam || r.A != 2 {
		t.Errorf("a source of the clause: %+v", r)
	}
	if r := b.ref("a", 2); r.Kind == RefParam {
		t.Errorf("the clause's field name bound to a parameter: %+v", r)
	}
}
