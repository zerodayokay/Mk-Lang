// Why: `.Red` has to mean `Color.Red` at every place that expects a Color,
// and to say what to write at every place that does not.
//
// What: TestDotVariantPlaces, TestDotVariantErrors, TestDotVariantFix,
// TestDotVariantModules, TestDotVariantReads, TestDotVariantConst,
// TestVariantGivenPlaces and TestDotVariantRequiresSpelling.
//
// How: small bodies through the check harness; TestVariantGivenPlaces reads
// the bit mk fix reads. internal/lower compares the MIR of the two forms.

package check

import (
	"slices"
	"strings"
	"testing"

	"mk/internal/ast"
	"mk/internal/diag"
	"mk/internal/types"
)

const dotDecls = "enum Color {\n\tRed\n\tGreen\n}\n\nenum Shape {\n\tCircle(r: int)\n\tDot\n}\n\nenum Tree[T] {\n\tLeaf(v: T)\n\tNone\n}\n\nenum Light {\n\tGreen\n\tAmber\n}\n\nstruct Two[T] {\n\ta: T\n\tb: T\n}\n\nColor.New(): Color {\n\treturn .Red\n}\n\nTake(c: Color) {\n}\n\nTakeOpt(c: ?Color) {\n}\n\nTakeRef(c: &Color) {\n}\n\nTakeMut(c: mut Color) {\n}\n\nPair[T: Plain](a: T, b: T): T {\n\treturn b\n}\n\nTrees[T: Plain](a: Tree[T], b: T): T {\n\treturn b\n}\n\n" // 49 lines

// dotBody puts the lines of body in `F(c: Color, b: bool)`, whose first body
// line is 51.
func dotBody(body string) string {
	return dotDecls + "F(c: Color, b: bool) {\n\t" + body + "\n}\n"
}

func TestDotVariantPlaces(t *testing.T) {
	t.Parallel()
	var cases []bodyCase
	for _, s := range []string{
		"Take(.Red)",
		"Take((.Red))",
		"TakeRef(&.Red)",
		"TakeMut(mut .Red)",
		"_ = Pair(.Red, c)",
		"_ = Pair(c, .Red)",
		"_ = Pair(if b { .Red } else { .Green }, c)",
		"_ = Trees(.None, 1)",
		"_ = Trees(.Leaf(v: 1), 2)",
		"_ = Trees(.Leaf(v: .Red), c)",
		"x: Color = .Red",
		"x: ?Color = some(.Red)",
		"x: ?Tree[Color] = some(.Leaf(v: .Red))",
		"x: [2]Color = [.Red, .Green]",
		"x: [2]Color = [.Red; 2]",
		"x := [.Red, c, .Green]",
		"x: (c: Color, n: int) = (c: .Red, n: 1)",
		"x := Two(a: .Red, b: c)",
		"x := Two[Color](a: .Red, b: .Green)",
		"x: Two[Color] = Two(a: .Red, b: .Green)",
		"var x := c\n\tx = .Green",
		"var x := [c, c]\n\tx[0] = .Green",
		"x := c == .Red || .Green != c",
		"x := if b { c } else { .Red }",
		"x := if b { .Red } else { c }",
		"x: Color = match c {\n\t\t.Red { .Green }\n\t\t_ { .Red }\n\t}",
		"x: Shape = .Circle(r: 2)",
		"r := 2\n\tx: Shape = .Circle(r)",
		"o: ?Color = none\n\tx := o else { .Red }",
	} {
		cases = append(cases, bodyCase{s, dotBody(s), ""})
	}
	runBodyCases(t, append(cases,
		bodyCase{"return", dotDecls + "F(): Color {\n\treturn .Red\n}\n", ""},
		bodyCase{"return some", dotDecls + "F(): ?Color {\n\treturn some(.Red)\n}\n", ""},
		bodyCase{"return through an error set", dotDecls + "error Bad\n\nF(b: bool): Bad!Color {\n\tif b {\n\t\tfail Bad\n\t}\n\treturn .Red\n}\n", ""},
		bodyCase{"closure result", dotBody("f: fn(int): Color = fn(n: int): Color { return .Red }\n\t_ = f(1)"), ""},
		bodyCase{"alias", dotDecls + "type Tint = Color\n\nF(t: Tint): bool {\n\treturn t == .Red\n}\n", ""},
		bodyCase{"const argument", dotDecls + "G[const M: Color](): int {\n\treturn if M == .Red { 1 } else { 2 }\n}\n\nV(const m: Color): int {\n\treturn 1\n}\n\nF(): int {\n\treturn G[.Red]() + V(.Green)\n}\n", ""},
		bodyCase{"const argument in a signature", dotDecls + "struct Q[const M: Color] {\n\tn: int\n}\n\nF(q: &Q[.Red]): int {\n\treturn q.n\n}\n", "E0705@54:9"},
		bodyCase{"const argument in a signature, in full", dotDecls + "struct Q[const M: Color] {\n\tn: int\n}\n\nF(q: &Q[Color.Red]): int {\n\treturn q.n\n}\n", "E0705@54:9"},
		bodyCase{"fields loop", dotDecls + "F(p: Two[Color]): int {\n\tvar n := 0\n\tfor _, v in fields(&p) {\n\t\tif *v == .Red {\n\t\t\tn += 1\n\t\t}\n\t}\n\treturn n\n}\n", ""},
		bodyCase{"contracts", dotDecls + "F(const m: Color): Color requires m == .Red ensures result != .Red {\n\treturn .Green\n}\n\nG() {\n\t_ = F(.Red)\n}\n", ""},
	))
}

