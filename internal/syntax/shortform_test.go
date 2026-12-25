// Why: the short forms of 0.16 must parse into the trees later passes rely
// on, and everything near them (a broken method chain, a destructure, a type
// test) must keep the reading it had.
//
// What: TestTryBlock, TestDotVariant, TestIsExpr, TestOpenRangeEndsLine,
// TestCondList, TestFormatHoles
// and TestHoleOffsets.
//
// How: small sources judged by their codes and tree fragments; the hole test
// reads each name back from its span.

package syntax

import (
	"strings"
	"testing"

	"mk/internal/ast"
)

func TestTryBlock(t *testing.T) {
	t.Parallel()
	in := func(body string) string { return "F() {\n    try {\n" + body + "    }\n}\n" }
	runCases(t, []pcase{
		{name: "calls", src: in("        G(1)\n        a.H()\n"), tree: []string{"Block try\n", "UnaryExpr try implicit\n"}},
		{name: "assignments", src: in("        x = G()\n        x += G()\n        _ = G()\n        // note\n\n        G()\n"),
			tree: []string{"AssignStmt =\n", "AssignStmt +=\n", "DiscardStmt\n"}},
		{name: "one line", src: "F() {\n    try { G() }\n}\n", tree: []string{"Block try\n"}},
		{name: "empty", src: in(""), codes: "E0101", msg: "does nothing"},
		{name: "new name", src: in("        x := G()\n"), codes: "E0101", msg: "a call that can fail"},
		{name: "destructure", src: in("        (a, b) := G()\n"), codes: "E0101"},
		{name: "own try", src: in("        try G()\n"), codes: "E0101"},
		{name: "own handler", src: in("        G() else { return }\n"), codes: "E0101"},
		{name: "if", src: in("        if c { G() }\n"), codes: "E0101"},
		{name: "for", src: in("        for { G() }\n"), codes: "E0101"},
		{name: "return", src: in("        return G()\n"), codes: "E0101"},
		{name: "defer", src: in("        defer G()\n"), codes: "E0101"},
		{name: "nested", src: in("        try { G() }\n"), codes: "E0101"},
		{name: "no call", src: in("        x = 1\n"), codes: "E0101"},
		// One report per region, as for any syntax error.
		{name: "two bad lines", src: in("        x := G()\n        return\n        G()\n"), codes: "E0101"},
		{name: "scope", src: "F() {\n    try scope s := io.Scope() {\n    }\n}\n", tree: []string{"ScopeStmt try\n"}},
	})
}

func TestDotVariant(t *testing.T) {
	t.Parallel()
	in := func(s string) string { return "F() {\n    " + s + "\n}\n" }
	v := []string{"VariantExpr\n"}
	runCases(t, []pcase{
		{name: "argument", src: in("G(.Red, x: .Blue)"), tree: []string{"Arg\n            VariantExpr\n              Ident Red\n", "Ident Blue\n"}},
		{name: "wrapped argument", src: in("G(\n        .Red,\n        .Blue,\n    )"), tree: v},
		{name: "payload", src: in("x = .Circle(r: 2)"), tree: []string{"CallExpr\n          VariantExpr\n            Ident Circle\n          Arg\n"}},
		{name: "return", src: in("return .Red"), tree: v},
		{name: "compare", src: in("if c == .Red { }"), tree: v},
		{name: "array", src: in("x = [.Red, .Blue]"), tree: v},
		{name: "typed", src: in("x: Color = .Red"), tree: v},
		{name: "one-line arm", src: in("x = match y { A { .Red } _ { .Blue } }"), tree: v, codes: "E0101"},
		{name: "arm value", src: in("x = if c { .Red } else { .Blue }"), tree: v},
		{name: "a destructure in an argument list", src: in("P(a: .Red | .Blue, b: 1..5) := e"), tree: []string{"AltPattern\n"}},
		{name: "chain broken before the dot", src: in("x\n        .G()"), codes: "E0101", msg: "after the dot, not before"},
		{name: "alone on its line", src: in("x = if c {\n        .Red\n    } else { y }"), codes: "E0101", msg: "after the dot, not before"},
		{name: "first in a block", src: "F() {\n    .Red\n}\n", codes: "E0101", msg: "after the dot, not before"},
	})
}

