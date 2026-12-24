// Why: the renames of E0206 and the recases of E0207 edit every use, so a use
// given to the wrong declaration, or a new name that already means something,
// changes the program.
//
// What: TestRename_Edits, TestRename_Alternatives, TestRename_Names and
// TestRename_Work.
//
// How: resolves a module, applies the proven fixes and compares the text, or
// checks that only an alternative is offered and what it says. The work of
// many fixes is counted in names looked at, never timed.

package resolve

import (
	"fmt"
	"strings"
	"testing"

	"mk/internal/diag"
)

// TestRename_Edits: a proven rename moves the declaration with its uses, in
// fn literals, shorthands and asm operands too, onto a name that nothing in
// the item has under the rule that ignores case and underscores.
func TestRename_Edits(t *testing.T) {
	t.Parallel()
	const p = "struct P {\n    n: int\n}\n"
	const generic = "struct Box[T, const k: int] {\n    aB: T\n}\nBox[T, k].New(n: T): T { return n }\nenum Tree[T] {\n    Leaf(aB: T)\n}\n" +
		"Tree[T].New(n: T): T { return n }\ntype Leafy = Tree[int]\nG(): int { return 1 }\n"
	for _, c := range []struct{ name, src, want string }{
		{"inner scope", "F(a: int) {\n    if a > 0 {\n        a := 7\n        _ = a\n    }\n    _ = a\n}\n",
			"F(a: int) {\n    if a > 0 {\n        a2 := 7\n        _ = a2\n    }\n    _ = a\n}\n"},
		{"digit taken by a later local", "F(a: int) {\n    if a > 0 {\n        a := 7\n        _ = a\n    }\n    a_2 := a\n    _ = a_2\n}\n",
			"F(a: int) {\n    if a > 0 {\n        a3 := 7\n        _ = a3\n    }\n    a_2 := a\n    _ = a_2\n}\n"},
		{"two renames in one item", "F(a: int) {\n    if a > 0 {\n        a := 7\n        _ = a\n    } else {\n        a := 8\n        _ = a\n    }\n}\n",
			"F(a: int) {\n    if a > 0 {\n        a2 := 7\n        _ = a2\n    } else {\n        a3 := 8\n        _ = a3\n    }\n}\n"},
		{"pattern shorthand", p + "F(n: int, p: P) {\n    if n > 0 {\n        P(n) := p\n        _ = n\n    }\n}\n",
			p + "F(n: int, p: P) {\n    if n > 0 {\n        P(n: n2) := p\n        _ = n2\n    }\n}\n"},
		{"record shorthand", "F(maxSize: int) {\n    r := (maxSize)\n    _ = r\n}\n",
			"F(max_size: int) {\n    r := (maxSize: max_size)\n    _ = r\n}\n"},
		{"capture", "F(maxSize: int) {\n    f := fn(): int { return maxSize }\n    _ = f\n}\n",
			"F(max_size: int) {\n    f := fn(): int { return max_size }\n    _ = f\n}\n"},
		{"capture of a capture", "F(maxSize: int) {\n    f := fn(): int {\n        g := fn(): int { return maxSize }\n        return g()\n    }\n    _ = f\n}\n",
			"F(max_size: int) {\n    f := fn(): int {\n        g := fn(): int { return max_size }\n        return g()\n    }\n    _ = f\n}\n"},
		{"same scope, no later use", "F() {\n    a := 4\n    _ = a\n    a := 7\n}\n",
			"F() {\n    a := 4\n    _ = a\n    a2 := 7\n}\n"},
		{"duplicate item, no use", "F() {}\nF() {}\n", "F() {}\nF2() {}\n"},
		{"elements of a capture", "F(aB: int, fs: [2]fn(int): int) {\n    f := fn(): int { return fs[0](aB) + fs[1].M(aB) }\n    _ = f\n}\n",
			"F(a_b: int, fs: [2]fn(int): int) {\n    f := fn(): int { return fs[0](a_b) + fs[1].M(a_b) }\n    _ = f\n}\n"},
		{"two scopes, one miscased name", "F(c: bool) {\n    if c {\n        maxSize := 1\n        _ = maxSize\n    } else {\n        maxSize := 2\n        _ = maxSize\n    }\n}\n",
			"F(c: bool) {\n    if c {\n        max_size := 1\n        _ = max_size\n    } else {\n        max_size := 2\n        _ = max_size\n    }\n}\n"},
		{"a label of the same name", "F(Outer: int) {\n    outer: for {\n        _ = Outer\n        break outer\n    }\n}\n",
			"F(outer: int) {\n    outer: for {\n        _ = outer\n        break outer\n    }\n}\n"},
		{"members stay", p + "F(N: int, p: P) {\n    _ = P(n: N + p.n)\n}\n", p + "F(n: int, p: P) {\n    _ = P(n: n + p.n)\n}\n"},
		{"calls of generic members", generic + "F(aB: int) {\n    _ = Box[int, 1 + 1].New(aB)\n    _ = Tree[int].New(aB)\n    _ = Leafy.New(aB)\n}\n",
			generic + "F(a_b: int) {\n    _ = Box[int, 1 + 1].New(a_b)\n    _ = Tree[int].New(a_b)\n    _ = Leafy.New(a_b)\n}\n"},
		{"generic constructions", generic + "F(aB: int) {\n    _ = Box[int, 1 + 1](aB)\n    _ = Tree[int].Leaf(aB)\n    _ = Tree[int].Leaf[int](aB)\n    _ = Leafy.Leaf(aB)\n}\n",
			generic + "F(a_b: int) {\n    _ = Box[int, 1 + 1](aB: a_b)\n    _ = Tree[int].Leaf(aB: a_b)\n    _ = Tree[int].Leaf[int](aB: a_b)\n    _ = Leafy.Leaf(aB: a_b)\n}\n"},
		{"constructions check refuses", generic + "F(aB: int) {\n    _ = (Box[int, 1])(aB)\n    _ = (Tree[int]).Leaf(aB)\n}\n",
			generic + "F(a_b: int) {\n    _ = (Box[int, 1])(aB: a_b)\n    _ = (Tree[int]).Leaf(aB: a_b)\n}\n"},
		{"members of values", "F(aB: int, x: int, xs: [2]int) {\n    _ = G().M(aB)\n    _ = G().f.M(aB)\n    _ = (x).M(aB)\n    _ = xs[0].M(aB)\n    _ = x.f[0].M(aB)\n    _ = x.f[0](aB)\n    _ = G().f[0](aB)\n    _ = xs[0](aB)\n    _ = \"a\".M(aB)\n}\nG(): int { return 1 }\n",
			"F(a_b: int, x: int, xs: [2]int) {\n    _ = G().M(a_b)\n    _ = G().f.M(a_b)\n    _ = (x).M(a_b)\n    _ = xs[0].M(a_b)\n    _ = x.f[0].M(a_b)\n    _ = x.f[0](a_b)\n    _ = G().f[0](a_b)\n    _ = xs[0](a_b)\n    _ = \"a\".M(a_b)\n}\nG(): int { return 1 }\n"},
		{"members of a primitive and a type parameter", "F[T](aB: int) {\n    _ = str.Of(aB)\n    _ = T.Of(aB)\n}\n", "F[T](a_b: int) {\n    _ = str.Of(a_b)\n    _ = T.Of(a_b)\n}\n"},
	} {
		w := newWorld(t, true)
		b := w.add("main", opt{}, c.src)
		if got := applyProven(t, w, b, c.src); got != c.want {
			t.Errorf("%s:\n%s\nwant\n%s", c.name, got, c.want)
		}
	}
}