func TestDotVariantErrors(t *testing.T) {
	t.Parallel()
	var cases []bodyCase
	for _, c := range [][2]string{
		// No type to take the enum from: once, even where several wait.
		{"x := .Red", "E0711@51:7"},
		{"_ = .Red", "E0711@51:6"},
		{"x := [.Red, .Green]", "E0711@51:8"},
		{"_ = Pair(.Red, .Red)", "E0711@51:11"},
		{"x := .Red == .Green", "E0711@51:7"},
		{"x := if b { .Red } else { .Green }", "E0711@51:14"},
		{"x := int(.Red)", "E0711@51:11"},
		{"x := .Red.Foo()", "E0711@51:7"},
		{"match .Red {\n\t\t_ { }\n\t}", "E0711@51:8"},
		{"xs := [1, 2]\n\tx := xs[.Red]", "E0711@52:10"},
		{"x := .Circle(r: .Red)", "E0711@51:7"},
		// A type, but no enum.
		{"x: int = .Red", "E0301@51:11"},
		{"x := 1 == .Red", "E0301@51:12"},
		{"_ = Pair(1, .Red)", "E0301@51:14"},
		// As the long form at the same place.
		{"TakeOpt(.Red)", "E0301@51:10"},
		{"TakeOpt(Color.Red)", "E0301@51:10"},
		{"TakeRef(.Red)", "E0301@51:10"},
		{"TakeRef(Color.Red)", "E0301@51:10"},
		{"xs: []Color = [.Red]", "E0301@51:16"},
		{"xs: []Color = [Color.Red]", "E0301@51:16"},
		{"Take(.Rod)", "E0203@51:8"},
		{"Take(Color.Rod)", "E0203@51:13"},
		{"Take(.red)", "E0207@51:8"},
		{"Take(.Amber)", "E0203@51:8"},
		{"x: Shape = .Circle", "E0305@51:13"},
		{"x: Shape = .Dot()", "E0305@51:13"},
		{"x: Shape = .Circle(2)", "E0305@51:13"},
		{"x: Shape = .Circle(q: 2)", "E0305@51:13"},
		{"x := c < .Green", "E0308@51:7"},
		{"var x := c\n\tx += .Red", "E0308@52:2"},
		// The short form names variants only.
		{"Take(.New())", "E0203@51:8"},
		{"Take(.New)", "E0203@51:8"},
	} {
		cases = append(cases, bodyCase{c[0], dotBody(c[0]), c[1]})
	}
	runBodyCases(t, append(cases,
		bodyCase{"a type parameter is no enum", dotDecls + "F[T](x: T): T {\n\treturn .Red\n}\n", "E0301@51:9"},
		bodyCase{"payload enum as const argument", dotDecls + "G[const M: Shape](): int {\n\treturn 1\n}\n\nF(): int {\n\treturn G[.Dot]()\n}\n", "E0705@55:11 E0711@55:9"},
		bodyCase{"wrong const argument", dotDecls + "G[const M: Color](): int {\n\treturn 1\n}\n\nF(): int {\n\treturn G[.Rod]()\n}\n", "E0203@55:12 E0711@55:9"},
	))
}

