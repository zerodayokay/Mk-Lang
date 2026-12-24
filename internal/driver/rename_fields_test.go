// Why: a bare name can stand for a local and for a field at once, as in
// `P(x)`. A rename that moves the field with the local is an error, or picks
// another field without one.
//
// What: TestFixRename_EveryShorthand, TestFixRename_ShorthandRecase,
// TestFixRename_ShorthandFiles and TestFixRename_ShorthandSplice.
//
// How: each row is a use of a second local x, the new declaration of a name
// already in scope, and the value that use must give. Every type also has a
// field x2, the name the rename picks, so a field moved with the local still
// compiles and gives a wrong value. The repaired program is built and run.

package driver

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// shorthandDecls are the types and functions the rows use.
const shorthandDecls = `struct P {
    x: int
    x2: int
}

struct Box[T: Plain] {
    x: T
    x2: T
}

struct In {
    x: P
    x2: int
}

Box[T].New(x: T): Box[T] {
    return Box[T](x: x, x2: x)
}

Box[T].Add(self, x: int): int {
    return x + 1
}

Box[T].Pick[U: Plain](self, x: U): U {
    return x
}

struct Row[T: Plain, const n: int] {
    x: T
    x2: int
}

Row[T, n].New(x: T): Row[T, n] {
    return Row[T, n](x: x, x2: n)
}

enum Tree[T: Plain] {
    Nil
    Leaf(x: T, x2: T)
}

Tree[T].New(x: T): Tree[T] {
    return Tree[T].Leaf(x: x, x2: x)
}

Tree[T].Or(self, x: T): T {
    return match self {
        .Nil { x }
        .Leaf(x: a, ..) { a }
    }
}

Tree[T].Second(self, x: T): T {
    return match self {
        .Nil { x }
        .Leaf(x2: b, ..) { b }
    }
}

type Leafy = Tree[int]

struct Calls {
    f: fn(int): int
    x2: int
}

type Q = P

type Num = int

enum Shape {
    Dot
    Bar(x: int, x2: int)
    Tip(x: int)
}

error Bad(x: int, x2: int)

P.V(self): int {
    return self.x * 10 + self.x2
}

P.New(x: int): P {
    return P(x: x, x2: 0)
}

Shape.New(x: int): Shape {
    return Shape.Bar(x: x, x2: 0)
}

Shape.V(self): int {
    return match self {
        .Dot { 0 }
        .Bar(x, x2) { x * 10 + x2 }
        .Tip(x) { x }
    }
}

Twice(x: int): int {
    return x * 2
}

Same[T: Plain](x: T): T {
    return x
}

Throw(n: int): Bad!int {
    return n
}

Apply(const f: fn(int): int, n: int): int {
    return f(n)
}

`