// TestRename_Alternatives: a second declaration of one spelling in one scope
// with later uses, and a recase onto a name with a meaning in the
// declaration's scope, have no proven fix; the alternative says what to do.
func TestRename_Alternatives(t *testing.T) {
	t.Parallel()
	for _, c := range []struct {
		name, src string
		code      diag.Code
		alt       string
	}{
		{"two locals", "F() {\n    a := 4\n    a := 7\n    _ = a\n    _ = a\n}\n", diag.E0206,
			"rename one of the two, this one to `a2`, and each use that means it: 4:9, 5:9"},
		{"parameter and local", "F(a: int) {\n    a := 7\n    _ = a\n}\n", diag.E0206, "this one to `a2`, and each use that means it: 3:9"},
		{"two parameters", "F(a: int, a: int) {\n    _ = a\n}\n", diag.E0206, "this one to `a2`, and each use that means it: 2:9"},
		{"two columns of a pattern", "F(p: (x: int, y: int)) {\n    (x: a, y: a) := p\n    _ = a\n}\n", diag.E0206, "this one to `a2`"},
		{"two functions", "Get() {}\nGet() {}\nF() {\n    Get()\n}\n", diag.E0206, "this one to `Get2`, and each use that means it: 4:5"},
		{"recase onto a parameterless const generic", "F[const n: int]() {\n    N := 1\n    _ = N\n    _ = n\n}\n", diag.E0207, "rename `N` to a free snake_case name"},
		{"member of an unknown name", "F(aB: int) {\n    _ = Gone[int].New(aB)\n}\n", diag.E0207, "a bare argument may also name a field at 2:23"},
		{"bracketed member of an unknown name", "F(aB: int) {\n    _ = Gone.New[int](aB)\n}\n", diag.E0207, "a bare argument may also name a field at 2:23"},
		{"unknown generic", "F(aB: int) {\n    _ = Gone[int](aB)\n}\n", diag.E0207, "a bare argument may also name a field at 2:19"},
		{"unknown variant", "enum E[T] {\n    V(n: T)\n}\nF(aB: int) {\n    _ = E[int].W(aB)\n}\n", diag.E0207, "a bare argument may also name a field at 5:18"},
		{"recase onto a keyword", "F(Match: int) {\n    _ = Match\n}\n", diag.E0207, "rename `Match` to a free snake_case name"},
	} {
		w := newWorld(t, true)
		b := w.add("main", opt{}, c.src)
		found := false
		for _, d := range b.diags {
			if d.Code != c.code {
				continue
			}
			found = true
			if len(d.Fixes) != 0 || !strings.Contains(strings.Join(d.Alternatives, "|"), c.alt) {
				t.Errorf("%s: fixes %v, alternatives %q, want %q", c.name, d.Fixes, d.Alternatives, c.alt)
			}
		}
		if !found {
			t.Errorf("%s: no %v:\n%s", c.name, c.code, b.dump())
		}
	}
}