// TestDotVariantFix: with one enum in scope that has the variant, the
// report fixes itself; with two it lists them.
func TestDotVariantFix(t *testing.T) {
	t.Parallel()
	w := newWorld(t, true)
	b := checkBody(t, w, "E0711@51:7", dotBody("x := .Red"))
	d := b.bodyDiags(t)[0]
	if d.Code != diag.E0711 {
		d = b.bodyDiags(t)[1]
	}
	if len(d.Fixes) != 1 || d.Fixes[0].Class != diag.Compiles || len(d.Fixes[0].Edits) != 1 || d.Fixes[0].Edits[0].Text != "Color" {
		t.Errorf("fixes %+v", d.Fixes)
	}
	if !strings.Contains(d.Message, "write `Color.Red`") {
		t.Errorf("message %q", d.Message)
	}

	w = newWorld(t, true)
	b = checkBody(t, w, "E0711@51:7", dotBody("x := .Green"))
	for _, d := range b.bodyDiags(t) {
		if d.Code == diag.E0711 && (len(d.Fixes) != 0 || strings.Join(d.Alternatives, "; ") != "write `Color.Green`; write `Light.Green`") {
			t.Errorf("two enums: %s", dump(w, []*diag.Diagnostic{d}))
		}
	}
}

// TestDotVariantModules: the enum of another module needs no import, and
// has to be one this module may name.
func TestDotVariantModules(t *testing.T) {
	t.Parallel()
	w := newWorld(t, true)
	w.add("lib", opt{}, "export enum Color {\n\tRed\n\tGreen\n}\n\nexport struct Holder {\n\texport c: Color\n}\n").wantClean(t)
	checkBody(t, w, "", "import lib\n\nF(h: &lib.Holder): bool {\n\treturn h.c == .Red\n}\n")

	// Two modules away: this file could not even write lib.Color.
	w = newWorld(t, true)
	w.add("lib", opt{}, "export enum Color {\n\tRed\n\tGreen\n}\n").wantClean(t)
	w.add("mid", opt{}, "import lib\n\nexport Get(): lib.Color {\n\treturn .Green\n}\n").wantClean(t)
	checkBody(t, w, "", "import mid\n\nF(): bool {\n\treturn mid.Get() == .Red\n}\n")

	w = newWorld(t, true)
	w.add("lib", opt{}, "enum Hidden {\n\tA\n\tB\n}\n\nexport struct Holder {\n\texport h: Hidden\n}\n")
	b := checkBody(t, w, "E0204@4:16", "import lib\n\nF(h: &lib.Holder): bool {\n\treturn h.h == .A\n}\n")
	// Exporting Hidden mends F, so F reads its signature.
	if !slices.ContainsFunc(w.c.Check(b.m, b.item("F")).Reads.Sorted(), func(r types.Read) bool {
		return r.Kind == types.ReadSignature && r.Key.String() == "lib.Hidden"
	}) {
		t.Error("the refused enum's signature is not read")
	}
}

// TestDotVariantReads: nothing in the source names the enum, so the body's
// recorded reads must, or an edit of it leaves a stale result.
func TestDotVariantReads(t *testing.T) {
	t.Parallel()
	w := newWorld(t, true)
	w.add("lib", opt{}, "export enum Color {\n\tRed\n\tGreen\n}\n\nexport Get(): Color {\n\treturn .Green\n}\n").wantClean(t)
	b := checkBody(t, w, "", "import lib\n\nF(): bool {\n\treturn lib.Get() == .Red\n}\n")
	var kinds []types.ReadKind
	for _, r := range w.c.Check(b.m, b.item("F")).Reads.Sorted() {
		if r.Key.String() == "lib.Color" {
			kinds = append(kinds, r.Kind)
		}
	}
	for _, k := range []types.ReadKind{types.ReadSignature, types.ReadShape} {
		if !slices.Contains(kinds, k) {
			t.Errorf("no read of kind %v of lib.Color, only %v", k, kinds)
		}
	}
}