// shorthandRows use the local x, which is 7 beside an outer x of 3.
var shorthandRows = []struct {
	name, body string
	want       int
}{
	{name: "struct", body: "return P(x, ..zero).V()", want: 70},
	{name: "struct, one field short", body: "p := P(x, x2: 1)\n        return p.V()", want: 71},
	{name: "struct, value", body: "return P(x: x, x2: x).V()", want: 77},
	{name: "struct, expression", body: "return P(x: x + 1, x2: 0).V()", want: 80},
	{name: "generic struct", body: "b := Box(x, x2: 1)\n        return b.x * 10 + b.x2", want: 71},
	{name: "generic struct, argument", body: "b := Box[int](x, x2: 1)\n        return b.x * 10 + b.x2", want: 71},
	{name: "alias of a struct", body: "return Q(x, ..zero).V()", want: 70},
	{name: "alias of a number", body: "return Num(x) + 1", want: 8},
	{name: "nested", body: "i := In(x: P(x, x2: 1), x2: x)\n        return i.x.V() + i.x2", want: 78},
	{name: "variant", body: "return Shape.Bar(x, x2: 1).V()", want: 71},
	{name: "variant, one field", body: "return Shape.Tip(x).V()", want: 7},
	{name: "error value", body: "e := Bad(x, x2: 1)\n        return e.x * 10 + e.x2", want: 71},
	{name: "method of a struct", body: "return P.New(x).V()", want: 70},
	{name: "method of an enum", body: "return Shape.New(x).V()", want: 70},
	{name: "method of a generic struct", body: "b := Box[int].New(x)\n        return b.x * 10 + b.x2", want: 77},
	{name: "method of a const generic", body: "r := Row[int, 1 + 1].New(x)\n        return r.x * 10 + r.x2", want: 72},
	{name: "const generic struct", body: "r := Row[int, 1 + 1](x, x2: 1)\n        return r.x * 10 + r.x2", want: 71},
	{name: "method of a generic enum", body: "return Tree[int].New(x).Or(0)", want: 7},
	{name: "generic variant", body: "t := Tree[int].Leaf(x, x2: 1)\n        return t.Or(0) * 10 + t.Second(0)", want: 71},
	{name: "generic variant, rest zero", body: "t := Tree[int].Leaf(x, ..zero)\n        return t.Or(0) * 10 + t.Second(0)", want: 70},
	{name: "variant through an alias", body: "t := Leafy.Leaf(x, ..zero)\n        return t.Or(0) * 10 + t.Second(0)", want: 70},
	{name: "variant with brackets", body: "return Shape.Bar[int](x, ..zero).V()", want: 70},
	{name: "generic variant with brackets", body: "t := Tree[int].Leaf[int](x, ..zero)\n        return t.Or(0) * 10 + t.Second(0)", want: 70},
	{name: "method of a variant", body: "return Tree[int].Nil.Or(x)", want: 7},
	{name: "method of a call", body: "return Box[int].New(1).Add(x)", want: 8},
	{name: "method of a call's field", body: "return In(x: P(x: 1, x2: 2), x2: 3).x.V() + Box[int].New(1).Add(x)", want: 20},
	{name: "method of an element", body: "bs := [Box[int].New(1)]\n        return bs[0].Add(x)", want: 8},
	{name: "method in parentheses", body: "return (Box[int].New(1)).Add(x)", want: 8},
	{name: "generic method", body: "b := Box[int].New(1)\n        return b.Pick[int](x) + Box[int].New(1).Pick[int](x)", want: 14},
	{name: "function field", body: "c := Calls(f: Twice, x2: 0)\n        return c.f(x) + (c.f)(x)", want: 28},
	{name: "function field of a call", body: "return Calls(f: Twice, x2: 0).f(x)", want: 14},
	{name: "function element of a field", body: "c := (f: [Twice, Twice])\n        g := c.f[1]\n        return g(x) + (c.f[0])(x)", want: 28},
	{name: "function", body: "return Twice(x)", want: 14},
	{name: "generic function", body: "return Same(x) + Same[int](x)", want: 14},
	{name: "conversion", body: "return int(i64(x))", want: 7},
	{name: "function value", body: "f: fn(int): int = Twice\n        return f(x)", want: 14},
	{name: "record", body: "r := (x)\n        return r.x", want: 7},
	{name: "record of two", body: "r := (x, x2: 1)\n        return r.x * 10 + r.x2", want: 71},
	{name: "optional", body: "o: ?int = some(x)\n        return o else { 0 }", want: 7},
	{name: "capture", body: "return Apply(fn(n: int): int { return P(x, x2: n).V() }, 1)", want: 71},
	{name: "array", body: "a := [x, 1]\n        return a[0]", want: 7},
	{name: "index", body: "a := [0, 1, 2, 3, 4, 5, 6, 9]\n        return a[x]", want: 9},
	{name: "match", body: "return match x {\n            7 { x }\n            _ { 0 }\n        }", want: 7},
	{name: "deferred call", body: "defer Assert(x == 7)\n        return x", want: 7},
	{name: "compound assignment", body: "var t := 1\n        t += P(x, ..zero).x\n        return t", want: 8},
}

