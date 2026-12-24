// Why: a literal that joins a reference with what it borrows, or an
// assignment that replaces what its value borrows, is rejected for a reason
// the program does not show, so the error has to give the cause and a way
// out that compiles.
// What: TestValueStep (E0502, E0503 and E0504 where the holder is a value the
// statement itself uses) and TestValueStepJSON.
// How: each shape beside the programs its try lines describe, all checked; a
// line that quotes code is also written into the program as quoted.

package driver

import (
	"regexp"
	"slices"
	"strings"
	"testing"

	"mk/internal/diag"
)

const valueDecls = `struct Pair {
    f: mut int
    v: int
}

struct Rev {
    v: int
    f: mut int
}

struct Own {
    f: mut Box[int]
    v: Box[int]
}

struct Only {
    v: Box[int]
}

enum Either {
    Both(f: mut int, v: int)
    Neither
}

struct Node {
    f: ?mut int
    v: int
}

struct Look {
    f: ?&int
    v: int
}

struct Link {
    next: &Link
    n: int
}

Of[T](a: mut T): mut T from a {
    return a
}

`

// valueShape is one rejected function, what its error says, and the same
// function rewritten as each try line describes.
type valueShape struct {
	name, body string
	code       diag.Code
	message    string // the end of the message, from "held by"
	holder     string
	alts       []string
	fixed      []string
}

const (
	otherField = ": another field of the same literal borrows "
	replaces   = ": the value being assigned borrows the place it replaces"
	asWritten  = ", since fields are evaluated as written, or copy "
	ownAndHold = "one literal cannot own `l` and hold a reference into it: keep the reference out of it, and borrow from field `v` once the literal has a name"
)

var ownFixed = []string{"F(b: Box[int]): Box[int] {\n    var l := b\n    var t := Only(v: l)\n    f := Of(mut t.v)\n    _ = f\n    Only(v) := t\n    return v\n}\n"}

