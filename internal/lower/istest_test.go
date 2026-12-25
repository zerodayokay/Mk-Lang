// Why: `x is P` and the comma are only spellings, so a program written with
// them must be the program written with `match` and nested ifs, down to the
// MIR.
//
// What: TestIsIsMatch (patterns times subjects, as a condition and as a
// value), TestIsReadsInPlace, TestCondSpellings (nested, comma and `&&`),
// TestCondFolded, TestCondSharedElse.
//
// How: both spellings are lowered as F and G of one module and their printed
// bodies compared; spans are not printed.

package lower

import (
	"fmt"
	"strings"
	"testing"
)

const isDecls = `enum Shape {
	Circle(r: int)
	Rect(w: int, h: int)
	Empty
}
struct Pt {
	x: int
	y: int
}
error Bad(need: int)
error Worse
struct Uniq {
	p: mut int
}
enum Own {
	Has(u: Uniq)
	Num(n: int)
	Nil
}
linear struct Lin {
	n: int
}
Lin.Done(self): int {
	Lin(n) := self
	return n
}
enum Held {
	Has(l: Lin)
	Nil
}
struct Box {
	s: Shape
	o: Own
}
struct Pair {
	s: Shape
	t: int
}
const K: int = 7
Use(n: int) {
	_ = n
}
Get(n: int): Bad | Worse!int {
	if n == 0 {
		fail Worse
	}
	return n
}
BoxOf(n: int): Pair {
	return Pair(s: Shape.Circle(r: n), t: n)
}
OwnOf(n: int): Own {
	return Own.Num(n: n)
}
ShapeOf(n: int): Shape {
	return Shape.Circle(r: n)
}
`

// samePair lowers body text f and g as functions of one signature and
// compares them.
func samePair(t *testing.T, sig, f, g string) {
	t.Helper()
	l := lowerSrc(t, isDecls+"F"+sig+" {\n"+f+"\n}\nG"+sig+" {\n"+g+"\n}\n")
	a, b := l.print("F"), strings.Replace(l.print("G"), "body m.G ", "body m.F ", 1)
	if a != b {
		t.Errorf("not one MIR:\n%s\n---- and\n%s\n%s\n----\n%s", f, g, a, b)
	}
}

func TestIsIsMatch(t *testing.T) {
	t.Parallel()
	for _, c := range []struct {
		typ, subj string
		pats      []string // a name bound is `n`, an int
	}{
		{"Shape", "x", []string{".Empty", ".Circle(r: 3)", ".Circle(r: _)", ".Circle(r: n)", ".Rect(w: 1, h: n)", ".Circle(r: n) | .Rect(w: n, h: _)", ".Circle | .Empty", "Shape.Rect(w: 0..4, h: _)"}},
		{"&Shape", "x", []string{".Empty", ".Circle(r: 3)", ".Rect(w: 1..=2, h: _)"}},
		{"int", "x", []string{"3", "-1", "0..9", "5..", "K", "1 | 2 | K", "0..3 | 9"}},
		{"u8", "x", []string{"b'a'", "48..58 | 95"}},
		{"char", "x", []string{"'a'", "'a'..'f'"}},
		{"bool", "x", []string{"true", "false"}},
		{"str", "x", []string{`"a"`, `"a" | "bc"`}},
		{"?int", "x", []string{"some(3)", "some(0..4)", "some(1) | none"}},
		{"?Shape", "x", []string{"some(.Empty)", "some(.Circle(r: n))"}},
		{"Pt", "x", []string{"Pt(x: 0, y: n)", "Pt(x: 0, y: _)", "Pt(x: 0, y: 1) | Pt(x: 1, y: 0)"}},
		{"Bad | Worse", "x", []string{"Worse", "Bad(need: 3)", "Bad(need: n)", "Bad | Worse"}},
		{"Box", "x.s", []string{".Circle(r: n)", ".Empty"}},
		{"int", "ShapeOf(x)", []string{".Circle(r: n)", ".Empty"}},
		{"int", "BoxOf(x).s", []string{".Circle(r: n)", ".Circle(r: 3)", ".Empty"}},
		{"int", "OwnOf(x)", []string{".Num(n: n)"}},
		{"Bad!int", "x", []string{"ok(3)", "ok(0..4)", "err(Bad)", "err(Bad(need: n))"}},
		{"int", "Get(x)", []string{"ok(3)", "err(Worse)", "err(Bad(need: 3))", "err(Bad(need: n))"}},
		{"Own", "x", []string{".Num(n: n)"}},
	} {
		for _, p := range c.pats {
			p = strings.ReplaceAll(p, "..=2", "..3")
			use := "Use(1)"
			if strings.Contains(p, " n)") || strings.HasPrefix(p, "n") {
				use = "Use(n)"
			}
			sig := "(x: " + c.typ + ")"
			// A match on an E!T lowers its `_` arm once for each side; the else
			// of an if is lowered once (TestCondSharedElse), so there the
			// two spellings agree in what they do and not block for block.
			union := strings.Contains(p, "ok(") || strings.Contains(p, "err(")
			if !union {
				samePair(t, sig,
					fmt.Sprintf("\tif %s is %s {\n\t\t%s\n\t} else {\n\t\tUse(2)\n\t}", c.subj, p, use),
					fmt.Sprintf("\tmatch %s {\n\t\t%s {\n\t\t\t%s\n\t\t}\n\t\t_ {\n\t\t\tUse(2)\n\t\t}\n\t}", c.subj, p, use))
			}
			samePair(t, sig,
				fmt.Sprintf("\tif %s is %s {\n\t\t%s\n\t}", c.subj, p, use),
				fmt.Sprintf("\tmatch %s {\n\t\t%s {\n\t\t\t%s\n\t\t}\n\t\t_ { }\n\t}", c.subj, p, use))
			if use != "Use(1)" {
				continue
			}
			if !union {
				samePair(t, sig,
					fmt.Sprintf("\tif !(%s is %s) {\n\t\tUse(2)\n\t}", c.subj, p),
					fmt.Sprintf("\tmatch %s {\n\t\t%s { }\n\t\t_ {\n\t\t\tUse(2)\n\t\t}\n\t}", c.subj, p))
			}
			if strings.HasSuffix(p, "..") {
				continue // a line does not end after `..`
			}
			for _, form := range []string{"\tb := %s\n\t_ = b", "\tvar b := false\n\tb = %s\n\t_ = b", "\tif %s || x_() {\n\t\tUse(3)\n\t}"} {
				form = strings.Replace(form, "x_()", "K == 3", 1)
				samePair(t, sig,
					fmt.Sprintf(form, c.subj+" is "+p),
					fmt.Sprintf(form, "match "+c.subj+" {\n"+p+" { true }\n_ { false }\n}"))
			}
		}
	}
}

