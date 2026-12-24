// Why: an operand is read at its own position (doc/memory.md, R13), so a call
// must be accepted exactly when the same call is with that operand read into a
// local on the line before. One missed kind of read rejects sound code, and
// one read moved too far would accept a conflict.
// What: TestOperandLoadMatchesLocal (a read, then a borrow) and
// TestWriteLoadMatchesLocal (assignments, operators, literals, and later reads
// and moves).
// How: every source of a loan, times every form, times the source used again
// or not, is written twice, direct and through a local, and the two functions
// must get the same codes from a full check (comparePairs). An operand written
// before the tested read goes into a local before it in the second function, so
// both read in the same order. A minimum of accepted and rejected pairs keeps
// a table from becoming one-sided.

package driver

import (
	"fmt"
	"slices"
	"strings"
	"testing"
)

const loadOrderPrelude = `struct V {
    s: []int
    n: int
}

struct M {
    s: mut []int
    n: int
}

struct P {
    a: int
    b: int
}

struct Mut {
    v: int
    r: mut [2]int
}

struct Shared {
    r: &[2]int
    v: int
}

MakeV(s: []int): V from s {
    return V(s: s, n: 9)
}

MakeM(s: mut []int): M from s {
    return M(s: s, n: 9)
}

First(v: int, r: mut [2]int) {
    r[0] = v
}

Last(r: mut [2]int, v: int) {
    r[0] = v
}

Look(v: int, r: &[2]int) {
    UseInt(v + r[0])
}

UseInt(x: int) {
    Assert(x > -9)
}

`

func TestOperandLoadMatchesLocal(t *testing.T) {
	t.Parallel()
	reads := []struct{ setup, read string }{
		{"h := a[..]", "h[1]"},
		{"h := &a", "h[i]"},
		{"h := &a[1]", "*h"},
		{"h := mut a[..]", "h[i]"},
		{"h := mut a[0]", "*h"},
		{"h := V(s: a[..], n: 9)", "h.n"},
		{"h := V(s: a[..], n: 9)", "h.s[1]"},
		{"h := MakeV(a[..])", "h.n"},
		{"h := MakeV(a[..])", "h.s[i]"},
		{"h := MakeM(mut a[..])", "h.n"},
		{"h := MakeM(mut a[..])", "h.s[1]"},
		{"h := [MakeV(a[..]), MakeV(b[..])]", "h[i].n"},
		{"h := [a[..], b[..]]", "h[1][i]"},
		{"h := (s: a[..], k: 3)", "h.k"},
		{"w := MakeV(a[..])\n    h := &w", "h.n"},
		{"h := mut b[..]", "h[1]"},
		{"h := &b", "a[1]"},
		{"h := &b", "MakeV(a[..]).n"},
		{"h := &b", "p.a"},
		{"h := &b", "xs[i]"},
		{"h := &b", "v.n"},
	}
	forms := []string{
		"First(@, mut a)",
		"Last(mut a, @)",
		"Look(@, &a)",
		"x := Mut(v: @, r: mut a)\n    x.r[0] = x.v",
		"x := Shared(r: &a, v: @)\n    UseInt(x.v + x.r[0])",
		"x := (r: mut a, v: @)\n    x.r[0] = x.v",
		"x := mut a[@..]\n    x[0] = 1",
		"x := a[..@]\n    UseInt(x.Len())",
	}
	uses := []string{"", "\n    k := &h\n    _ = k"}

	var pairs []loadPair
	for _, r := range reads {
		for _, f := range forms {
			for _, u := range uses {
				pairs = append(pairs, loadPair{r.setup, strings.ReplaceAll(f, "@", r.read) + u,
					"e := " + r.read + "\n    " + strings.ReplaceAll(f, "@", "e") + u})
			}
		}
	}
	comparePairs(t, loadOrderPrelude, `F%d(p: &P, xs: []int, v: V) {
    var a := [3, 4]
    var b := [5, 6]
    var i := 1
    i = 0
    b[1] = p.b + xs[i] + v.n
    a[1] = b[1]
    %s
    _ = &h
    %s
}

`, pairs, 100, 50)
}

