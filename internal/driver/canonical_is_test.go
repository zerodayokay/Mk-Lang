// Why: a match turned into a test must neither move less or more than before
// nor ask what the language refuses.
// What: the shapes one-pattern rewrites, and those it leaves.
// How: mk fix --canonical on one package, the middle forms compared (deadFix).

package driver

import (
	"strings"
	"testing"
)

func TestCanonicalOnePattern(t *testing.T) {
	t.Parallel()
	const decls = `enum Shape {
    Circle(r: int)
    Rect(w: int, h: int)
    Empty
}

struct Key {
    p: mut int
}

enum Own {
    Num(n: int)
    Has(k: Key)
    Nil
}

error Bad(need: int)
error Worse

const Top = 9

Use(n: int) {
    Assert(n < 100)
}

Get(n: int): Bad | Worse!int {
    if n == 0 { fail Worse }
    return n
}
`
	fn := func(name, sig, body string) string {
		return "\n" + name + sig + " {\n" + body + "}\n"
	}
	var src strings.Builder
	src.WriteString(decls)
	cases := []struct{ name, sig, body, want string }{
		{"Bound", "(s: Shape)", "    match s {\n        .Circle(r) {\n            Use(r)\n            Use(1)\n        }\n        _ {}\n    }\n",
			"    if s is .Circle(r) {\n        Use(r)\n        Use(1)\n    }\n"},
		{"Reversed", "(s: &Shape)", "    match s {\n        .Circle | .Empty {}\n        _ {\n            // kept\n            Use(2)\n        }\n    }\n",
			"    if !(s is .Circle | .Empty) {\n        // kept\n        Use(2)\n    }\n"},
		{"Value", "(s: Shape): bool", "    return match s {\n        .Rect(w: 1..4, h: _) { true }\n        _ { false }\n    }\n",
			"    return s is .Rect(w: 1..4, h: _)\n"},
		{"NotValue", "(s: Shape): bool", "    b := match s {\n        .Empty { false }\n        _ { true }\n    }\n    return b\n",
			""},
		{"Sum", "(n: int)", "    match Get(n) {\n        err(Worse) { Use(1) }\n        _ {}\n    }\n",
			"    if Get(n) is err(Worse) { Use(1) }\n"},
		{"Const", "(n: int)", "    match n {\n        Top {\n            Use(1)\n        }\n        _ {}\n    }\n",
			"    if n is Top {\n        Use(1)\n    }\n"},
		{"Below", "(n: int)", "    match n {\n        ..0 {\n            Use(1)\n            Use(2)\n        }\n        _ {}\n    }\n",
			"    if n is ..0 {\n        Use(1)\n        Use(2)\n    }\n"},
		{"Handler", "(s: Shape): int", "    return Get(1) else {\n        match s {\n            .Empty {\n                Use(1)\n                Use(2)\n            }\n            _ {}\n        }\n        7\n    }\n",
			"    return Get(1) else {\n        if s is .Empty {\n            Use(1)\n            Use(2)\n        }\n        7\n    }\n"},
		{"ValueLine", "(s: Shape, on: bool): bool", "    return if on {\n        Use(1)\n        match s {\n            .Empty { true }\n            _ { false }\n        }\n    } else {\n        false\n    }\n", ""}, // the test would go through one more temporary
		{"Both", "(s: Shape)", "    match s {\n        .Empty {\n            Use(1)\n        }\n        _ {\n            Use(2)\n        }\n    }\n", ""},
		{"Guard", "(s: Shape)", "    match s {\n        .Circle(r) if r > 2 {\n            Use(r)\n        }\n        _ {}\n    }\n", ""},
		{"Comment", "(s: Shape)", "    match s {\n        // round\n        .Circle(r) {\n            Use(r)\n        }\n        _ {}\n    }\n", ""},
		{"CommentInEmpty", "(s: Shape)", "    match s {\n        .Circle(r) {\n            Use(r)\n        }\n        _ {\n            // nothing to do\n        }\n    }\n", ""},
		{"Some", "(o: ?int)", "    match o {\n        some(v) {\n            Use(v)\n        }\n        _ {}\n    }\n", ""},
		{"None", "(o: ?int)", "    match o {\n        none {\n            Use(1)\n        }\n        _ {}\n    }\n", ""},
		{"Literal", "(n: int)", "    match n {\n        3 {\n            Use(1)\n        }\n        _ {}\n    }\n", ""},
		{"SumReversed", "(n: int)", "    match Get(n) {\n        err(Worse) {}\n        _ {\n            Use(1)\n        }\n    }\n", ""},
		{"Moved", "(o: Own)", "    match o {\n        .Nil {\n            Use(1)\n        }\n        _ {}\n    }\n", ""},
		{"MovedAndNamed", "(o: Own)", "    match o {\n        .Num(n) {\n            Use(n)\n        }\n        _ {}\n    }\n",
			"    if o is .Num(n) {\n        Use(n)\n    }\n"},
		{"Borrowed", "(o: &Own)", "    match o {\n        .Nil {\n            Use(1)\n        }\n        _ {}\n    }\n",
			"    if o is .Nil {\n        Use(1)\n    }\n"},
		{"Operand", "(s: Shape, on: bool): bool", "    return on == (match s {\n        .Empty { true }\n        _ { false }\n    })\n",
			"    return on == (s is .Empty)\n"},
		{"Long", "(a_shape_with_a_rather_long_name_to_reach_the_end: Shape)", "    match a_shape_with_a_rather_long_name_to_reach_the_end {\n        .Rect(w: 1000000..2000000, h: 1000000..2000000) {\n            Use(1)\n        }\n        _ {}\n    }\n", ""},
	}
	for _, c := range cases {
		src.WriteString(fn(c.name, c.sig, c.body))
	}
	got := deadFix(t, src.String())
	for _, c := range cases {
		want := c.want
		if want == "" {
			want = laidOut(t, "F"+c.sig+" {\n"+c.body+"}\n")
			want = want[strings.Index(want, "{\n")+2 : strings.LastIndex(want, "}")]
		}
		_, after, _ := strings.Cut(got, "\n"+c.name+c.sig+" {\n")
		if !strings.HasPrefix(after, want+"}\n") {
			body, _, _ := strings.Cut(after, "\n}\n")
			t.Errorf("%s: want\n%sgot\n%s", c.name, want, body)
		}
	}
}