func TestIsExpr(t *testing.T) {
	t.Parallel()
	in := func(s string) string { return "F() {\n    " + s + "\n}\n" }
	is := []string{"IsExpr\n"}
	runCases(t, []pcase{
		{name: "path", src: in("if e is fs.Exists { }"), tree: []string{"IsExpr\n          Ident e\n          PathPattern\n"}},
		{name: "variant", src: in("if c is .Circle(r) { }"), tree: []string{"VariantPattern fields\n"}},
		{name: "alternatives", src: in("x := c is .A | .B && d"), tree: []string{"BinaryExpr &&\n          IsExpr\n", "AltPattern\n"}},
		{name: "not", src: in("if !(e is Bad) { }"), tree: []string{"UnaryExpr !\n          ParenExpr\n            IsExpr\n"}},
		{name: "union", src: in("Assert(Decode(&[0x05]) is err(Short(need: 2)))"), tree: []string{"ErrPattern\n"}},
		{name: "some", src: in("Assert(o is some(1))"), tree: []string{"SomePattern\n"}},
		{name: "range", src: in("if n is 1..5 { }"), tree: []string{"RangePattern\n"}},
		{name: "borrow", src: in("if &s is .Circle(c) { }"), tree: []string{"IsExpr\n          UnaryExpr &\n"}},
		{name: "in brackets", src: in("x := [c is .A, d]"), tree: is},
		{name: "type test", src: in("if T is u8 { }"), tree: []string{"IsCond\n"}},
		{name: "type test of a slice", src: in("if T is []u8 { }"), tree: []string{"IsCond\n"}},
		{name: "a constant subject", src: in("if Max is 3 { }"), tree: is},
		{name: "no chain", src: in("x := a is .A == b"), codes: "E0101", msg: "do not chain"},
	})
}

// TestOpenRangeEndsLine: a test's open range may end its line, and a range
// anywhere else still goes on.
func TestOpenRangeEndsLine(t *testing.T) {
	t.Parallel()
	in := func(s string) string { return "F() {\n    " + s + "\n    G()\n}\n" }
	two := []string{"IsExpr\n", "ExprStmt\n"}
	runCases(t, []pcase{
		{name: "binding", src: in("v := n is 5.."), tree: two},
		{name: "assignment", src: in("v = n is 5.."), tree: two},
		{name: "alternative", src: in("v := n is 1 | 'a' | m.K | 5.. // x"), tree: append(two, "AltPattern\n")},
		{name: "after a payload", src: in("v := n is .A(x: 1, ..) | 5.."), tree: two},
		{name: "negative", src: in("v := n is -5.."), tree: two},
		{name: "wildcard", src: in("v := n is _"), tree: two},
		{name: "in a list", src: "F() {\n    G(\n        n is 5..,\n        n is 5..\n    )\n}\n", tree: two[:1]},
		{name: "one line", src: "F() {\n    if n is 5.. { G() }\n}\n", tree: two},
		{name: "a const's payload", src: in("if O is some(4) { }"), tree: two},
		{name: "a const and more", src: in("if K is Mode.Fast && b { }"), tree: two},
		{name: "a slice goes on", src: in("x := a[1..\n        ]"), tree: []string{"ExprStmt\n"}},
		{name: "a loop goes on", src: in("for i in 0..\n        9 { }"), tree: []string{"ForStmt"}},
	})
}

func TestCondList(t *testing.T) {
	t.Parallel()
	in := func(s string) string { return "F() {\n    " + s + "\n}\n" }
	runCases(t, []pcase{
		{name: "binds", src: in("if a := G(), b := H(a) { }"), tree: []string{"CondList\n          BindCond\n            Ident a\n", "BindCond\n            Ident b\n"}},
		{name: "mixed", src: in("if var a := G(), a is .X(n), n > 3 { } else { }"), tree: []string{"CondList\n          BindCond var\n", "IsExpr\n", "BinaryExpr >\n"}},
		{name: "destructure", src: in("if P(a, ..) := G(), a { }"), tree: []string{"CondList\n          BindCond\n            RecordPat rest\n"}},
		{name: "else if", src: in("if c { } else if a := G(), a { }"), tree: []string{"CondList\n"}},
		{name: "wrapped", src: in("if a := G(),\n        b := H() {\n    }"), tree: []string{"CondList\n"}},
		{name: "a value in an argument list", src: in("K(if a := G(), a { 1 } else { 2 }, 3)"), tree: []string{"CondList\n"}},
		{name: "a trailing comma", src: in("if a := G(), { }"), codes: "E0101"},
		{name: "a type test", src: in("if T is u8, c { }"), codes: "E0101", msg: "stands alone"},
		{name: "a loop", src: in("for a := G(), b := H() { }"), codes: "E0101", msg: "one condition"},
	})
}