// TestRename_Names: Info.Names follows a capture to the local it captures.
func TestRename_Names(t *testing.T) {
	t.Parallel()
	w := newWorld(t, true)
	src := "F(k: int) {\n    f := fn(): int { return k }\n    _ = f\n}\n"
	b := w.add("main", opt{}, src)
	var ks []Ref
	for _, n := range b.info.Names(b.info.Files[0], w.in) {
		if src[n.Span.Start:n.Span.End] == "k" {
			ks = append(ks, n.Ref)
		}
	}
	if len(ks) != 2 || ks[0].Kind != RefParam || ks[0] != ks[1] {
		t.Errorf("the names k are %+v, want one parameter twice", ks)
	}
}

// TestRename_Work: the names looked at grow with the module, not with its
// fixes times its names. Twice the declarations cost about twice as much.
func TestRename_Work(t *testing.T) {
	t.Parallel()
	for _, c := range []struct {
		name string
		src  func(n int) string
	}{
		{"one miscased local in each function", func(n int) string {
			var b strings.Builder
			for i := range n {
				fmt.Fprintf(&b, "F%d(a: int): int {\n    maxSize := a\n    b := maxSize + a\n    return b + maxSize\n}\n", i)
			}
			return b.String()
		}},
		{"one shadowing local in each function", func(n int) string {
			var b strings.Builder
			for i := range n {
				fmt.Fprintf(&b, "F%d(a: int): int {\n    if a > 0 {\n        a := 7\n        return a\n    }\n    return a\n}\n", i)
			}
			return b.String()
		}},
		{"many shadowing locals in one function", func(n int) string {
			return "F(a: int) {\n" + strings.Repeat("    if a > 0 {\n        a := 7\n        _ = a\n    }\n", n) + "}\n"
		}},
		{"many miscased locals in one function", func(n int) string {
			var b strings.Builder
			b.WriteString("F(a: int) {\n")
			for i := range n {
				fmt.Fprintf(&b, "    maxSize%d := a\n    _ = maxSize%d\n", i, i)
			}
			return b.String() + "}\n"
		}},
		{"miscased functions", func(n int) string {
			var b strings.Builder
			for i := range n {
				fmt.Fprintf(&b, "get_%d() {}\nF%d() {\n    get_%d()\n}\n", i, i, i)
			}
			return b.String()
		}},
		{"one function many times", func(n int) string { return strings.Repeat("F() {}\n", n) }},
	} {
		steps := func(n int) int {
			w := newWorld(t, true)
			b := w.add("main", opt{}, c.src(n))
			fixes := 0
			for _, d := range b.diags {
				fixes += len(d.Fixes)
			}
			if fixes < n-1 {
				t.Fatalf("%s: %d fixes for %d names", c.name, fixes, n)
			}
			return b.m.renameSteps
		}
		if one, two := steps(100), steps(200); one == 0 || two > one*5/2 {
			t.Errorf("%s: %d names looked at for 100 fixes, %d for 200", c.name, one, two)
		}
	}
}