// shorthandHeads declare the second x in other ways; each is the whole block.
var shorthandHeads = []struct {
	name, body string
	want       int
}{
	{"struct pattern", "if n > 0 {\n        P(x, ..) := P(x: 7, x2: 1)\n        return P(x, x2: 2).V()\n    }", 72},
	{"variant pattern", "return match Shape.Bar(x: 7, x2: 1) {\n        .Bar(x, x2: b) { P(x, x2: b).V() }\n        _ { 0 }\n    }", 71},
	{"two variants of an arm", "return match Shape.Tip(x: 7) {\n        .Bar(x, ..) | .Tip(x) { x }\n        .Dot { 0 }\n    }", 7},
	{"record pattern", "if n > 0 {\n        (x, y) := (x: 7, y: 1)\n        return P(x, x2: y).V()\n    }", 71},
	{"array pattern", "if n > 0 {\n        [x, y] := [7, 1]\n        return P(x, x2: y).V()\n    }", 71},
	{"loop variable", "for x in 7..8 {\n        return P(x, x2: 1).V()\n    }", 71},
	{"optional pattern", "o: ?int = some(7)\n    if x := o {\n        return P(x, x2: 1).V()\n    }", 71},
	{"literal's parameter", "return Apply(fn(x: int): int { return P(x, x2: 1).V() }, 7)", 71},
}

// shorthandRow is one function of the test program.
func shorthandRow(i int, body string, asBlock bool) string {
	if asBlock {
		body = "if n > 0 {\n        x := n + 4\n        " + body + "\n    }"
	}
	return fmt.Sprintf("F%d(n: int): int {\n    x := n\n    Assert(x == 3)\n    %s\n    return 0\n}\n\n", i, body)
}

// TestFixRename_EveryShorthand: after mk fix every use of the renamed local
// still means it, and every field named by a bare name is still that field.
func TestFixRename_EveryShorthand(t *testing.T) {
	t.Parallel()
	var src, main strings.Builder
	src.WriteString(shorthandDecls)
	n := 0
	add := func(body string, want int, asBlock bool) {
		f := shorthandRow(n, body, asBlock)
		if strings.HasPrefix(body, "return") && !asBlock {
			f = strings.Replace(f, "\n    return 0\n}", "\n}", 1)
		}
		src.WriteString(f)
		fmt.Fprintf(&main, "    Assert(F%d(3) == %d)\n", n, want)
		n++
	}
	for _, r := range shorthandRows {
		add(r.body, r.want, true)
	}
	for _, r := range shorthandHeads {
		add(r.body, r.want, false)
	}
	text := src.String() + "export Main(sys: &System) {\n" + main.String() + "}\n"
	dir := t.TempDir()
	path := filepath.Join(dir, "main.mk")
	if err := os.WriteFile(path, []byte(text), 0o644); err != nil {
		t.Fatal(err)
	}
	session := func() *Session {
		s, err := NewSession(Config{Root: path, CacheDir: t.TempDir(), LazyStd: true, Tools: needTools(t), Target: HostTarget()})
		if err != nil {
			t.Fatal(err)
		}
		return s
	}
	res, err := session().Fix(FixOptions{})
	if err != nil {
		t.Fatal(err)
	}
	got, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	if res.Stopped != "clean" {
		t.Fatalf("stopped %s:\n%s\n%s", res.Stopped, got, diagLines(res.Final))
	}
	built, paths, err := session().Build(filepath.Join(dir, "app"+exeSuffix(HostTarget())))
	if err != nil || len(built.Report.Diags) > 0 || len(paths) != 1 {
		t.Fatalf("build: %v\n%s", err, diagLines(built))
	}
	if _, errOut, code := runExe(t, HostTarget(), paths[0], ""); code != 0 {
		t.Errorf("exit %d: %s\n%s", code, errOut, got)
	}
}