// holes parses `F() { stmt }` and gives the text under each hole expression,
// then the literal's HoleWords in brackets, and "open" for HoleOpen.
func holes(t *testing.T, stmt string) []string {
	t.Helper()
	r := parse(t, "F() {\n    "+stmt+"\n}\n", Options{})
	if len(r.diags) > 0 {
		t.Fatalf("unexpected:\n%s", strings.Join(r.codes(), "\n"))
	}
	var out []string
	ast.Inspect(r.file, func(n ast.Node) bool {
		if lit, ok := n.(*ast.BasicLit); ok {
			for _, x := range lit.Holes {
				sp := x.Span()
				out = append(out, r.src.Text[sp.Start:sp.End])
			}
			for _, w := range lit.HoleWords {
				out = append(out, "("+r.in.Str(w)+")")
			}
			if lit.HoleOpen {
				out = append(out, "open")
			}
		}
		return true
	})
	return out
}

func TestFormatHoles(t *testing.T) {
	t.Parallel()
	for _, c := range []struct{ name, src, want string }{
		{"names and paths", `Print(w, "{a}: {r.line:>5} {a}\n")`, "a r.line a"},
		{"with a record", `Print(w, "{a} {n}", (n: xs.Len()))`, "a n"},
		{"doubled braces", `Print(w, "{{x}} {y}")`, "y"},
		{"after escapes", `Print(w, "\t\u{1F600}\"é{y.z}")`, "y.z"},
		{"raw", `Print(w, r"\n{y}")`, "y"},
		{"multi-line", "Print(w, \"\"\"\n        a {x}\n\n          \\t{y.z} \\\"\n        \"\"\")", "x y.z"},
		{"no hole", `Print(w, "a")`, ""},
		{"not a format", `Parse("{\"a\": 1}")`, "(a) (1)"},
		{"a lone brace", `Print(w, "{a} } {b}")`, "a b open"},
		{"a brace being typed", `Print(w, "{a} {b {c}")`, "a open"},
		{"an empty hole", `Print(w, "{a} {}")`, "a open"},
		{"a hole that does not read", `Print(w, "{a} {b * c.d} {e:q} { f }")`, "a (b) (c) (d) (e) (q) (f)"},
		{"spelled with an escape", `Print(w, "{\x61} {b}")`, "b (a)"},
		{"not the format's place", `Print("{a.b:x}", w)`, "(a)"},
		{"a named argument", `Print(f: "{a}")`, "a"},
		{"no call", `x := "{a}"`, ""},
	} {
		t.Run(c.name, func(t *testing.T) {
			if got := strings.Join(holes(t, c.src), " "); got != c.want {
				t.Errorf("holes %q, want %q", got, c.want)
			}
		})
	}
}

// TestHoleOffsets: the offsets agree with StringValue on every byte, so a
// name's span is where the source spells it.
func TestHoleOffsets(t *testing.T) {
	t.Parallel()
	for _, c := range []struct {
		kind ast.TokenKind
		raw  string
	}{
		{ast.TokStr, `"é\x41\u{20AC}{a}\\"`},
		{ast.TokRawStr, `r"\{a}é"`},
		{ast.TokMultiStr, "\"\"\"\n    x{a}\\n\n\n    \t{b}é\n    \"\"\""},
	} {
		val, at := stringOffsets(c.kind, c.raw)
		want, ok := StringValue(c.kind, c.raw)
		if !ok || string(val) != string(want) || len(at) != len(val) {
			t.Fatalf("%q: value %q with %d offsets, want %q", c.raw, val, len(at), want)
		}
		for i, b := range val {
			if b >= 'a' && b <= 'z' || b == '{' || b == '}' {
				if c.raw[at[i]] != b {
					t.Errorf("%q: byte %d is %q, its offset %d holds %q", c.raw, i, b, at[i], c.raw[at[i]])
				}
			}
		}
	}
}