// TestIsReadsInPlace: a test that binds nothing reads a value that is not
// plain where it stands, as `match &x` does, and leaves it usable.
func TestIsReadsInPlace(t *testing.T) {
	t.Parallel()
	for _, p := range []string{".Nil", ".Num(n: 3)", ".Has(u: _)", ".Num | .Nil"} {
		samePair(t, "(x: Own)", "\tb := x is "+p+"\n\t_ = b", "\tb := match &x {\n"+p+" { true }\n_ { false }\n}\n\t_ = b")
		samePair(t, "(x: Box)", "\tif x.o is "+p+" {\n\t\tUse(1)\n\t}", "\tmatch &x.o {\n\t\t"+p+" {\n\t\t\tUse(1)\n\t\t}\n\t\t_ { }\n\t}")
	}
	samePair(t, "(var x: Own)", "\tif mut x is .Num(n) {\n\t\t*n = 3\n\t}", "\tmatch mut x {\n\t\t.Num(n) {\n\t\t\t*n = 3\n\t\t}\n\t\t_ { }\n\t}")
}

func TestCondSpellings(t *testing.T) {
	t.Parallel()
	for _, c := range []struct{ name, sig, nested, short string }{
		{"plain", "(a: int, b: int)", "\tif a > 0 {\n\t\tif b > a {\n\t\t\tUse(b)\n\t\t}\n\t}", "\tif a > 0 && b > a {\n\t\tUse(b)\n\t}"},
		{"plain comma", "(a: int, b: int)", "\tif a > 0 {\n\t\tif b > a {\n\t\t\tUse(b)\n\t\t}\n\t}", "\tif a > 0, b > a {\n\t\tUse(b)\n\t}"},
		{"three", "(a: int, b: int)", "\tif a > 0 {\n\t\tif b > a {\n\t\t\tif a != 4 {\n\t\t\t\tUse(b)\n\t\t\t}\n\t\t}\n\t}", "\tif a > 0 && (b > a && a != 4) {\n\t\tUse(b)\n\t}"},
		{"calls", "(a: Shape)", "\tif a is .Circle(r) {\n\t\tif ShapeOf(r) is .Rect(w, h) {\n\t\t\tUse(w + h)\n\t\t}\n\t}", "\tif a is .Circle(r), ShapeOf(r) is .Rect(w, h) {\n\t\tUse(w + h)\n\t}"},
		{"bind", "(a: ?int, b: ?int)", "\tif x := a {\n\t\tif var y := b {\n\t\t\ty += x\n\t\t\tUse(y)\n\t\t}\n\t}", "\tif x := a, var y := b {\n\t\ty += x\n\t\tUse(y)\n\t}"},
		{"linear", "(a: ?Held, n: int)", "\tif h := a {\n\t\tif h is .Has(l) {\n\t\t\tUse(l.Done())\n\t\t}\n\t}", "\tif h := a, h is .Has(l) {\n\t\tUse(l.Done())\n\t}"},
		{"union", "(n: int)", "\tif n > 0 {\n\t\tif Get(n) is err(Bad(need)) {\n\t\t\tUse(need)\n\t\t}\n\t}", "\tif n > 0, Get(n) is err(Bad(need)) {\n\t\tUse(need)\n\t}"},
		{"return", "(a: ?int, b: int): int", "\tif x := a {\n\t\tif x > b {\n\t\t\treturn x\n\t\t}\n\t}\n\treturn 0", "\tif x := a, x > b {\n\t\treturn x\n\t}\n\treturn 0"},
		{"break", "(a: ?int, b: int)", "\tfor {\n\t\tif x := a {\n\t\t\tif x > b {\n\t\t\t\tbreak\n\t\t\t}\n\t\t}\n\t}", "\tfor {\n\t\tif x := a, x > b {\n\t\t\tbreak\n\t\t}\n\t}"},
		{"fail", "(a: ?int, b: int): Worse!void", "\tif x := a {\n\t\tif x > b {\n\t\t\tfail Worse\n\t\t}\n\t}", "\tif x := a, x > b {\n\t\tfail Worse\n\t}"},
		{"folded true", "(b: int)", "\tif K == 7 {\n\t\tif b > 0 {\n\t\t\tUse(b)\n\t\t}\n\t}", "\tif K == 7 && b > 0 {\n\t\tUse(b)\n\t}"},
		{"folded false", "(b: int)", "\tif b > 0 {\n\t\tif K == 8 {\n\t\t\tUse(b)\n\t\t}\n\t}", "\tif b > 0 && K == 8 {\n\t\tUse(b)\n\t}"},
		{"folded first", "(b: int)", "\tif K == 8 {\n\t\tif b > 0 {\n\t\t\tUse(b)\n\t\t}\n\t}", "\tif K == 8, b > 0 {\n\t\tUse(b)\n\t}"},
	} {
		t.Run(c.name, func(t *testing.T) { samePair(t, c.sig, c.nested, c.short) })
	}
}