// loadPair is one setup and the statements after it, written directly and
// with the tested read in a local.
type loadPair struct{ setup, direct, local string }

// comparePairs checks prelude and both functions of every pair (form is the
// function's text, given its number, the setup and the statements) and reports
// each pair whose functions get different codes. Only borrow codes may appear.
func comparePairs(t *testing.T, prelude, form string, pairs []loadPair, minAccepted, minRejected int) {
	t.Helper()
	var src strings.Builder
	src.WriteString(prelude)
	var starts []int
	var texts []string
	line := strings.Count(prelude, "\n") + 1
	add := func(setup, body string) {
		text := fmt.Sprintf(form, len(texts), setup, body)
		starts, texts = append(starts, line), append(texts, text)
		src.WriteString(text)
		line += strings.Count(text, "\n")
	}
	for _, p := range pairs {
		add(p.setup, p.direct)
		add(p.setup, p.local)
	}
	res := checkText(t, src.String())
	codes := make([][]string, len(texts))
	for _, d := range res.Report.Diags {
		c := d.Diag.Code.String()
		at := int(res.Sources.LineCol(d.Diag.At.StartPos()).Line)
		k, ok := slices.BinarySearch(starts, at)
		if !ok {
			k--
		}
		if k < 0 || c != "E0401" && c != "E0501" && c != "E0502" && c != "E0503" && c != "E0504" {
			t.Fatalf("%s %s, line %d of:\n%s", c, d.Diag.Message, at-starts[max(k, 0)]+1, texts[max(k, 0)])
		}
		codes[k] = append(codes[k], c)
	}
	for _, c := range codes {
		slices.Sort(c) // the two forms report at different places
	}
	accepted, rejected := 0, 0
	for k := 0; k < len(texts); k += 2 {
		direct, local := codes[k], codes[k+1]
		if !slices.Equal(direct, local) {
			t.Errorf("direct %v, through a local %v:\n%s", direct, local, texts[k])
		}
		if len(local) == 0 {
			accepted++
		} else {
			rejected++
		}
	}
	t.Logf("%d accepted and %d rejected pairs", accepted, rejected)
	if accepted < minAccepted || rejected < minRejected {
		t.Errorf("%d accepted and %d rejected pairs: the table no longer covers both", accepted, rejected)
	}
}

const writeOrderPrelude = `struct S {
    s: []int
    n: int
}

struct X {
    s: mut []int
    n: int
}

struct P {
    a: int
    b: int
}

struct Q {
    p: P
    k: int
    xs: [2]int
}

struct L {
    n: int
    owned: List[int]
}

struct Held {
    v: int
    l: L
}

enum E {
    Two(a: int, b: int)
    None
}

error Bad(a: int, b: int)

L.Close(self): int {
    return self.n
}

L.Items(&self): &int {
    return &self.n
}

MakeS(s: []int): S from s {
    return S(s: s, n: 9)
}

MakeX(s: mut []int): X from s {
    return X(s: s, n: 9)
}

Two(a: int, b: int): int {
    return a + b
}

Take(v: int, l: L): int {
    return v + l.Close()
}

TwoP(p: P, n: int): int {
    return p.a + n
}

Three(a: int, b: int, c: &int): int {
    return a + b + *c
}

TakeThree(l: L, v: int, c: &int): int {
    return l.Close() + v + *c
}

struct Trio {
    v: int
    w: int
    r: &int
}

struct Moved {
    l: X
    r: &int
    v: int
}

struct MutK {
    r: ?mut int
    k: int
}

struct RefK {
    r: &int
    k: int
}

struct RefX {
    r: &X
    k: int
}

struct Cnt {
    v: int
}

Cnt.Add(mut self, b: int): int {
    self.v += b
    return self.v
}

Cnt.Sum(&self, b: int): int {
    return self.v + b
}

struct Deep {
    r: ?mut int
    c: Cnt
    k: int
}

struct First {
    a: mut int
    b: int
}

struct Second {
    b: int
    a: mut int
}

struct Seen {
    a: &int
    b: int
}

struct Owner {
    a: mut int
    b: X
}

struct Kept {
    l: X
    n: int
    k: int
}

struct Tail {
    a: mut []int
    b: int
}

Set(a: mut int, b: int) {
    *a = b
}

SetFrom(a: mut int, b: X) {
    *a = b.n
}

struct Back {
    v: int
    n: int
    l: X
}

Give(l: X, c: &int, v: int): int {
    return l.n + *c + v
}

X.Give(self, c: &int, v: int): int {
    return self.n + *c + v
}

UseInt(x: int) {
    Assert(x > -9)
}

Fail(a: int, b: int): Bad!int {
    fail Bad(a: a, b: b)
}

`