var valueShapes = []valueShape{
	{"struct, read", "F() {\n    var n := 1\n    p := Pair(f: Of(mut n), v: n)\n    *p.f = 2\n}\n", diag.E0504,
		"`Of(mut n)`" + otherField + "`n`", "this temporary",
		[]string{"write `v: n` before `f`" + asWritten + "`n` to a local before this statement"},
		[]string{"F() {\n    var n := 1\n    m := n\n    p := Pair(f: Of(mut n), v: m)\n    *p.f = 2\n}\n"}},
	{"struct declared the other way", "F() {\n    var n := 1\n    p := Rev(f: Of(mut n), v: n)\n    *p.f = 2\n}\n", diag.E0504,
		"`Of(mut n)`" + otherField + "`n`", "this temporary",
		[]string{"write `v: n` before `f`" + asWritten + "`n` to a local before this statement"}, nil},
	{"record", "F() {\n    var n := 1\n    p := (f: Of(mut n), v: n)\n    *p.f = 2\n}\n", diag.E0504,
		"`Of(mut n)`" + otherField + "`n`", "this temporary",
		[]string{"write `v: n` before `f`" + asWritten + "`n` to a local before this statement"}, nil},
	{"record with its type written", "F() {\n    var n := 1\n    p: (f: mut int, v: int) = (f: Of(mut n), v: n)\n    *p.f = 2\n}\n", diag.E0504,
		"`Of(mut n)`" + otherField + "`n`", "this temporary",
		[]string{"write `v: n` before `f`" + asWritten + "`n` to a local before this statement"}, nil},
	{"enum", "F() {\n    var n := 1\n    e := Either.Both(f: Of(mut n), v: n)\n    _ = e\n}\n", diag.E0504,
		"`Of(mut n)`" + otherField + "`n`", "this temporary",
		[]string{"write `v: n` before `f`" + asWritten + "`n` to a local before this statement"}, nil},
	{"through a parameter", "F(n: mut int): Pair from n {\n    return Pair(f: Of(n), v: *n)\n}\n", diag.E0504,
		"`Of(n)`" + otherField + "`*n`", "this temporary",
		[]string{"write `v: *n` before `f`" + asWritten + "`*n` to a local before this statement"},
		[]string{"F(n: mut int): Pair from n {\n    m := *n\n    return Pair(f: Of(n), v: m)\n}\n"}},
	{"element", "F(xs: mut []int) {\n    p := Pair(f: Of(mut xs[0]), v: xs[1])\n    *p.f = 2\n}\n", diag.E0504,
		"`Of(mut xs[0])`" + otherField + "`xs[_]`", "this temporary",
		[]string{"write field `v` before `f`" + asWritten + "the value it reads to a local before this statement"},
		[]string{"F(xs: mut []int) {\n    p := Pair(v: xs[1], f: Of(mut xs[0]))\n    *p.f = 2\n}\n",
			"F(xs: mut []int) {\n    m := xs[1]\n    p := Pair(f: Of(mut xs[0]), v: m)\n    *p.f = 2\n}\n"}},
	// The borrow is older than the literal, so reordering would not help.
	{"named reference, read", "F() {\n    var n := 1\n    x := mut n\n    p := Pair(f: x, v: n)\n    *p.f = 2\n}\n", diag.E0504,
		"x" + otherField + "`n`", "x",
		[]string{"copy `n` to a local before the borrow is made, and use the copy here"},
		[]string{"F() {\n    var n := 1\n    m := n\n    x := mut n\n    p := Pair(f: x, v: m)\n    *p.f = 2\n}\n"}},
	{"owner moved in", "F(b: Box[int]): Box[int] {\n    var l := b\n    t := Own(f: Of(mut l), v: l)\n    Own(f, v) := t\n    _ = f\n    return v\n}\n", diag.E0503,
		"`Of(mut l)`" + otherField + "`l`", "this temporary", []string{ownAndHold}, ownFixed},
	{"owner moved in beside a named reference", "F(b: Box[int]): Box[int] {\n    var l := b\n    x := mut l\n    t := Own(f: x, v: l)\n    Own(f, v) := t\n    _ = f\n    return v\n}\n", diag.E0503,
		"x" + otherField + "`l`", "x", []string{ownAndHold}, ownFixed},
	{"moved value over what it borrows", "F() {\n    var p := Node(f: none, v: 1)\n    q := Node(f: some(mut p.v), v: 2)\n    p = q\n}\n", diag.E0502,
		"q" + replaces, "q",
		[]string{"use `q` from here on, and leave `p` as it is", "copy `p.v` to a variable that lives as long as `p`, and borrow the copy"},
		[]string{"F() {\n    var p := Node(f: none, v: 1)\n    q := Node(f: some(mut p.v), v: 2)\n    _ = q\n}\n",
			"F() {\n    var p := Node(f: none, v: 1)\n    var c := p.v\n    q := Node(f: some(mut c), v: 2)\n    p = q\n    _ = p\n}\n"}},
	{"literal over what it borrows", "F() {\n    var p := Node(f: none, v: 1)\n    p = Node(f: some(Of(mut p.v)), v: 2)\n}\n", diag.E0502,
		"`some(Of(mut p.v))`" + replaces, "this temporary",
		[]string{"give the new value a variable of its own, and leave `p` as it is", "copy `p.v` to a variable that lives as long as `p`, and borrow the copy"},
		[]string{"F() {\n    var p := Node(f: none, v: 1)\n    q := Node(f: some(Of(mut p.v)), v: 2)\n    _ = q\n}\n",
			"F() {\n    var p := Node(f: none, v: 1)\n    var c := p.v\n    p = Node(f: some(Of(mut c)), v: 2)\n    _ = p\n}\n"}},
	{"shared value over what it borrows", "F() {\n    var p := Look(f: none, v: 1)\n    q := Look(f: some(&p.v), v: 2)\n    p = q\n}\n", diag.E0502,
		"q" + replaces, "q",
		[]string{"use `q` from here on, and leave `p` as it is", "copy `p.v` to a variable that lives as long as `p`, and borrow the copy"},
		[]string{"F() {\n    var p := Look(f: none, v: 1)\n    q := Look(f: some(&p.v), v: 2)\n    _ = q\n}\n",
			"F() {\n    var p := Look(f: none, v: 1)\n    c := p.v\n    q := Look(f: some(&c), v: 2)\n    p = q\n    _ = p\n}\n"}},
	{"shared literal over what it borrows", "F() {\n    var p := Look(f: none, v: 1)\n    p = Look(f: some(&p.v), v: 2)\n}\n", diag.E0502,
		"`some(&p.v)`" + replaces, "this temporary",
		[]string{"give the new value a variable of its own, and leave `p` as it is", "copy `p.v` to a variable that lives as long as `p`, and borrow the copy"},
		[]string{"F() {\n    var p := Look(f: none, v: 1)\n    q := Look(f: some(&p.v), v: 2)\n    _ = q\n}\n"}},
	// No local lives as long as what r refers to: no copy is suggested.
	{"literal through a parameter", "F(r: mut Node) {\n    *r = Node(f: some(Of(mut r.v)), v: 2)\n}\n", diag.E0502,
		"`Node(f: some(Of(mut r.v)), v: 2)`" + replaces, "this temporary",
		[]string{"give the new value a variable of its own, and leave `*r` as it is"},
		[]string{"F(r: mut Node) {\n    q := Node(f: some(Of(mut r.v)), v: 2)\n    _ = q\n}\n"}},
	{"field that refers to its own struct", "F(a: Link) {\n    var q := a\n    q.next = &q\n}\n", diag.E0502,
		"the value being assigned, which borrows the place it replaces", "the value being assigned",
		[]string{"copy `q` to a variable that lives as long as `q`, and borrow the copy"},
		[]string{"F(a: Link) {\n    var q := a\n    c := q\n    q.next = &c\n    _ = q\n}\n"}},
}

