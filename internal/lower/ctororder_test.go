// Why: a constructor's and a record literal's fields evaluate as a call's
// arguments do (R13): ordinary fields first, left to right, then the &p and
// mut p fields, each with its index expressions, left to right.
// What: TestFieldOrder_Eval, a table of programs run by internal/eval whose
// result records the order of the side effects; TestFieldOrder_MIR, the
// order of the calls and the borrow in the lowered MIR.
// How: Note appends a digit to a log, so the log's digits are the order the
// fields ran in; each case names the order R13 gives.

package lower

import (
	"strings"
	"testing"
)

// fieldOrderPrelude declares the types and Note used by every case.
const fieldOrderPrelude = `struct Box {
	p: mut int
	q: int
}
struct GBox[T] {
	p: mut T
	q: int
}
struct Pair {
	a: Box
	b: int
}
struct Late {
	a: mut int
	b: Box
}
struct Four {
	a: mut int
	b: int
	c: &int
	d: int
}
struct View {
	p: &int
	q: int
}
struct Span {
	s: mut []int
	q: int
}
struct Hold {
	q: int
	p: mut int
}
struct Tail {
	q: int
	s: mut []int
}
error Bad
enum Ref {
	Some(p: mut int, q: int)
	Empty
}
Note(log: mut int, k: int): int {
	*log = *log * 10 + k
	return 0
}
Next(n: mut int): int {
	*n += 1
	return 0
}
Fail(log: mut int, bad: bool): Bad!int {
	*log = *log * 10 + 1
	if bad {
		fail Bad
	}
	return 0
}
`