// TestFixRename_ShorthandRecase: a recased local that a construction also
// reads as a field keeps the field's own spelling.
func TestFixRename_ShorthandRecase(t *testing.T) {
	t.Parallel()
	src := "struct P {\n    size: int\n    max_size: int\n}\n\n" +
		"F(maxSize: int, size: int): P {\n    return P(size, max_size: maxSize)\n}\n\n" +
		"export Main(sys: &System) {\n    p := F(7, 3)\n    Assert(p.size == 3 && p.max_size == 7)\n}\n"
	res, got := fixTree(t, map[string]string{"main.mk": src}, "main.mk")
	if want := strings.ReplaceAll(src, "maxSize", "max_size"); res.Stopped != "clean" || got["main.mk"] != want {
		t.Errorf("stopped %s:\n%s\n%s", res.Stopped, got["main.mk"], diagLines(res.Final))
	}
	// The field is miscased as well: its name is not this fix's to change.
	src = "struct P {\n    maxSize: int\n}\n\nF(maxSize: int): P {\n    return P(maxSize)\n}\n\nexport Main(sys: &System) {\n    _ = F(7)\n}\n"
	_, got = fixTree(t, map[string]string{"main.mk": src}, "main.mk")
	if !strings.Contains(got["main.mk"], "F(max_size: int): P {\n    return P(maxSize: max_size)\n") {
		t.Errorf("the field moved with the parameter:\n%s", got["main.mk"])
	}
}

// TestFixRename_ShorthandFiles: a struct of another module is constructed by
// field as one of this module is. A variant of another module's enum cannot
// be told from a method there, so the rename is withheld whole.
func TestFixRename_ShorthandFiles(t *testing.T) {
	t.Parallel()
	const geo = "export struct P {\n    export x: int\n    export x2: int\n}\n\nexport enum Shape {\n    Bar(x: int, x2: int)\n}\n" +
		"\nexport struct Box[T: Plain] {\n    export x: T\n    export x2: T\n}\n" +
		"\nexport Box[T].New(x: T): Box[T] {\n    return Box[T](x: x, x2: x)\n}\n" +
		"\nexport Box[T].Add(self, x: int): int {\n    return x\n}\n" +
		"\nexport enum Tree[T: Plain] {\n    Nil\n    Leaf(x: T, x2: T)\n}\n" +
		"\nexport Same[T: Plain](x: T): T {\n    return x\n}\n"
	const head = "import src.geo\n\nF(x: int): int {\n    if x > 0 {\n        x := x + 4\n        "
	const tail = "\n    }\n    return x\n}\n\nexport Main(sys: &System) {\n    _ = F(3)\n}\n"
	files := func(use string) map[string]string {
		return map[string]string{"pkg.mk": fixBecomeManifest, "src/geo/geo.mk": geo, "src/main.mk": head + use + tail}
	}
	res, got := fixTree(t, files("p := geo.P(x, x2: 0)\n        return p.x"), "")
	if want := strings.Replace(head, "x := x", "x3 := x", 1) + "p := geo.P(x: x3, x2: 0)\n        return p.x" + tail; res.Stopped != "clean" || got["src/main.mk"] != want {
		t.Errorf("stopped %s:\n%s\n%s", res.Stopped, got["src/main.mk"], diagLines(res.Final))
	}
	for _, c := range []struct{ name, use, want string }{
		{"generic struct", "b := geo.Box[int](x, x2: 0)\n        return b.x", "geo.Box[int](x: x3, x2: 0)"},
		{"method of a generic struct", "return geo.Box[int].New(x).x", "geo.Box[int].New(x2)"},
		{"method of its value", "return geo.Box[int].New(1).Add(x)", "geo.Box[int].New(1).Add(x2)"},
		{"generic function", "return geo.Same[int](x)", "geo.Same[int](x2)"},
	} {
		res, got := fixTree(t, files(c.use), "")
		if res.Stopped != "clean" || !strings.Contains(got["src/main.mk"], c.want) {
			t.Errorf("%s: stopped %s, want %s:\n%s\n%s", c.name, res.Stopped, c.want, got["src/main.mk"], diagLines(res.Final))
		}
	}
	for _, use := range []string{"s := geo.Tree[int].Leaf(x, ..zero)", "s := geo.Tree[int].Leaf[int](x, ..zero)", "s := geo.Shape.Bar[int](x, ..zero)"} {
		in := files(use + "\n        _ = s")
		res, got := fixTree(t, in, "")
		if text := res.Final.Report.Text(res.Final.Sources); got["src/main.mk"] != in["src/main.mk"] || !strings.Contains(text, "may also name a field at 6:") {
			t.Errorf("%s: stopped %s:\n%s\n%s", use, res.Stopped, got["src/main.mk"], text)
		}
	}
	in := files("s := geo.Shape.Bar(x, x2: 0)\n        return match s {\n            .Bar(x: a, ..) { a }\n        }")
	res, got = fixTree(t, in, "")
	text := res.Final.Report.Text(res.Final.Sources)
	if got["src/main.mk"] != in["src/main.mk"] || !strings.Contains(text, "not applied: a bare argument may also name a field at 6:28") {
		t.Errorf("stopped %s:\n%s\n%s", res.Stopped, got["src/main.mk"], text)
	}
}