var writeBefore = regexp.MustCompile("^write `(v: [^`]+)` before `f`")

// TestValueStep: the message names the value that holds the loan and why it
// is in the way, each way out it gives compiles, and none is an edit.
func TestValueStep(t *testing.T) {
	t.Parallel()
	for _, c := range valueShapes {
		t.Run(c.name, func(t *testing.T) {
			t.Parallel()
			src := valueDecls + c.body
			d := oneDiag(t, src, c.code)
			if !strings.HasSuffix(d.Message, " held by "+c.message) || factText(d, "holder") != c.holder {
				t.Errorf("message %q, holder %q; want %q and %q", d.Message, factText(d, "holder"), c.message, c.holder)
			}
			if len(d.Fixes) != 0 || !slices.Equal(d.Alternatives, c.alts) {
				t.Errorf("fixes %+v, alternatives %q; want none and %q", d.Fixes, d.Alternatives, c.alts)
			}
			for _, f := range c.fixed {
				mustCheck(t, valueDecls+f)
			}
			if len(d.Alternatives) == 0 {
				return
			}
			if m := writeBefore.FindStringSubmatch(d.Alternatives[0]); m != nil {
				moved := strings.Replace(strings.Replace(src, ", "+m[1]+")", ")", 1), "(f: Of(", "("+m[1]+", f: Of(", 1)
				if moved == src || !strings.Contains(moved, "("+m[1]+", f: ") {
					t.Fatalf("field not moved:\n%s", moved)
				}
				mustCheck(t, moved)
			}
		})
	}
	// Why no reordering is offered for a named reference.
	oneDiag(t, valueDecls+"F() {\n    var n := 1\n    x := mut n\n    p := Pair(v: n, f: x)\n    *p.f = 2\n}\n", diag.E0504)
}

// TestValueStepJSON: message, holder and try lines in the JSON report.
func TestValueStepJSON(t *testing.T) {
	t.Parallel()
	for _, c := range valueShapes {
		r, _ := verifiedCheck(t, valueDecls+c.body)
		out := string(r.Report.WriteJSON(r.Sources))
		for _, w := range []string{" held by " + c.message + `"`, `"holder":"` + c.holder + `"`, `"fixes":[],"alternatives":["` + strings.Join(c.alts, `","`) + `"]`} {
			if !strings.Contains(out, w) {
				t.Errorf("%s: %s\nlacks %s", c.name, out, w)
			}
		}
	}
}