func TestFieldOrder_Eval(t *testing.T) {
	t.Parallel()
	for _, c := range []struct {
		name, body string
		want       int64
	}{
		// The index of mut xs[..] runs after q's call.
		{"Struct", `H(): int {
	var log := 0
	var xs := [5, 6]
	b := Box(p: mut xs[Note(mut log, 1)], q: Note(mut log, 2))
	*b.p = 9
	return log * 100 + xs[0]
}
`, 2109},
		// Fields written out of declaration order keep their own values.
		{"StructNamedOutOfOrder", `H(): int {
	var log := 0
	var xs := [5, 6]
	b := Box(q: Note(mut log, 2) + 7, p: mut xs[Note(mut log, 1) + 1])
	*b.p = 9
	return log * 1000 + xs[1] * 10 + b.q
}
`, 21097},
		{"Record", `H(): int {
	var log := 0
	var xs := [5, 6]
	b := (p: mut xs[Note(mut log, 1)], q: Note(mut log, 2))
	*b.p = 9
	return log * 100 + xs[0]
}
`, 2109},
		{"RecordShared", `H(): int {
	var log := 0
	xs := [5, 6]
	b := (p: &xs[Note(mut log, 1) + 1], q: Note(mut log, 2))
	return log * 100 + *b.p
}
`, 2106},
		{"Variant", `H(): int {
	var log := 0
	var xs := [5, 6]
	r := Ref.Some(p: mut xs[Note(mut log, 1)], q: Note(mut log, 2))
	match r {
		.Some(p: p, q: _) {
			*p = 9
		}
		.Empty {
		}
	}
	return log * 100 + xs[0]
}
`, 2109},
		{"Generic", `H(): int {
	var log := 0
	var xs := [5, 6]
	b := GBox(p: mut xs[Note(mut log, 1)], q: Note(mut log, 2))
	*b.p = 9
	return log * 100 + xs[0]
}
`, 2109},
		{"GenericExplicit", `H(): int {
	var log := 0
	var xs := [5, 6]
	b := GBox[int](p: mut xs[Note(mut log, 1)], q: Note(mut log, 2))
	*b.p = 9
	return log * 100 + xs[0]
}
`, 2109},
		{"SharedField", `H(): int {
	var log := 0
	xs := [5, 6]
	b := View(p: &xs[Note(mut log, 1) + 1], q: Note(mut log, 2))
	return log * 100 + *b.p
}
`, 2106},
		{"SliceBorrow", `H(): int {
	var log := 0
	var xs := [5, 6, 7]
	b := Span(s: mut xs[Note(mut log, 1) + 1..], q: Note(mut log, 2))
	b.s[0] = 9
	return log * 100 + xs[1]
}
`, 2109},
		// Two borrow forms between two ordinary fields: 2 and 4, then 1 and 3.
		{"Interleaved", `H(): int {
	var log := 0
	var xs := [5, 6]
	ys := [7, 8]
	b := Four(a: mut xs[Note(mut log, 1)], b: Note(mut log, 2), c: &ys[Note(mut log, 3)], d: Note(mut log, 4))
	*b.a = *b.c
	return log * 100 + xs[0]
}
`, 241307},
		// A nested construction is an ordinary field: its own two passes run
		// in the outer one's pass 1.
		{"NestedOrdinary", `H(): int {
	var log := 0
	var xs := [5, 6]
	b := Pair(a: Box(p: mut xs[Note(mut log, 1)], q: Note(mut log, 2)), b: Note(mut log, 3))
	*b.a.p = 9
	return log * 100 + xs[0]
}
`, 21309},
		{"NestedAfterBorrow", `H(): int {
	var log := 0
	var xs := [5, 6]
	var ys := [7, 8]
	b := Late(a: mut ys[Note(mut log, 1)], b: Box(p: mut xs[Note(mut log, 2)], q: Note(mut log, 3)))
	*b.a = 1
	*b.b.p = 2
	return log * 100 + xs[0] * 10 + ys[0]
}
`, 32121},
		// q reads n before the borrow's index writes it.
		{"ReadBeforeBorrowIndex", `H(): int {
	var n := 0
	var xs := [5, 6]
	b := Box(p: mut xs[Next(mut n)], q: n)
	*b.p = 9
	return n * 100 + b.q * 10 + xs[0] - 9
}
`, 100},
		// An ordinary field written after the borrow form still reads first.
		{"ReadBeforeBorrowIndexWrittenFirst", `H(): int {
	var n := 0
	var xs := [5, 6]
	b := Hold(q: n, p: mut xs[Next(mut n)])
	*b.p = 9
	return n * 100 + b.q * 10 + xs[0] - 9
}
`, 100},
		{"RecordReadBeforeBorrowIndex", `H(): int {
	var n := 0
	var xs := [5, 6]
	b := (p: mut xs[Next(mut n)], q: n)
	*b.p = 9
	return n * 100 + b.q * 10 + xs[0] - 9
}
`, 100},
		// A borrow of the array another field's value is read from, in both
		// field orders: the value is the one from before the write.
		{"SameArrayBorrowFirst", `H(): int {
	var xs := [5, 6]
	b := Span(s: mut xs, q: xs[1])
	b.s[1] = 9
	return b.q * 10 + xs[1]
}
`, 69},
		{"SameArrayBorrowLast", `H(): int {
	var xs := [5, 6]
	b := Tail(q: xs[1], s: mut xs)
	b.s[1] = 9
	return b.q * 10 + xs[1]
}
`, 69},
		{"ThroughViewBorrowFirst", `H(): int {
	var xs := [5, 6]
	v := xs[..]
	b := Span(s: mut xs, q: v[1])
	b.s[1] = 9
	return b.q * 10 + xs[1]
}
`, 69},
		{"ThroughViewBorrowLast", `H(): int {
	var xs := [5, 6]
	v := xs[..]
	b := Tail(q: v[1], s: mut xs)
	b.s[1] = 9
	return b.q * 10 + xs[1]
}
`, 69},
		{"RecordThroughView", `H(): int {
	var xs := [5, 6]
	v := xs[..]
	b := (s: mut xs[1], q: v[1])
	*b.s = 9
	return b.q * 10 + xs[1]
}
`, 69},
		{"ValueLocal", `H(): int {
	var xs := [5, 6]
	v := xs[1]
	b := Span(s: mut xs, q: v)
	b.s[1] = 9
	return b.q * 10 + xs[1]
}
`, 69},
		// A field that fails leaves before the borrow field's index runs, and
		// the defer still does.
		{"FailureSkipsBorrowIndex", `Build(log: mut int, bad: bool): Bad!int {
	defer { *log = *log * 10 + 4 }
	var xs := [5, 6]
	b := Box(p: mut xs[Note(log, 2)], q: try Fail(log, bad))
	*b.p = 9
	*log = *log * 10 + 3
	return xs[0]
}
H(): int {
	var log := 0
	_ = Build(mut log, true) else {
		log = log * 10 + 5
		0
	}
	log = log * 10
	v := Build(mut log, false) else {
		return 0
	}
	return log * 10 + v
}
`, 145012349},
		{"RecordFailureSkipsBorrowIndex", `Build(log: mut int): Bad!void {
	var xs := [5, 6]
	b := (p: mut xs[Note(log, 2)], q: try Fail(log, true))
	*b.p = 9
}
H(): int {
	var log := 0
	Build(mut log) else {
		log = log * 10 + 5
	}
	return log
}
`, 15},
		// A failure in a nested construction skips both borrows' indexes.
		{"NestedFailureSkipsBorrowIndexes", `Build(log: mut int): Bad!void {
	defer { *log = *log * 10 + 4 }
	var xs := [5, 6]
	var ys := [7, 8]
	b := Late(a: mut ys[Note(log, 2)], b: Box(p: mut xs[Note(log, 3)], q: try Fail(log, true)))
	*b.a = 1
	*b.b.p = 2
}
H(): int {
	var log := 0
	Build(mut log) else {
		log = log * 10 + 5
	}
	return log
}
`, 145},
		// No borrow form: plain left to right.
		{"NoBorrow", `H(): int {
	var log := 0
	b := (x: Note(mut log, 1), y: Note(mut log, 2), z: Note(mut log, 3))
	return log + b.x + b.y + b.z
}
`, 123},
	} {
		t.Run(c.name, func(t *testing.T) {
			t.Parallel()
			got, err := evalH(t, fieldOrderPrelude+c.body)
			if err != nil {
				t.Fatalf("eval: %v", err)
			}
			if got != c.want {
				t.Fatalf("H() = %d, want %d", got, c.want)
			}
		})
	}
}

// TestFieldOrder_MIR: the borrow's index call runs after the ordinary
// field's call, and the borrow itself after both.
func TestFieldOrder_MIR(t *testing.T) {
	t.Parallel()
	l := lowerSrc(t, fieldOrderPrelude+`I(): int {
	return 0
}
G(): int {
	return 1
}
S() {
	var xs := [1, 2]
	b := Box(p: mut xs[I()], q: G())
	*b.p = 3
}
R() {
	var xs := [1, 2]
	b := (p: mut xs[I()], q: G())
	*b.p = 3
}
V() {
	var xs := [1, 2]
	r := Ref.Some(p: mut xs[I()], q: G())
	_ = r
}
`)
	for _, fn := range []string{"S", "R", "V"} {
		f := l.print(fn)
		g := strings.Index(f, "call m.G()")
		i := strings.Index(f, "call m.I()")
		m := strings.Index(f, "= mut _")
		if g < 0 || i < 0 || m < 0 || !(g < i && i < m) {
			t.Errorf("%s: want G, then I, then the mut borrow:\n%s", fn, f)
		}
	}
}