// TestFixRename_ShorthandSplice: a splice of the renamed local moves with it,
// and the quoted code around it, which names the output's fields, does not.
func TestFixRename_ShorthandSplice(t *testing.T) {
	t.Parallel()
	const gen = "export Getter(g: mut Gen, t: Type, x: int) {\n    if x > 0 {\n        x := x + 4\n        g.Emit(quote {\n" +
		"            export $t.Got(&self): int {\n                x := self.x\n                return $t(x, x2: $x).x2\n            }\n        })\n    }\n}\n"
	files := map[string]string{
		"pkg.mk":             fixBecomeManifest,
		"src/mkgen/mkgen.mk": gen,
		"src/main.mk": "import src.mkgen\n\nstruct P {\n    x: int\n    x2: int\n}\n\ngen mkgen.Getter(P, 3)\n\n" +
			"export Main(sys: &System) {\n    Assert(P(x: 1, x2: 0).Got() == 7)\n}\n",
	}
	res, got := fixTree(t, files, "")
	want := strings.Replace(strings.Replace(gen, "x := x", "x3 := x", 1), "$x)", "$x3)", 1)
	if res.Stopped != "clean" || got["src/mkgen/mkgen.mk"] != want {
		t.Fatalf("stopped %s:\n%s\n%s", res.Stopped, got["src/mkgen/mkgen.mk"], diagLines(res.Final))
	}
	files["src/mkgen/mkgen.mk"] = want
	s, err := NewSession(Config{Root: writeTree(t, files), CacheDir: t.TempDir(), LazyStd: true, Tools: needTools(t), Target: HostTarget()})
	if err != nil {
		t.Fatal(err)
	}
	built, paths, err := s.Build(filepath.Join(t.TempDir(), "app"+exeSuffix(HostTarget())))
	if err != nil || len(built.Report.Diags) > 0 || len(paths) != 1 {
		t.Fatalf("build: %v\n%s", err, diagLines(built))
	}
	if _, errOut, code := runExe(t, HostTarget(), paths[0], ""); code != 0 {
		t.Errorf("exit %d: %s", code, errOut)
	}
}

// fixTree runs mk fix on the files, on root when it is not "", and reads them
// back.
func fixTree(t *testing.T, files map[string]string, root string) (*FixResult, map[string]string) {
	t.Helper()
	dir := writeTree(t, files)
	s, err := NewSession(Config{Root: filepath.Join(dir, root), CacheDir: t.TempDir(), LazyStd: true})
	if err != nil {
		t.Fatal(err)
	}
	res, err := s.Fix(FixOptions{})
	if err != nil {
		t.Fatal(err)
	}
	out := map[string]string{}
	for p := range files {
		b, err := os.ReadFile(filepath.Join(dir, filepath.FromSlash(p)))
		if err != nil {
			t.Fatal(err)
		}
		out[p] = string(b)
	}
	return res, out
}
