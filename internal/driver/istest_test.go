// Why: a test that is refused must say what to write instead, and a fix that
// is called proven must leave a program that checks.
//
// What: TestIsRefusals (every refusal of `x is P` and of a name in a test
// that is no part of an if), TestIsAccepted.
//
// How: each line goes into one function; the report's one code, text and
// alternatives are compared, and the proven fix is applied by mk fix, after
// which the file must be clean.

package driver

import (
	"os"
	"path/filepath"
	"strings"
	"testing"

	"mk/internal/diag"
)

const isHead = `error Bad
error Worse

struct Pt {
    x: int
    y: int
}

enum Shape {
    Circle(r: int)
    Empty
}

struct Holder {
    o: ?int
}

const K: int = 4
const O: ?int = some(4)

Get(n: int): Bad|Worse!int {
    if n == 0 { fail Bad }
    return n
}

Pass(b: bool): bool {
    return b
}

Ask(const f: fn(int): bool, n: int): bool {
    return f(n)
}

F(o: ?int, r: &?int, h: &Holder, n: int, m: int, p: Pt, q: ?Pt, s: Shape): bool {
`

func TestIsRefusals(t *testing.T) {
	t.Parallel()
	for _, c := range []struct{ line, code, text, fixed, alt string }{
		{"return o is none", "E0101", "`.IsNone()`", "return o.IsNone()", ""},
		{"return &o is none", "E0101", "`.IsNone()`", "return o.IsNone()", ""},
		{"return r is none", "E0101", "`.IsNone()`", "return r.IsNone()", ""},
		{"return h.o is some(_)", "E0101", "`.IsSome()`", "return h.o.IsSome()", ""},
		{"if o is some(x) { return x > 1 }", "E0101", "`x := o`", "if x := o { return x > 1 }", ""},
		{"if &o is some(x), *x > n { return true }", "E0101", "`x := &o`", "if x := &o, *x > n { return true }", ""},
		{"if r is some(x) { return *x > 1 }", "E0101", "`x := &*r`", "", "if x := &*r { }"},
		{"if q is some(Pt(x: i, y: j)) { return i > j }", "E0101", "the pattern and `:= q`", "if Pt(x: i, y: j) := q { return i > j }", ""},
		{"if q is some(Pt(x: i)) { return i > n }", "E0101", "the pattern and `:= q`", "", "name every field or end with `..`, without parentheses: `if S(a, ..) := q { }`"},
		{"if q is some(Pt(x: i, ..)) { return i > n }", "E0101", "the pattern and `:= q`", "if Pt(x: i, ..) := q { return i > n }", ""},
		{"return Get(n) is ok(_)", "E0101", "whether there was an error", "", "name the value: `Get(n) is ok(0)`"},
		{"if Get(n) is ok(v) { return v > 1 }", "E0101", "whether there was an error", "", "use the value: `v := Get(n) else e { … }`"},
		{"return Get(n) is err(_)", "E0101", "whether there was an error", "", "name the error: `Get(n) is err(Bad)`"},
		{"if Get(n) is err(e) { return e is Bad }", "E0101", "whether there was an error", "", "handle every error: `Get(n) else e { … }`"},
		{"return n is m", "E0306", "always true", "", "`n == m` to compare the two values"},
		{"return n is k", "E0306", "always true", "", "`k := n` to name the value"},
		{"return (n is _)", "E0306", "always true", "", "write `==` to compare two values"},
		{"return p is Pt(x: _, y: _)", "E0306", "always true", "", "a destructuring binding, `p := e`, to name the parts"},
		{"return s is .Circle(r: k)", "E0101", "binds `k` must be the whole condition", "", "leave the names out (`_`) to only test"},
		{"return Pass(s is .Circle(r: k))", "E0101", "binds `k`", "", "leave the names out (`_`) to only test"},
		{"if !(s is .Circle(r: k)) { return false }", "E0101", "binds `k`", "", "leave the names out (`_`) to only test"},
		{"if n > 1 || s is .Circle(r: k) { return false }", "E0101", "binds `k`", "", "leave the names out (`_`) to only test"},
		{"if n > 1 && s is .Circle(r: k) && k > n { return false }", "E0101", "binds `k`", "if n > 1, s is .Circle(r: k), k > n { return false }", ""},
		{"if (n > 1 && s is .Circle(r: k)) { return k > 1 }", "E0101", "binds `k`", "", "leave the parentheses out and write `,` for `&&`"},
		{"for s is .Circle(r: k) { return k > 1 }", "E0101", "binds `k`", "", "test in the body: `for { if s is .Circle(r: k) { … } else { break } }`"},
		{"return Get(n) is Bad", "E0301", "`Bad` is not in", "", "the error of an `E!T` is `err(Bad)`"},
		{"if o is some(Pt(x: i, y: _)) { return i > 1 }", "E0301", "the pattern needs `Pt`", "", ""},
		{"return p is Foo", "E0207", "`Foo` names no const or error in scope", "", "name a const or error in scope, or qualify another module's as `m.Foo`"},
		{"return o is some", "E0101", "`.IsSome()`", "", "o.IsSome()"},
		{"return &o is some", "E0101", "`.IsSome()`", "", "o.IsSome()"},
		{"if (o is some), n > 1 { return true }", "E0101", "`.IsSome()`", "", "o.IsSome()"},
		{"return n is int", "E0101", "`int` is a type", "", "a value, a range or a variant: `3`, `0..9`, `.Red`"},
		{"return q is some(int)", "E0101", "`int` is a type", "", ""},
		{"return n is 1 | char", "E0101", "`char` is a type", "", ""},
		{"return n is Plain", "E0101", "`Plain` is a predeclared name", "", ""},
		{"match o {\n some { return true }\n none { return false }\n }", "E0101", "write `some(_)`", "", ""},
		{"match n {\n int { return true }\n }", "E0101", "`int` is a type", "", ""},
		{"return o is some(_) | none", "E0306", "always true", "", "leave out an alternative, or the test"},
		{"return n is 0.. | ..0", "E0306", "always true", "", ""},
		{"return s is .Circle | .Empty", "E0306", "always true", "", ""},
		{"return p is Pt(x: 0.. | ..0, ..)", "E0306", "always true", "", ""},
		{"return s is .Zork | .Empty", "E0203", "Zork", "", ""},
		{"if K is Shape.Empty { return true }", "E0201", "`K` is not a type parameter", "", "to test the value of `K`, put the test in parentheses: `if (K is …) { }`"},
		{"if a, K is Shape.Empty { return true }", "E0101", "a type test stands alone", "", "to test a constant's value, put the test in parentheses"},
		{"return n is .Circle", "E0301", "the pattern needs an enum", "", ""},
	} {
		t.Run(c.line, func(t *testing.T) {
			t.Parallel()
			p := filepath.Join(t.TempDir(), "a.mk")
			src := isHead + "    " + c.line + "\n    return false\n}\n"
			if strings.HasPrefix(c.line, "return ") {
				src = isHead + "    " + c.line + "\n}\n"
			}
			if err := os.WriteFile(p, []byte(src), 0o644); err != nil {
				t.Fatal(err)
			}
			s, err := NewSession(Config{Root: p, CacheDir: t.TempDir(), LazyStd: true})
			if err != nil {
				t.Fatal(err)
			}
			res := s.Check()
			ds := res.Report.Diags
			if len(ds) != 1 {
				t.Fatalf("want one report:\n%s", res.Report.Text(res.Sources))
			}
			d := ds[0].Diag
			if d.Code.String() != c.code || !strings.Contains(d.Message, c.text) {
				t.Errorf("got %s", res.Report.Text(res.Sources))
			}
			if c.alt != "" && !strings.Contains(res.Report.Text(res.Sources), "try: "+c.alt+"\n") {
				t.Errorf("no alternative %q:\n%s", c.alt, res.Report.Text(res.Sources))
			}
			proven := len(d.Fixes) > 0 && d.Fixes[0].Class == diag.Proven
			if proven != (c.fixed != "") {
				t.Fatalf("a proven fix: %v\n%s", proven, res.Report.Text(res.Sources))
			}
			if !proven {
				return
			}
			fr, err := s.Fix(FixOptions{})
			if err != nil {
				t.Fatal(err)
			}
			after, _ := os.ReadFile(p)
			if fr.Stopped != "clean" || !strings.Contains(string(after), "\n    "+c.fixed+"\n") {
				t.Errorf("stopped %s, file:\n%s", fr.Stopped, after)
			}
		})
	}
}

// TestIsAccepted: tests with something to say, in every place an expression
// may stand.
func TestIsAccepted(t *testing.T) {
	t.Parallel()
	v014Session(t, map[string]string{"main.mk": isHead + `    a := o is some(3) || q is some(Pt(x: 1, y: _))
    b := Pass(s is .Empty) && !(Get(n) is err(Bad)) && Get(m) is ok(0..4)
    for s is .Circle && a { return b }
    if (s is .Circle(r: k)), k > n, x := o, var y := *r {
        y += x
        return y > k
    }
    if &q is some(Pt(x: i, y: _)), *i > 1 { return true }
    f := Ask(fn(z: int): bool { return if s is .Circle(r: k), k > z { true } else { false } }, n)
    c := if p is Pt(x: 0, y), y > 1 { y } else if q is some(Pt(x, y: 0)) { x } else { 0 }
    v := n is 5..
    var w := n is 1 | 5.. // open
    w = m is 9.. | 3
    if O is some(4), (K is 4), n is 2.. { return v }
    if s is .Circle(r: 0 | 1) | .Empty { return w }
    return h.o is some(1..3) || f && c > 0
}

export Main(sys: &System) {
    _ = sys
}
`})
}
