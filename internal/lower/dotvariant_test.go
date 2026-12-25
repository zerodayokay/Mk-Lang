// Why: `.Red` means exactly `Color.Red`, so nothing after check may tell the
// two apart: not the instructions, not the order of reads, not a value.
//
// What: TestDotVariantTwins, the printed MIR of twin programs, and
// TestVariantGiven: dropping every name check says the place already gives
// (what mk fix does) leaves the MIR as it was.
//
// How: one source with every full name in brackets, `<Color>.Red`; the long
// twin drops the brackets, the short one the name.

package lower

import (
	"regexp"
	"slices"
	"strings"
	"testing"

	"mk/internal/ast"
)

const dotTwinSrc = `enum Color {
	Red
	Green
	Blue
}

enum Shape {
	Circle(r: int)
	Rect(w: int, h: int, c: Color)
	Dot
}

enum Tree[T] {
	Leaf(v: T)
	Pair(a: T, b: T)
	None
}

struct Box {
	c: Color
	s: Shape
	n: int
}

struct Two[T] {
	a: T
	b: T
}

linear struct Token {
	id: int
	c: Color
}

Token.Close(self): Color {
	Token(id: _, c) := self
	return c
}

error Bad

type Tint = Color

const K: Color = <Color>.Blue
const Shapes: [2]Shape = [<Shape>.Rect(w: 1, h: 2, c: <Color>.Red), <Shape>.Dot]
const Slice: []Color = [<Color>.Red, <Color>.Blue]

Pick[T: Plain](a: T, b: T): T {
	return b
}

Wrap[T: Plain](t: Tree[T], d: T): T {
	return match t {
		.Leaf(v) { v }
		.Pair(a, b: _) { a }
		.None { d }
	}
}

Three(n: int, c: Color, m: int): int {
	return if c == <Color>.Red { n } else { m }
}

Next(n: mut int): int {
	*n += 1
	return *n
}

Ref(c: &Color): bool {
	return *c == <Color>.Red
}

Set(c: mut Color) {
	*c = <Color>.Green
}

Opt(n: int): ?Color {
	if n > 0 {
		return some(<Color>.Red)
	}
	return none
}

Err(n: int): Bad!Color {
	if n > 0 {
		fail Bad
	}
	return <Color>.Green
}

ErrOpt(n: int): Bad!?Shape {
	if n > 0 {
		fail Bad
	}
	return some(<Shape>.Circle(r: n))
}

Gen[T: Plain](x: T): Tree[T] {
	return <Tree>.Leaf(v: x)
}

Is[T: Plain](x: T): Color {
	if T is Color {
		return if x == <Color>.Red { <Color>.Blue } else { x }
	}
	return <Color>.Green
}

Mode[const M: Color](x: int): int {
	return if M == <Color>.Red { x } else { 0 }
}

Val(const m: Color): int {
	return if <Color>.Blue == m { 1 } else { 2 }
}

Args(xs: []Color, i: int): int {
	var n := i
	a := Three(n, <Color>.Red, Next(mut n))
	b := Three(Next(mut n), <Color>.Green, n)
	c := if xs[0] == <Color>.Blue && <Color>.Red != xs[1] { a } else { b }
	return c + Mode[Color.Red](2) + Val(<Color>.Blue)
}

Stores(p: mut Box, i: int): Color {
	var v: Color = <Color>.Red
	Set(mut v)
	v = <Color>.Blue
	var t: Tint = <Tint>.Red
	t = v
	var arr: [3]Color = [<Color>.Red, <Color>.Green, <Color>.Blue]
	arr[i] = <Color>.Red
	p.c = <Color>.Green
	p.s = <Shape>.Rect(w: i, h: p.n, c: <Color>.Blue)
	(*p).s = <Shape>.Dot
	*p = Box(c: <Color>.Red, s: <Shape>.Circle(r: 2), n: i)
	xs := [v, <Color>.Red, t]
	r: (c: Color, n: int) = (c: <Color>.Red, n: 1)
	rep: [4]Color = [<Color>.Green; 4]
	Assert(Ref(&<Color>.Red))
	Assert(Ref(&(<Color>.Red)))
	return if arr[i] == xs[1] { r.c } else { rep[0] }
}

Generic(c: Color): int {
	a := Pick(c, <Color>.Red)
	b: Two[Color] = Two(a: <Color>.Red, b: <Color>.Blue)
	d := Two(a: c, b: <Color>.Blue)
	e := Wrap(<Tree>.Leaf(v: 3), 4) + Wrap(<Tree>.Pair(a: 3, b: 4), 5)
	f: ?Tree[Color] = some(<Tree>.Pair(a: <Color>.Red, b: a))
	g := Wrap(Gen(b.a), <Color>.Red)
	h: Tree[int] = <Tree>.None
	if x := f {
		Assert(Wrap(x, <Color>.Blue) == <Color>.Red)
	}
	return e + Wrap(h, 1) + Three(1, d.a, 2) + Three(3, g, 4)
}

Values(c: Color, o: ?Color): Color {
	a := if c == <Color>.Red { c } else { <Color>.Blue }
	b := match a {
		.Red { a }
		.Green { <Color>.Green }
		_ { <Color>.Red }
	}
	d := o else { <Color>.Red }
	e := Err(1) else { <Color>.Blue }
	f: Color = if a == b { if d == e { <Color>.Red } else { <Color>.Green } } else { <Color>.Blue }
	g: fn(int): Color = fn(n: int): Color { return if n > 0 { <Color>.Red } else { <Color>.Blue } }
	return Pick(f, if g(1) == <Color>.Red { <Color>.Green } else { <Color>.Blue })
}

struct Cell {
	c: Color
	f: fn(Color): Color
}

Cell.Set(mut self, c: Color) {
	self.c = c
}

error Tinted(c: Color)

var Global: Color = <Color>.Green

Same(c: Color): Color {
	return c
}

Tinter(n: int): Tinted!int {
	if n > 0 {
		fail Tinted(c: <Color>.Red)
	}
	return n
}

Put[T: Plain](xs: mut []T, v: T): Bad!void {
	if xs.Len() == 0 {
		fail Bad
	}
	xs[0] = v
}

Calls(xs: mut []Color, c: Color): Bad!Color {
	var h := Cell(c: <Color>.Red, f: Same)
	defer h.Set(<Color>.Blue)
	h.Set(<Color>.Green)
	try Put(mut *xs, h.f(<Color>.Red))
	try Put(mut *xs, <Color>.Red)
	var os: [2]?Color = [some(<Color>.Red), none]
	os[1] = some(<Color>.Blue)
	Set(mut <Color>.Red)
	e := Tinter(1) else err { Three(1, err.c, 2) }
	w := match c {
		.Red if h.c != <Color>.Green { e }
		_ { 2 }
	}
	return if w == 2 && xs[0] == <Color>.Red { Global } else { <Color>.Blue }
}

Linear(n: int): Color {
	var v: Color = <Color>.Red
	t := Token(id: n, c: <Color>.Red)
	defer Set(mut v)
	for i in 0..3 {
		if i == n {
			return t.Close()
		}
	}
	_ = t.Close()
	return Is(K)
}

H(): int {
	var b := Box(c: K, s: Shapes[0], n: 1)
	var n := Args(Slice, 1)
	n = n * 10 + Three(1, Stores(mut b, 1), 2)
	n = n * 10 + Generic(<Color>.Blue)
	n = n * 10 + Three(1, Values(K, Opt(0)), 2)
	n = n * 10 + Three(1, Linear(2), 2)
	return n
}
`

