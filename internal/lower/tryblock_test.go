// Why: a try block means its lines, each with its own `try`; the body it
// lowers to must be the one those lines give.
//
// What: TestTryBlockIsItsLines, TestTryBlockRuns.
//
// How: each program is written once with the marks <<< and >>> around lines;
// one copy puts them in a try block, the other puts `try` before each, and
// the two printed bodies are compared.

package lower

import (
	"strings"
	"testing"
)

// tryForms are src with each marked run of lines as a try block, and as
// lines with their own try.
func tryForms(src string) (block, lines string) {
	var b, l strings.Builder
	in := false
	for _, ln := range strings.SplitAfter(src, "\n") {
		text := strings.TrimSpace(ln)
		switch {
		case text == "<<<":
			in = true
			b.WriteString("try {\n")
		case text == ">>>":
			in = false
			b.WriteString("}\n")
		case in && text != "":
			b.WriteString(ln)
			at := strings.LastIndex(text, "= ")
			if at < 0 {
				at = 0
			} else {
				at += 2
			}
			l.WriteString(text[:at] + "try " + text[at:] + "\n")
		default:
			b.WriteString(ln)
			l.WriteString(ln)
		}
	}
	return b.String(), l.String()
}

const tryBlockSrc = `error E
linear struct Res {
	id: int
}
Res.Close(self) {
	Res(id: _) := self
}
struct P {
	x: int
}
Log() {
}
Put(v: int): E!void {
	if v > 2 {
		fail E
	}
}
Get(v: int): E!int {
	if v > 2 {
		fail E
	}
	return v
}
Take(r: Res, ok: bool): E!void {
	if !ok {
		fail E
	}
	r.Close()
}
Assigns(): E!int {
	var x := 0
	var p := P(x: 1)
	var xs: [3]int = [0; 3]
	<<<
	Put(1)
	x = Get(1)
	x += Get(2)
	p.x = Get(0)
	xs[x - 1] = Get(1)
	_ = Get(2)
	>>>
	return x + p.x + xs[2]
}
Cleanups(): E!int {
	defer Log()
	defer Log()
	onerr Log()
	var x := 0
	<<<
	x = Get(1)
	Put(x)
	Put(2)
	x += Get(1)
	>>>
	defer Log()
	return x
}
Last(): E!void {
	onerr Log()
	defer Log()
	defer Log()
	defer Log()
	<<<
	Put(1)
	Put(2)
	>>>
}
Linear(): E!void {
	r := Res(id: 1)
	onerr r.Close()
	<<<
	Put(1)
	Take(r, true)
	>>>
}
Loop(n: int): E!int {
	var t := 0
	for i in 0..n {
		defer Log()
		if i == 2 {
			break
		}
		<<<
		t += Get(i)
		Put(i)
		>>>
	}
	return t
}
Generic[T: Eq](a: T, b: T): E!bool {
	var n := 0
	<<<
	Put(1)
	n = Get(2)
	>>>
	return a.Eq(&b) && n == 2
}
Arm(c: bool): E!int {
	v := if c {
		var n := 0
		<<<
		n = Get(1)
		Put(n)
		>>>
		n
	} else {
		0
	}
	return v
}
Apply(f: fn(int): E!int, v: int): E!int {
	return try f(v)
}
Literal(): E!int {
	return try Apply(fn(v: int): E!int {
		var n := 0
		<<<
		n = Get(v)
		Put(n)
		>>>
		return n
	}, 1)
}
Fails(): E!int {
	<<<
	Put(1)
	Put(Panics())
	Put(2)
	>>>
	return 0
}
Panics(): int {
	return 3
}
H(): int {
	a := Assigns() else { 1000 }
	b := Cleanups() else { 1000 }
	Last() else { return -1 }
	Linear() else { return -2 }
	c := Loop(5) else { 1000 }
	d := Arm(true) else { 1000 }
	e := Literal() else { 1000 }
	g := Fails() else { 7 }
	return a + 10 * b + 100 * c + 1000 * d + 10000 * e + 100000 * g
}
`

// TestTryBlockIsItsLines: the bodies of the two forms print the same, spans
// aside: no scope, no temporary, no cleanup of its own.
func TestTryBlockIsItsLines(t *testing.T) {
	t.Parallel()
	block, lines := tryForms(tryBlockSrc)
	if !strings.Contains(lines, "\nx += try Get(2)\n") || !strings.Contains(block, "try {\n") {
		t.Fatalf("the forms:\n%s\n%s", block, lines)
	}
	lb, ll := lowerSrc(t, block), lowerSrc(t, lines)
	for _, fn := range []string{"Assigns", "Cleanups", "Last", "Linear", "Loop", "Generic", "Arm", "Literal", "Fails"} {
		if b, l := lb.print(fn), ll.print(fn); b != l {
			t.Errorf("%s: a try block:\n%s\nits lines:\n%s", fn, b, l)
		}
	}
}

// TestTryBlockRuns: both forms evaluate to the same value.
func TestTryBlockRuns(t *testing.T) {
	t.Parallel()
	block, lines := tryForms(tryBlockSrc)
	b, err := evalH(t, block)
	if err != nil {
		t.Fatalf("a try block: %+v", err)
	}
	l, err := evalH(t, lines)
	if err != nil {
		t.Fatalf("its lines: %+v", err)
	}
	if b != l || b != 4+10*2+100*1+1000*1+10000*1+100000*7 {
		t.Fatalf("a try block gives %d, its lines %d", b, l)
	}
}