func TestDotVariantConst(t *testing.T) {
	t.Parallel()
	runBodyCases(t, []bodyCase{
		{"typed const", dotDecls + "const K: Color = .Red\nconst L: Shape = .Circle(r: 1)\nconst A: [2]Color = [.Red, .Green]\n\nG[const M: Color](): int {\n\treturn 1\n}\n\nF(): int {\n\treturn G[K]()\n}\n", ""},
		{"untyped const", dotDecls + "const K = .Red\n", "E0711@50:11"},
		{"requires judged", dotDecls + "G[const M: Color](): int requires M == .Red {\n\treturn 1\n}\n\nF(): int {\n\treturn G[.Green]()\n}\n", "E0706@55:9"},
		{"requires met", dotDecls + "G[const M: Color](): int requires .Red == M {\n\treturn 1\n}\n\nF(): int {\n\treturn G[.Red]()\n}\n", ""},
		{"requires restated", dotDecls + "G[const M: Color](): int requires M == .Red {\n\treturn 1\n}\n\nF[const M: Color](): int requires M == .Red {\n\treturn G[M]()\n}\n", ""},
	})
}

// TestVariantGivenPlaces: marked exactly where `.Red` alone means the same.
func TestVariantGivenPlaces(t *testing.T) {
	t.Parallel()
	for _, c := range []struct {
		body string
		want string // the marked names, in order
	}{
		{"Take(Color.Red)", "Red"},
		{"x: ?Color = some(Color.Red)", "Red"},
		{"x: Shape = Shape.Circle(r: 1)", "Circle"},
		{"x := c == Color.Red", "Red"},
		{"x := Color.Red == c", "Red"},
		{"x := Color.Red != Color.Green", "Green"},
		{"x := [Color.Red, Color.Green]", "Green"},
		{"_ = Pair(c, Color.Red)", "Red"},
		{"_ = Pair(Color.Red, c)", ""},
		{"x := Color.Red", ""},
		{"_ = Trees(Tree.Leaf(v: 1), 2)", ""},
		{"_ = Color.New()", ""},
		{"TakeMut(mut Color.Red)", "Red"},
		{"TakeRef(&Color.Red)", "Red"},
		{"x: Color = if b { Color.Red } else { Color.Green }", "Red Green"},
	} {
		w := newWorld(t, true)
		b := checkBody(t, w, "", dotBody(c.body))
		body := w.c.Check(b.m, b.item("F"))
		var got []string
		ast.Inspect(body.Node, func(n ast.Node) bool {
			if fe, ok := n.(*ast.FieldExpr); ok && body.VariantGiven(fe.ID()) {
				got = append(got, w.in.Str(fe.Name.Name))
			}
			return n != nil
		})
		if s := strings.Join(got, " "); s != c.want {
			t.Errorf("%s: marked %q, want %q", c.body, s, c.want)
		}
	}
}

// TestDotVariantRequiresSpelling: a clause is restated as it is spelled, so
// VariantGiven leaves clauses alone.
func TestDotVariantRequiresSpelling(t *testing.T) {
	t.Parallel()
	w := newWorld(t, true)
	b := checkBody(t, w, "", dotDecls+"G[const M: Color](): int requires M == Color.Red {\n\treturn 1\n}\n")
	for _, id := range b.m.Units() {
		body := w.c.Check(b.m, id)
		ast.Inspect(body.Node, func(n ast.Node) bool {
			if fe, ok := n.(*ast.FieldExpr); ok && body.VariantGiven(fe.ID()) {
				t.Errorf("a clause's %s is marked", w.in.Str(fe.Name.Name))
			}
			return n != nil
		})
	}
}