// TestWriteLoadMatchesLocal is TestOperandLoadMatchesLocal for the forms with
// no borrow of their own: what follows the read is a write of the target, a
// plain read or a move.
func TestWriteLoadMatchesLocal(t *testing.T) {
	t.Parallel()
	reads := []struct{ setup, read string }{
		{"h := &n", "*h"},
		{"h := mut n", "*h"},
		{"h := a[..]", "h[1]"},
		{"h := a[..]", "h.Len()"},
		{"h := mut a[..]", "h[i]"},
		{"h := mut a[1]", "*h"},
		{"h := &a", "h[i]"},
		{"h := MakeS(a[..])", "h.n"},
		{"h := MakeS(a[..])", "h.s[i]"},
		{"h := MakeX(mut a[..])", "h.n"},
		{"h := MakeX(mut a[..])", "h.s[1]"},
		{"w := MakeX(mut a[..])\n    h := &w", "h.n"},
		{"h := (s: a[..], k: 3)", "h.k"},
		{"h := [a[..], c[..]]", "h[1][i]"},
		{"h := &q", "h.p.b"},
		{"h := &q", "h.xs[i]"},
		{"h := &q", "h.xs.Len()"},
		{"h := mut q", "h.p.a"},
		{"h := mut q.p", "h.b"},
		{"h := mut l", "h.n"},
		{"h := &l", "h.n"},
		{"h := l.Items()", "*h"},
		{"h := mut *pm", "h.a"},
		{"h := &*pm", "h.b"},
		{"h := &xs[1]", "*h"},
		{"h := mut xs[1]", "*h"},
		{"h := mut m[..]", "h[1]"},
		{"h := m[..]", "h[1]"},
		{"r := mut n\n    h := &*r", "*h"},
		{"r := mut a[..]\n    h := r[..]", "h[1]"},
		{"r := MakeX(mut a[..])\n    h := r.s[..]", "h[i]"},
		{"h := &c", "a[1]"},
		{"h := &c", "n"},
		{"h := &c", "q.p.a"},
	}
	// @ is the tested read. A form with a second text needs its earlier
	// operands in locals too.
	var forms [][2]string
	one := func(fs ...string) {
		for _, f := range fs {
			forms = append(forms, [2]string{f, "e := @\n    " + strings.ReplaceAll(f, "@", "e")})
		}
	}
	for _, p := range []string{"n", "a[0]", "a[i]", "q.p.a", "q.xs[i]", "m[i]", "pm.a", "xs[i]"} {
		one(p+" = @", p+" = @ + 1", p+" += @")
	}
	for _, p := range []string{"n", "a[0]", "q.k"} {
		one(p+" = 1 + @", p+" = -@", p+" = @ * 2 - 1", p+" -= @ + 1", p+" *= @", p+" <<= @",
			p+" = int(@)", p+" = Two(@, 1)", p+" = if @ > 1 { @ } else { 0 }",
			p+" = @ + "+p, p+" = Two(@, "+p+")")
		forms = append(forms, [2]string{p + " = " + p + " + @", "k := " + p + "\n    e := @\n    " + p + " = k + e"})
	}
	one("a = [@, 1]", "a = [@, n]", "a = [@; 2]", "q.p = P(a: @, b: 1)", "q.p = P(a: @, b: q.k)", "t = (u: @, v: n)", "o = some(@)", "z = E.Two(a: @, b: n)",
		"x := @ + n\n    UseInt(x)", "x := @ + a[0]\n    UseInt(x)", "x := @ + q.k\n    UseInt(x)", "x := @ + pm.b\n    UseInt(x)",
		"x := @ + m[0]\n    UseInt(x)", "x := @ + l.n\n    UseInt(x)", "x := @ + xs[i]\n    UseInt(x)", "x := @ + a.Len()\n    UseInt(x)",
		"x := @ + *pn\n    UseInt(x)", "x := @ == n\n    Assert(x || !x)", "if @ < a[1] {\n        UseInt(1)\n    }",
		"x := [@, n, a[1]]\n    UseInt(x[0])", "x := (u: @, v: a[i])\n    UseInt(x.u)",
		"x := P(a: @, b: n)\n    UseInt(x.a)", "x := P(b: @, a: n)\n    UseInt(x.a)", "q.p = P(b: @, a: n)", "x := P(a: @, b: q.k)\n    UseInt(x.a)", "x := E.Two(a: @, b: a[1])\n    _ = x",
		"UseInt(Two(@, n))", "UseInt(Two(@, a[i]))", "UseInt(Two(@, q.xs[0]))", "UseInt(Two(@, l.n))", "UseInt(Two(@, 2))",
		"x := Fail(@, n) else { 0 }\n    UseInt(x)", "x := c[@..n]\n    UseInt(x.Len())", "x := c[@..][0]\n    UseInt(x)",
		"x := mut c[@..a[0]]\n    x[0] = 1", "for x in @..n {\n        UseInt(x)\n    }", "for x in @..a[1] {\n        UseInt(x)\n    }",
		"x := ar.Fmt(\"{x} {y}\", (x: @, y: n)) else { \"\" }\n    UseInt(x.Len())", "x := ar.Fmt(\"{x} {y}\", (x: @, y: a[1])) else { \"\" }\n    UseInt(x.Len())",
		"UseInt(Take(@, l2))", "x := Held(v: @, l: l2)\n    UseInt(x.v + x.l.n)", "x := (v: @, l: l2)\n    UseInt(x.v)\n    UseInt(x.l.n)")
	forms = append(forms,
		[2]string{"UseInt(Two(n, @))", "k := n\n    e := @\n    UseInt(Two(k, e))"},
		[2]string{"UseInt(a[0] + @)", "k := a[0]\n    e := @\n    UseInt(k + e)"},
		[2]string{"UseInt(Three(n, @, &c[0]))", "k := n\n    e := @\n    UseInt(Three(k, e, &c[0]))"},
		[2]string{"UseInt(Three(a[1], @, &c[0]))", "k := a[1]\n    e := @\n    UseInt(Three(k, e, &c[0]))"},
		[2]string{"x := Trio(r: &c[0], v: n, w: @)\n    UseInt(x.v + *x.r)", "k := n\n    e := @\n    x := Trio(r: &c[0], v: k, w: e)\n    UseInt(x.v + *x.r)"},
		[2]string{"q.p = P(a: n, b: @)", "k := n\n    e := @\n    q.p = P(a: k, b: e)"},
		[2]string{"q.p = P(b: n, a: @)", "k := n\n    e := @\n    q.p = P(b: k, a: e)"},
		[2]string{"x := P(b: n, a: @)\n    UseInt(x.a)", "k := n\n    e := @\n    x := P(b: k, a: e)\n    UseInt(x.a)"},
		[2]string{"x := E.Two(b: n, a: @)\n    _ = x", "k := n\n    e := @\n    x := E.Two(b: k, a: e)\n    _ = x"},
		[2]string{"a = [n, @]", "k := n\n    e := @\n    a = [k, e]"},
		[2]string{"x := c[n..@]\n    UseInt(x.Len())", "k := n\n    e := @\n    x := c[k..e]\n    UseInt(x.Len())"},
		[2]string{"UseInt(TakeThree(l2, @, &c[0]))", "k := l2\n    e := @\n    UseInt(TakeThree(k, e, &c[0]))"},
		[2]string{"UseInt(@ + @ + n)", "e := @\n    f := @\n    UseInt(e + f + n)"},
		[2]string{"UseInt(@ + n * @)", "e := @\n    k := n\n    f := @\n    UseInt(e + k * f)"},
		[2]string{"q.p = P(a: @, b: @)", "e := @\n    f := @\n    q.p = P(a: e, b: f)"})

	var pairs []loadPair
	add := func(setup, read string, f [2]string) {
		for _, u := range []string{"", "\n    k9 := &h\n    _ = k9"} {
			pairs = append(pairs, loadPair{setup, strings.ReplaceAll(f[0], "@", read) + u, strings.ReplaceAll(f[1], "@", read) + u})
		}
	}
	for _, r := range reads {
		for _, f := range forms {
			if strings.Contains(f[0], "l2") {
				continue
			}
			add(r.setup, r.read, f)
		}
	}
	// Moves of what a loan covers, and whole values.
	for _, r := range [][2]string{{"h := &l2.n", "*h"}, {"h := &l2", "h.n"}, {"h := mut l2", "h.n"}, {"h := l2.Items()", "*h"}, {"h := (r: &l2, k: 1)", "h.k"}} {
		for _, f := range forms {
			if strings.Contains(f[0], "l2") {
				add(r[0], r[1], f)
			}
		}
	}
	for _, r := range [][2]string{{"h := &q.p", "*h"}, {"h := mut q.p", "*h"}, {"h := &ps[1]", "*h"}, {"h := ps[..]", "h[i]"}, {"h := &q", "h.p"}, {"h := (r: &q.p, k: 1)", "*h.r"}} {
		for _, f := range []string{"q.p = @", "ps[0] = @", "ps[i] = @", "UseInt(TwoP(@, n))", "UseInt(TwoP(@, q.k))", "x := (u: @, v: q.p.a)\n    UseInt(x.v)", "q = Q(p: @, k: 1, xs: q.xs)"} {
			add(r[0], r[1], [2]string{f, "e := @\n    " + strings.ReplaceAll(f, "@", "e")})
		}
	}
	for _, s := range []string{"h := &q.p", "h := mut q.p"} {
		add(s, "h", [2]string{"q.p = P(a: @.b, b: @.a)", "e := @.b\n    f := @.a\n    q.p = P(a: e, b: f)"})
	}
	// The source itself moved by an earlier operand: a use after move (E0401),
	// which reading it early must not hide.
	for _, r := range [][2]string{{"h := MakeX(mut a[..])", "h.n"}, {"h := MakeX(mut a[..])", "h.s[1]"}, {"h := X(s: mut a[..], n: 9)", "h.n"}, {"h := X(s: mut a[..], n: 9)", "h.s[i]"}} {
		for _, f := range [][2]string{
			{"UseInt(Give(h, &c[0], @))", "UseInt(Give(g, &c[0], e))"},
			{"UseInt(Give(h, &a[0], @))", "UseInt(Give(g, &a[0], e))"},
			{"UseInt(h.Give(&c[0], @))", "UseInt(g.Give(&c[0], e))"},
			{"x := Moved(l: h, r: &c[0], v: @)\n    UseInt(x.v + *x.r)", "x := Moved(l: g, r: &c[0], v: e)\n    UseInt(x.v + *x.r)"},
			{"x := Back(l: h, v: @, n: 1)\n    UseInt(x.v)", "x := Back(l: g, v: e, n: 1)\n    UseInt(x.v)"},
			{"x := Back(n: n, l: h, v: @)\n    UseInt(x.v)", "x := Back(n: n, l: g, v: e)\n    UseInt(x.v)"},
			{"x := (l: h, r: &c[0], v: @)\n    UseInt(x.v + *x.r)", "x := (l: g, r: &c[0], v: e)\n    UseInt(x.v + *x.r)"},
			{"x := (l: h, v: @, k: n)\n    UseInt(x.v)", "x := (l: g, v: e, k: n)\n    UseInt(x.v)"},
			{"x := (l: h, v: @, k: a[0])\n    UseInt(x.v)", "x := (l: g, v: e, k: a[0])\n    UseInt(x.v)"},
			{"x := [h, X(s: m, n: @)]\n    UseInt(x[0].n)", "x := [g, X(s: m, n: e)]\n    UseInt(x[0].n)"},
		} {
			direct := strings.ReplaceAll(f[0], "@", r[1])
			pairs = append(pairs, loadPair{r[0], direct, "g := h\n    e := " + r[1] + "\n    " + f[1]})
		}
	}
	// A field written before the whole holder is moved, declared after it.
	for _, r := range [][2]string{{"h := mut a[..]", "h[0]"}, {"h := m", "h[i]"}, {"h := mut a[..]", "h.Len()"},
		{"h := X(s: mut a[..], n: 9)", "h.n"}, {"var h := X(s: mut a[..], n: 9)", "h.s[1]"}, {"h := MakeX(m)", "h.s[i]"}} {
		forms := []string{"x := Tail(b: @, a: h)\n    UseInt(x.b + x.a[0])", "x := (b: @, a: h)\n    UseInt(x.b + x.a[0])", "x := (b: @, k: n, a: h)\n    UseInt(x.b + x.k)"}
		if strings.Contains(r[0], "X(") {
			forms = []string{"x := Kept(k: @, l: h)\n    UseInt(x.k + x.l.n)", "x := Kept(k: @, n: n, l: h)\n    UseInt(x.k + x.l.n + x.n)", "x := (l: @, a: h)\n    UseInt(x.l + x.a.n)"}
		}
		for _, f := range forms {
			f = strings.Replace(f, "Kept(k: @, l", "Kept(k: @, n: 1, l", 1)
			add(r[0], r[1], [2]string{f, "e := @\n    " + strings.ReplaceAll(f, "@", "e")})
		}
	}
	// The owner of a borrowed place holds a loan on another operand. The
	// borrow keeps that loan, so the operand is read before it is formed.
	for _, r := range []struct{ setup, read, borrows string }{
		{"var h := MutK(r: some(mut n), k: 5)", "n", "mut h.k|&h.k"},
		{"var h := MutK(r: some(mut a[0]), k: 5)", "a[i]", "mut h.k|&h.k"},
		{"var h := MutK(r: some(mut q.p.a), k: 5)", "q.p.b", "mut h.k|&h.k"},
		{"var h := RefK(r: &n, k: 5)", "n", "mut h.k|&h.k"},
		{"y := X(s: mut a[..], n: 9)\n    var h := RefX(r: &y, k: 5)", "y", "mut h.k|&h.k"},
		{"y := X(s: mut a[..], n: 9)\n    var h := RefX(r: &y, k: 5)", "y.n", "mut h.k|&h.k"},
	} {
		for _, b := range strings.Split(r.borrows, "|") {
			forms := []string{"x := First(a: ^, b: @)\n    UseInt(*x.a + x.b)", "x := First(b: @, a: ^)\n    UseInt(*x.a + x.b)",
				"x := Second(a: ^, b: @)\n    UseInt(*x.a + x.b)", "x := Second(b: @, a: ^)\n    UseInt(*x.a + x.b)", "Set(^, @)",
				"x := (a: ^, b: @)\n    UseInt(*x.a + x.b)", "x := (b: @, a: ^)\n    UseInt(*x.a + x.b)"}
			switch {
			case r.read == "y":
				forms = []string{"x := Owner(a: ^, b: @)\n    UseInt(*x.a + x.b.n)", "x := Owner(b: @, a: ^)\n    UseInt(*x.a + x.b.n)", "SetFrom(^, @)",
					"x := (a: ^, b: @)\n    UseInt(*x.a + x.b.n)", "x := (b: @, a: ^)\n    UseInt(*x.a + x.b.n)"}
				if b[0] == '&' {
					forms = forms[3:]
				}
			case b[0] == '&':
				forms = []string{"x := Seen(a: ^, b: @)\n    UseInt(*x.a + x.b)", "x := Seen(b: @, a: ^)\n    UseInt(*x.a + x.b)",
					"x := (a: ^, b: @)\n    UseInt(*x.a + x.b)", "UseInt(Three(@, 1, ^))"}
			}
			for _, f := range forms {
				f = strings.ReplaceAll(f, "^", b)
				add(r.setup, r.read, [2]string{f, "e := @\n    " + strings.ReplaceAll(f, "@", "e")})
			}
		}
	}
	for _, f := range []string{"UseInt(h.c.Add(@))", "UseInt(h.c.Sum(@))", "h.k = @", "h.k += @", "h.c = Cnt(v: @)"} {
		add("var h := Deep(r: some(mut n), c: Cnt(v: 2), k: 5)", "n", [2]string{f, "e := @\n    " + strings.ReplaceAll(f, "@", "e")})
	}
	// p op= e reads e before p, also where the target is part of a local that
	// holds loans and e reads through a borrow of that part.
	for _, r := range [][2]string{{"var w := MutK(r: some(mut n), k: 5)\n    h := mut w.k", "w.k"}, {"var w := MutK(r: some(mut n), k: 5)\n    h := &w.k", "w.k"},
		{"var w := MutK(r: some(mut n), k: 5)\n    w2 := mut w\n    h := mut w2.k", "w2.k"}} {
		for _, f := range []string{" += @", " -= @ - 1", " = @ + @", " *= -@"} {
			add(r[0], "*h", [2]string{r[1] + f, "e := @\n    " + r[1] + strings.ReplaceAll(f, "@", "e")})
		}
	}
	// Loans the right side's value keeps: the target of a reborrow, a slice
	// of a slice held behind a reference, and a value that borrows its target.
	for _, r := range [][2]string{{"var w := a[..]\n    h := &w", "w = h[1..]"}, {"var w := a[..]\n    h := &w", "w = *h"}, {"var w := a[..]\n    h := &w", "w = Pick(h)"},
		{"var w := MakeS(a[..])\n    h := &w", "w = MakeS(h.s)"}, {"var w := MakeS(a[..])\n    h := &w", "w = S(s: h.s[1..], n: h.n)"},
		{"var w := MakeS(a[..])\n    h := &w", "w.n = h.s[0]"}, {"var w := MakeS(a[..])\n    h := &w", "w.s = h.s"},
		{"var w := &a[0]\n    h := &w", "w = &**h"}, {"h := a[..]", "a = [h[1], h[0]]"}} {
		l, rhs, _ := strings.Cut(r[1], " = ")
		use := ""
		if l != "a" {
			use = "\n    _ = " + l
		}
		add(r[0], "", [2]string{r[1] + use, "e := " + rhs + "\n    " + l + " = e" + use})
	}
	comparePairs(t, writeOrderPrelude+"Pick(h: &[]int): []int from h {\n    return *h\n}\n\n", `F%d(ar: &Arena, pn: &int, pm: mut P, m: mut []int, xs: mut List[int]) {
    var a := [3, 4]
    var c := [5, 6]
    var n := 1
    var q := Q(p: P(a: 1, b: 2), k: 3, xs: [1, 2])
    var ps := [q.p, q.p]
    var l := L(n: 1, owned: List[int].New(ar))
    var l2 := L(n: 2, owned: List[int].New(ar))
    var t := (u: 1, v: 2)
    var o: ?int = none
    var z := E.None
    var i := 1
    i = 0
    n = 2
    UseInt(a[0] + c[0] + ps[0].a + l.n + l2.n + t.u)
    _ = z
    _ = o
    %s
    _ = &h
    %s
}

`, pairs, 1000, 500)
}