func dotTwins() (long, short string) {
	long = regexp.MustCompile(`<(\w+)>\.`).ReplaceAllString(dotTwinSrc, "$1.")
	short = regexp.MustCompile(`<\w+>\.`).ReplaceAllString(dotTwinSrc, ".")
	// An implicit generic argument needs a type to come from: the long
	// form's `Is(Color.Red)` has one, `Is(.Red)` has none.
	return long, strings.ReplaceAll(short, "Is(.Red)", "Is(Color.Red)")
}

func TestDotVariantTwins(t *testing.T) {
	t.Parallel()
	long, short := dotTwins()
	sameMIR(t, lowerSrc(t, long), lowerSrc(t, short))
}

func sameMIR(t *testing.T, a, b *lowered) {
	t.Helper()
	if len(a.keys) != len(b.keys) || len(a.keys) < 20 {
		t.Fatalf("units: %v and %v", a.keys, b.keys)
	}
	spans := regexp.MustCompile(`\d+:\d+`)
	for i, k := range a.keys {
		if b.keys[i] != k {
			t.Fatalf("unit %d is %s and %s", i, k, b.keys[i])
		}
		x, y := spans.ReplaceAllString(a.print(k), ""), spans.ReplaceAllString(b.print(k), "")
		if x != y {
			t.Errorf("%s: long\n%s\nshort\n%s", k, x, y)
		}
	}
}

func TestVariantGiven(t *testing.T) {
	t.Parallel()
	long, _ := dotTwins()
	w := newWorld(t, true)
	b := w.add("m", opt{}, long)
	b.wantClean(t)
	cut := map[uint32]uint32{}
	for _, id := range b.m.Units() {
		body := w.c.Check(b.m, id)
		ast.Inspect(body.Node, func(n ast.Node) bool {
			if fe, ok := n.(*ast.FieldExpr); ok && body.VariantGiven(fe.ID()) {
				cut[fe.X.Span().Start] = fe.X.Span().End
			}
			return n != nil
		})
	}
	var at []uint32
	for p := range cut {
		at = append(at, p)
	}
	slices.Sort(at)
	var out strings.Builder
	end := uint32(0)
	for _, p := range at {
		out.WriteString(long[end:p])
		end = cut[p]
	}
	out.WriteString(long[end:])
	short := out.String()
	left := regexp.MustCompile(`\w+\.(Red|Green|Blue|Circle|Rect|Dot|Leaf|Pair|None)\b.*`).FindAllString(short, -1)
	t.Logf("%d names dropped; left:\n%s", len(at), strings.Join(left, "\n"))
	if len(at) < 50 {
		t.Errorf("only %d places are marked", len(at))
	}
	sameMIR(t, lowerSrc(t, long), lowerSrc(t, short))
}