// TestCondFolded: a part that is false at compile time drops the parts after
// it and the block, and leaves the else.
func TestCondFolded(t *testing.T) {
	t.Parallel()
	for _, cond := range []string{"K == 8 && b > 40", "K == 8, b > 40", "K != 8 && K == 8 && b > 40", "(K == 8) && b > 40"} {
		l := lowerSrc(t, isDecls+"F(b: int): int {\n\tif "+cond+" {\n\t\treturn 50\n\t} else {\n\t\treturn 60\n\t}\n}\n")
		p := l.print("F")
		if strings.Contains(p, "int 40") || strings.Contains(p, "int 50") || !strings.Contains(p, "int 60") {
			t.Errorf("%s: code of a branch that cannot run:\n%s", cond, p)
		}
	}
}

// TestCondSharedElse: the else of several parts is lowered once, and is the
// code nested ifs with one else each run.
func TestCondSharedElse(t *testing.T) {
	t.Parallel()
	for _, cond := range []string{"a > 0 && b > 1 && a > b", "a > 0, b > 1, a > b", "x := Opt(a), x > 3, Get(x) is err(Bad(need: 3))", "Get(a) is err(Bad)", "!(Get(a) is err(Bad))"} {
		src := isDecls + "Opt(n: int): ?int {\n\treturn some(n)\n}\nF(a: int, b: int): int {\n\tx := if " + cond + " { 50 } else { 60 }\n\treturn x\n}\n"
		l := lowerSrc(t, strings.Replace(strings.Replace(src, "\tx := if x", "\ty := if x", 1), "return x\n", "return "+map[bool]string{true: "y", false: "x"}[strings.HasPrefix(cond, "x ")]+"\n", 1))
		p := l.print("F")
		if strings.Count(p, "int 60") != 1 || strings.Count(p, "int 50") != 1 {
			t.Errorf("%s: an arm lowered more than once:\n%s", cond, p)
		}
	}
	samePair(t, "(a: int)", "\tif a > 0 && a > 1 {\n\t\tUse(1)\n\t} else {\n\t\tUse(2)\n\t}", "\tif a > 0, a > 1 {\n\t\tUse(1)\n\t} else {\n\t\tUse(2)\n\t}")
}
