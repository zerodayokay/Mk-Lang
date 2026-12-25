// Why: each rewrite of mk fmt has near misses where the same edit would lose
// a comment or change what the file means.
//
// What: goldens per rule (try blocks, conditions, one-line guards, the 0.14
// forms), the widths around MaxLineWidth, and TestLayoutRewritesNothing.
//
// How: a case is the statements of a body; the wrapper formats it, compares,
// and formats the result again. An empty want says the input stays.

package format

import (
	"errors"
	"strings"
	"testing"
)

type upCase struct{ name, in, want string }

// runUp formats each case inside a body at version v and checks the fixed
// point.
func runUp(t *testing.T, v Version, cases []upCase) {
	t.Helper()
	body := func(s string) string {
		var b strings.Builder
		for _, l := range strings.SplitAfter(strings.Trim(s, "\n"), "\n") {
			if strings.TrimSpace(l) != "" {
				b.WriteString("    ")
			}
			b.WriteString(l)
		}
		return "F() {\n" + b.String() + "\n}\n"
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			if c.want == "" {
				c.want = c.in
			}
			in, want := body(c.in), body(c.want)
			var left error
			leftAlone = func(_ string, g group, err error) { left = err }
			defer func() { leftAlone = nil }()
			got, err := SourceAt("a.mk", []byte(in), v)
			if (left != nil) != strings.Contains(c.name, "foreign") {
				t.Errorf("a rewrite was taken back: %v", left)
			}
			if err != nil {
				t.Fatalf("%v\n%s", err, in)
			}
			if string(got) != want {
				t.Fatalf("got:\n%s\nwant:\n%s", got, want)
			}
			if a, ok := expanded(in); !ok {
				t.Error("the input does not parse")
			} else if b, _ := expanded(string(got)); a != b {
				t.Errorf("the meaning changed: %s", firstDiff(a, b))
			}
			again, err := SourceAt("a.mk", got, v)
			if err != nil || string(again) != want {
				t.Errorf("not a fixed point (%v):\n%s", err, again)
			}
			crlf, err := SourceAt("a.mk", []byte(strings.ReplaceAll(in, "\n", "\r\n")), v)
			if err != nil || string(crlf) != want {
				t.Errorf("CRLF input gives another text (%v):\n%s", err, crlf)
			}
		})
	}
}

func TestUpgradeTryBlocks(t *testing.T) {
	runUp(t, V016, []upCase{
		{"three lines", "try A()\ntry B(1)\ntry c.D()", "try {\n    A()\n    B(1)\n    c.D()\n}"},
		{"two lines", "try A()\ntry B()", ""},
		{"assignments", "x = try A()\ny.z += try B()\n_ = try C()", "try {\n    x = A()\n    y.z += B()\n    _ = C()\n}"},
		{"a new name ends the run", "try A()\ntry B()\nx := try C()\ntry D()\ntry E()", ""},
		{"a handler ends the run", "try A()\ntry B()\nC() else return\ntry D()", ""},
		{"no call", "try A()\ntry b\ntry C()", ""},
		{"an operand of more", "try A()\nx = try B() + 1\ntry C()", ""},
		{"a try in an argument", "try A(try X())\ntry B()\ntry C()", "try {\n    A(try X())\n    B()\n    C()\n}"},
		{"a variant's call", "try A()\ntry .B()\ntry C()", ""},
		{"a variant's call assigned", "try A()\nx = try .B()\ntry C()", "try {\n    A()\n    x = .B()\n    C()\n}"},
		{"a match's call", "try A()\ntry match x { _ { y } }()\ntry C()", ""},
		{"a pointer's method", "try (*p).A()\ntry (*p).B()\ntry C()", "try {\n    (*p).A()\n    (*p).B()\n    C()\n}"},
		{"a word foreign at a line's start", "try A()\ntry assert(b)\ntry C()", ""},
		{"comments and blank lines", `
// before
try A() // a
// between

try B()

// second
// third
try C() // c
// after
D()`, `
try {
    // before
    A() // a
    // between

    B()

    // second
    // third
    C() // c
}
// after
D()`},
		{"a wrapped call", "try A(\n    1,\n    2,\n)\ntry B()\ntry C()", "try {\n    A(\n        1,\n        2,\n    )\n    B()\n    C()\n}"},
		{"a comment after try", "try // why\nA()\ntry B()\ntry C()", "try // why\n    A()\ntry B()\ntry C()"},
		{"a block of three", "try {\n    A()\n    // b\n\n    B()\n    C()\n}", ""},
		{"a block of two", "try {\n    A()\n    x = B()\n}\nD()", "try A()\nx = try B()\nD()"},
		{"a block of one", "try { A() }", "try A()"},
		{"a block on two lines", "try { A()\nB()\nC() }", "try {\n    A()\n    B()\n    C()\n}"},
		{"comments of a block taken off", `
try { // open
    // first
    A() // a

    // last
} // close
B()`, `
// open
// first
try A() // a

// last
// close
B()`},
		{"a line joins the block after it", "try A()\ntry { // two\n    B()\n    C()\n}", "try {\n    A()\n    // two\n    B()\n    C()\n}"},
		{"a line joins the block before it", "try { // two\n    B()\n    C()\n} // end\ntry A() // a\nD()", "try { // two\n    B()\n    C() // end\n    A() // a\n}\nD()"},
		{"two blocks", "try {\n    A()\n    B()\n    C()\n}\n\ntry {\n    D()\n    E()\n    G()\n} // end", "try {\n    A()\n    B()\n    C()\n\n    D()\n    E()\n    G()\n} // end"},
		{"in a value arm", "x := match y {\n    A {\n        try B()\n        try C()\n        try D()\n        1\n    }\n    _ { 2 }\n}",
			"x := match y {\n    A {\n        try {\n            B()\n            C()\n            D()\n        }\n        1\n    }\n    _ { 2 }\n}"},
		{"a comment behind the brace", "try {\n    A()\n} // why\nB()", "try A() // why\nB()"},
		{"two comments at the end", "try {\n    A() // a\n} // why\nB()", "try A() // a\n// why\nB()"},
		{"a comment of the block", "// all\ntry A()\ntry B() // b\ntry C()", "// all\ntry {\n    A()\n    B() // b\n    C()\n}"},
		{"a comment per line", "D()\n// one\n// more\ntry A()\n// two\ntry B()\ntry C()", "D()\ntry {\n    // one\n    // more\n    A()\n    // two\n    B()\n    C()\n}"},
		{"a comment of the part", "// part\n\n// one\ntry A()\n// two\ntry B()\ntry C()", "// part\n\ntry {\n    // one\n    A()\n    // two\n    B()\n    C()\n}"},
		{"a comment per line, one in a block", "// one\ntry A()\ntry {\n    B()\n    // two\n    C()\n}", "try {\n    // one\n    A()\n    B()\n    // two\n    C()\n}"},
		{"a comment behind the line before", "D() // d\ntry A()\n// two\ntry B()\ntry C()", "D() // d\ntry {\n    A()\n    // two\n    B()\n    C()\n}"},
		{"try scope", "try A()\ntry scope s := B() {\n    C()\n}\ntry D()\ntry E()", ""},
	})
	runUp(t, V014, []upCase{
		{"0.14 has no block", "try A()\ntry B()\ntry C()", ""},
		{"a short block goes", "try A()\ntry { B() }\ntry C()", "try A()\ntry B()\ntry C()"},
	})
}

// TestUpgradeTryValues: a line that may be the value of its block is taken
// into no try block, and none is taken apart.
func TestUpgradeTryValues(t *testing.T) {
	const lines = "    try A()\n    try B()\n    try C()\n"
	const four = "    try A()\n    try B()\n    try C()\n    try D()\n"
	const fourUp = "    try {\n        A()\n        B()\n        C()\n    }\n    try D()\n"
	const block = "    try {\n        A()\n        B()\n        C()\n    }\n"
	runUp(t, V016, []upCase{
		{"else handler", "x := A() else {\n" + lines + "}", ""},
		{"else handler, four", "x := A() else {\n" + four + "}", "x := A() else {\n" + fourUp + "}"},
		{"a block and the value", "x := A() else {\n" + fourUp + "}", ""},
		{"returned", "return A() else {\n" + lines + "}", ""},
		{"dropped", "_ = A() else {\n" + lines + "}", ""},
		{"in parentheses", "(A() else {\n" + lines + "})", ""},
		{"a statement", "A() else {\n" + lines + "}", "A() else {\n" + block + "}"},
		{"if", "x := if a {\n" + lines + "} else {\n" + lines + "}", ""},
		{"else if", "x := if a {\n    1\n} else if b {\n" + lines + "} else {\n    2\n}", ""},
		{"match", "x = match a {\n    1 {\n        try A()\n        try B()\n        try C()\n    }\n    _ { 2 }\n}", ""},
		{"an if at the end of an arm", "x := if a {\n    if b {\n        try A()\n        try B()\n        try C()\n    } else {\n        2\n    }\n} else {\n    1\n}", ""},
		{"an else at the end of an arm", "x := if a {\n    D() else {\n        try A()\n        try B()\n        try C()\n    }\n} else {\n    1\n}", ""},
		{"an if before the end of an arm", "x := if a {\n    if b {\n        try A()\n        try B()\n        try C()\n    } else {\n        D()\n    }\n    2\n} else {\n    1\n}",
			"x := if a {\n    if b {\n        try {\n            A()\n            B()\n            C()\n        }\n    } else {\n        D()\n    }\n    2\n} else {\n    1\n}"},
		{"statements", "if a {\n" + lines + "} else if b {\n" + lines + "} else {\n" + lines + "}", "if a {\n" + block + "} else if b {\n" + block + "} else {\n" + block + "}"},
		{"an assignment at the end", "x := A() else {\n    try A()\n    try B()\n    x = try C()\n}", "x := A() else {\n    try {\n        A()\n        B()\n        x = C()\n    }\n}"},
		{"a body in a value", "x := if a {\n    F(fn(): E!void {\n        try A()\n        try B()\n        try C()\n    })\n} else {\n    1\n}",
			"x := if a {\n    F(fn(): E!void {\n        try {\n            A()\n            B()\n            C()\n        }\n    })\n} else {\n    1\n}"},
		{"a short block as the value", "x := A() else {\n    try {\n        B()\n    }\n}", ""},
		{"a block as the value", "x := A() else {\n    try B()\n    try C()\n" + block + "}", ""},
	})
}

func TestUpgradeConditions(t *testing.T) {
	runUp(t, V016, []upCase{
		{"two tests", "if a {\n    if b {\n        C()\n    }\n}", "if a && b {\n    C()\n}"},
		{"three deep", "if a {\n    if b {\n        if c {\n            D()\n        }\n    }\n}", "if a && b && c {\n    D()\n}"},
		{"an or on each side", "if a || b {\n    if c || d {\n        E()\n    }\n}", "if (a || b) && (c || d) {\n    E()\n}"},
		{"an or first", "if a || b {\n    if c {\n        E()\n    }\n}", "if (a || b) && c {\n    E()\n}"},
		{"an or in parentheses", "if (a || b) {\n    if c {\n        E()\n    }\n}", "if (a || b) && c {\n    E()\n}"},
		{"a name first", "if x := A() {\n    if x > 1 || b {\n        C()\n    }\n}", "if x := A(), x > 1 || b {\n    C()\n}"},
		{"a name second", "if a {\n    if var x := B() {\n        C()\n    }\n}", "if a, var x := B() {\n    C()\n}"},
		{"lists", "if x := A(), b {\n    if c, y := D() {\n        E()\n    }\n}", "if x := A(), b && c, y := D() {\n    E()\n}"},
		{"is of a case", "if a {\n    if e is fs.Exists | Bad {\n        C()\n    }\n}", "if a && e is fs.Exists | Bad {\n    C()\n}"},
		{"is that binds", "if e is .Circle(r) {\n    if a {\n        C()\n    }\n}", "if e is .Circle(r), a {\n    C()\n}"},
		{"is of a name that may bind", "if a {\n    if e is some(x) {\n        C()\n    }\n}", "if a, e is some(x) {\n    C()\n}"},
		{"a brace in a string", "if a == \"{\" {\n    if b {\n        C()\n    }\n}", "if a == \"{\" && b {\n    C()\n}"},
		{"a guard after the merge", "if a {\n    if b {\n        return x\n    }\n}", "if a && b { return x }"},
		{"an else if", "if a {\n    B()\n} else if c {\n    if d {\n        E()\n    }\n}", "if a {\n    B()\n} else if c && d {\n    E()\n}"},
		{"comments that stay", "// if\nif a {\n    if b { // body\n        // c\n        C()\n        // end\n    }\n} // after", "// if\nif a && b { // body\n    // c\n    C()\n    // end\n} // after"},
		{"comma between tests", "if a, b || c, x := D(), e, g {\n    H()\n}", "if a && (b || c), x := D(), e && g {\n    H()\n}"},
		{"comma with an else", "if a, b {\n    C()\n} else {\n    D()\n}", "if a && b {\n    C()\n} else {\n    D()\n}"},
		{"comma over lines", "if a,\n    b {\n    C()\n}", "if a &&\n    b {\n    C()\n}"},
		// Near misses.
		{"another statement", "if a {\n    if b {\n        C()\n    }\n    D()\n}", ""},
		{"an outer else", "if a {\n    if b {\n        C()\n    }\n} else {\n    D()\n}", ""},
		{"an inner else", "if a {\n    if b {\n        C()\n    } else {\n        D()\n    }\n}", ""},
		{"a type test outside", "if T is u8 {\n    if b {\n        C()\n    }\n}", ""},
		{"a type test inside", "if a {\n    if T is u8 {\n        C()\n    }\n}", ""},
		{"a comment before", "if a {\n    // why\n    if b {\n        C()\n    }\n}", ""},
		{"a comment behind the brace", "if a { // why\n    if b {\n        C()\n    }\n}", ""},
		{"a comment after", "if a {\n    if b {\n        C()\n    }\n    // why\n}", ""},
		{"a comment on the closing brace", "if a {\n    if b {\n        C()\n    } // why\n}", ""},
		{"a condition on lines", "if a &&\n    b {\n    if c {\n        D()\n    }\n}", ""},
		{"an else value", "if A() else { false } {\n    if b {\n        C()\n    }\n}", ""},
		{"a value arm", "if a {\n    if (if b { c } else { d }) {\n        C()\n    }\n}", ""},
		{"a comma beside an else value", "if a, (B() else { false }) {\n    C()\n}", ""},
		{"a comma beside a binding test", "if a, e is .X(n), n > 3 {\n    C()\n}", ""},
		{"a comma with a comment", "if a, // why\n    b {\n    C()\n}", ""},
		{"a loop", "for a {\n    if b {\n        C()\n    }\n}", ""},
		{"a jump in the outer condition", "if A() else return {\n    if b {\n        C()\n    }\n}", ""},
		{"a jump in the inner condition", "if b {\n    if x := A(1, B() else return) {\n        C()\n    }\n}", ""},
		{"a jump that loses its braces", "if A() else { return } {\n    if b {\n        C()\n    }\n}", "if A() else return {\n    if b {\n        C()\n    }\n}"},
	})
	runUp(t, V014, []upCase{
		{"an older package keeps its nested ifs", "if a {\n    if b {\n        C()\n    }\n}", ""},
		{"and has no comma", "if x := A() {\n    if b {\n        C()\n    }\n}", ""},
	})
}

func TestUpgradeGuards(t *testing.T) {
	runUp(t, V014, []upCase{
		{"return", "if a {\n    return b\n}", "if a { return b }"},
		{"bare return", "if a {\n\n    return\n\n}", "if a { return }"},
		{"fail", "if a {\n    fail Bad(at: 1)\n}", "if a { fail Bad(at: 1) }"},
		{"jumps", "l: for {\n    if a {\n        break\n    }\n    if b {\n        continue l\n    }\n}", "l: for {\n    if a { break }\n    if b { continue l }\n}"},
		{"a comment behind it", "if a {\n    return\n} // why", "if a { return } // why"},
		{"comments side by side", "if a {\n    return\n} // why\nB() // b", "if a { return } // why\nB()             // b"},
		{"a type test", "if T is u8 {\n    return 1\n}", "if T is u8 { return 1 }"},
		{"an else", "if a {\n    return\n} else {\n    B()\n}", ""},
		{"an else if", "if a {\n    B()\n} else if c {\n    return\n}", ""},
		{"no jump", "if a {\n    B()\n}", ""},
		{"no jump on one line", "if a { b = c }", ""},
		{"two statements", "if a {\n    B()\n    return\n}", ""},
		{"a comment first", "if a {\n    // why\n    return\n}", ""},
		{"a comment on the jump", "if a {\n    return // why\n}", ""},
		{"a comment behind the brace", "if a { // why\n    return\n}", ""},
		{"a comment last", "if a {\n    return\n    // why\n}", ""},
		{"a value on lines", "if a {\n    return B(\n        1,\n    )\n}", ""},
		{"a head on lines", "if a ||\n    b { return }", "if a ||\n    b {\n    return\n}"},
		{"inside one line", "x := G(fn(): int { if a { return 1 } })", ""},
	})
}

// TestUpgradeWidths: each rule that joins lines at and one past the limit,
// from both of its spellings.
func TestUpgradeWidths(t *testing.T) {
	// pad gives a name that makes s, with N replaced, n wide in the body.
	pad := func(s string, n int) string {
		return strings.ReplaceAll(s, "N", strings.Repeat("n", n-4-(len(s)-1)))
	}
	guard, open := "if a { return N }", "if a {\n    return N\n}"
	merged, nested := "if a && N {\n    C()\n}", "if a {\n    if N {\n        C()\n    }\n}"
	jump, braces := "x := A() else return N", "x := A() else {\n    return N\n}"
	width := func(long, s string, n int) string {
		return strings.ReplaceAll(s, "N", strings.Repeat("n", n-4-(len(long)-1)))
	}
	head := "if a && N {"
	runUp(t, V016, []upCase{
		{"a guard of 100", width(guard, open, 100), pad(guard, 100)},
		{"a guard of 101", pad(guard, 101), width(guard, open, 101)},
		{"a guard of 101 stays open", width(guard, open, 101), ""},
		{"a head of 100", width(head, nested, 100), width(head, merged, 100)},
		{"a head of 101", width(head, nested, 101), ""},
		{"a jump of 100", width(jump, braces, 100), pad(jump, 100)},
		{"a jump of 101", width(jump, braces, 101), ""},
		{"a jump of 101 on one line", strings.ReplaceAll(pad(jump, 101), "return", "{ return") + " }", pad(jump, 101)},
	})
	// A long call in a guard is wrapped only after the guard is opened.
	arg := strings.Repeat("n", 60)
	runUp(t, V016, []upCase{
		{"a call in a guard", "if abcdefgh { return A(" + arg + ", bcdefghijklmnop) }", "if abcdefgh {\n    return A(" + arg + ", bcdefghijklmnop)\n}"},
		{"a wrapped call in a guard", "if abcdefgh { return A(" + arg + ", bcdefghijklmnopqrstuvwxyz, cdefg) }",
			"if abcdefgh {\n    return A(\n        " + arg + ",\n        bcdefghijklmnopqrstuvwxyz,\n        cdefg,\n    )\n}"},
		// The braces go before the line is measured, so the call stays whole.
		{"a call beside a jump", "x := A(" + arg + ", bcdefghi) else { return cdefg }", "x := A(" + arg + ", bcdefghi) else return cdefg"},
		// A body that a merge moves left is measured where it ends up.
		{"a call in a merged body", "if a {\n    if b {\n        A(" + arg + ", bcdefghijklmnopqrst, c)\n    }\n}", "if a && b {\n    A(" + arg + ", bcdefghijklmnopqrst, c)\n}"},
	})
}

func TestUpgradeShortForms(t *testing.T) {
	runUp(t, V014, []upCase{
		{"fields", "x := P(a: a, b: c, d: d)", "x := P(a, b: c, d)"},
		{"a record", "x := (a: a, b: 1)", "x := (a, b: 1)"},
		{"one field", "x := (a: a)", "x := (a)"},
		{"on lines", "x := P(\n    a: a, // a\n    b: 1,\n)", "x := P(\n    a, // a\n    b: 1,\n)"},
		{"a comment between", "x := P(\n    a: // why\n    a,\n)", ""},
		{"no plain name", "x := P(a: a.a, b: &b, c: (c))", ""},
		{"a pattern", "P(a: a, ..) := x\nif P(b: b) := y {\n    B()\n}", ""},
		{"an arm", "match x {\n    .P(a: a) { B() }\n    _ {}\n}", ""},
		{"type arguments", "x := Zero[(a: a)]()", ""},
		{"in a quote", "x := quote { P(a: a) }", ""},
		{"return", "x := A() else { return }", "x := A() else return"},
		{"return a value", "x := A() else e { return B(e) }", "x := A() else e return B(e)"},
		{"on lines", "x := A() else {\n    fail Bad\n}", "x := A() else fail Bad"},
		{"jumps", "for {\n    A() else { continue }\n    B() else {\n        break\n    }\n}", "for {\n    A() else continue\n    B() else break\n}"},
		{"in an argument", "A(B() else { return }, c)", "A(B() else return, c)"},
		{"in the head of an if", "if x := A() else { return } {\n    B()\n}", "if x := A() else return {\n    B()\n}"},
		{"in the head of a for", "for {\n    for x := A() else { break } {\n        B() else { break }\n    }\n}", "for {\n    for x := A() else { break } {\n        B() else break\n    }\n}"},
		{"in the head of a for in", "for i in A() else { return }..9 {\n    B()\n}", ""},
		{"a jump with an else", "x := A() else { return B() else { 5 } }", ""},
		{"a jump with a jump", "x := A() else { return B() else { return } }", "x := A() else { return B() else return }"},
		{"a jump with a value if", "x := A() else { return if a { 1 } else { 2 } }", ""},
		{"a comment behind it", "x := A() else { return } // why", "x := A() else return // why"},
		{"a comment inside", "x := A() else {\n    return // why\n}", ""},
		{"a comment before", "x := A() else {\n    // why\n    return\n}", ""},
		{"a comment behind the brace", "x := A() else { // why\n    return\n}", ""},
		{"a value", "x := A() else { 1 }", ""},
		{"two statements", "x := A() else {\n    B()\n    return\n}", ""},
		{"a value on lines", "x := A() else {\n    return B(\n        1,\n    )\n}", ""},
	})
	runUp(t, Version{0, 13}, []upCase{
		{"0.13 has neither", "x := P(a: a)\ny := A() else { return }", ""},
	})
}

func TestVariantSpaces(t *testing.T) {
	runUp(t, V016, []upCase{
		{"after operators and keywords", "if a == .Red || b != .Blue && c is .Green(g: 1) {\n    d = .Red\n}\nreturn .Red", ""},
		{"in brackets", "A(.Red, x: .Blue(1), y: [.Red, .Blue])\nx := if a { .Red } else { .Blue }", ""},
		{"open ranges", "a = x is 3.. && c || x is ..5 && !(x is 1..) || x is 2.. || d\nb = x is 3.. | ..0 && c\ne = x is 1..2 && y[1..] == z[..2]", ""},
		{"array patterns", "for [a, b] in xs {\n    C()\n}\nfor i, [a, b] in xs {\n    C()\n}\nx := [1, 2] is y", ""},
	})
}

func TestLayoutRewritesNothing(t *testing.T) {
	in := "F() {\n  try A()\n  try B()\n  try C(x:x)\n  if a {\n return\n }\n if a { if b { D() } }\n  x := E() else { return }\n}\n"
	want := "F() {\n    try A()\n    try B()\n    try C(x: x)\n    if a { return }\n    if a { if b { D() } }\n    x := E() else { return }\n}\n"
	if got, err := Layout("a.mk", []byte(in)); err != nil || string(got) != want {
		t.Errorf("got (%v):\n%s\nwant:\n%s", err, got, want)
	}
}

// TestGuardSeesEveryChange: sameLongForm refuses what no rule may do.
func TestGuardSeesEveryChange(t *testing.T) {
	parse := func(body string) tree {
		tr, err := parseText("a.mk", "F() {\n    "+body+"\n}\n")
		if err != nil {
			t.Fatal(err)
		}
		return tr
	}
	same := [][2]string{
		{"if a { if b { C() } }", "if a, b { C() }"},
		{"if (a || b) && c { D() }", "if a || b { if c { D() } }"},
		{"try A()\n    try B() // b\n    // c\n    C()", "try { A()\n    B() // b\n    }\n    // c\n    C()"},
	}
	for _, c := range same {
		if err := sameLongForm(parse(c[0]), parse(c[1])); err != nil {
			t.Errorf("%q and %q: %v", c[0], c[1], err)
		}
	}
	differ := [][2]string{
		{"if (a || b) && c { D() }", "if a || b && c { D() }"},
		{"if a || b, c { D() }", "if a || b && c { D() }"},
		{"if a { if b { C() } }", "if a { if b { C() } else {} }"},
		{"if a { if b { C() } }\n    D()", "if a { if b { C() }\n    D() }"},
		{"try A()\n    B()", "try { A()\n    B() }"},
		{"try A(try B())", "try { A(B()) }"},
		{"A() // a\n    B()", "A()\n    B() // a"},
		{"A() // a", "A()"},
		{"x := P(a: b)", "x := P(b)"},
		{"x := A() else { return }", "x := A() else fail"},
		{"x := A() else { try B() }", "x := A() else { try { B() } }"},
		{"x := if a { try B() } else { 1 }", "x := if a { try { B() } } else { 1 }"},
	}
	for _, c := range differ {
		if strings.HasSuffix(c[1], "fail") {
			c[1] += " E"
		}
		if sameLongForm(parse(c[0]), parse(c[1])) == nil {
			t.Errorf("%q passes for %q", c[1], c[0])
		}
	}
}

// TestOneBadRewrite: a rewrite that cannot be made does not make the formatter
// parse the file once for each of the others.
func TestOneBadRewrite(t *testing.T) {
	const good = 256
	src := "F() {\n" + strings.Repeat("    x := P(a: a)\n", good) + "}\n"
	tr, err := parseText("a.mk", src)
	if err != nil {
		t.Fatal(err)
	}
	gs := shorthands(tr)
	at := uint32(strings.Index(src, "x"))
	bad := group{"bad", []edit{{at, at + 1, "y"}}}
	gs = append(gs[:100:100], append([]group{bad}, gs[100:]...)...)
	parses := 0
	rewrites = func() { parses++ }
	defer func() { rewrites = nil }()
	next := applyGroups("a.mk", tr, gs)
	if want := strings.ReplaceAll(src, "a: a", "a"); next.text != want {
		t.Errorf("the good rewrites are not made:\n%s", next.text)
	}
	if parses > 40 {
		t.Errorf("%d rewrites tried for one bad among %d", parses, good)
	}
}

// TestDotLine: a line of a try block that starts with a dot is the file's
// syntax error, on one line too.
func TestDotLine(t *testing.T) {
	for _, src := range []string{"F() {\n    try { .A() }\n}\n", "F() {\n    try {\n        .A()\n    }\n}\n", "F() {\n    try { .A().B() }\n}\n"} {
		_, err := Source("a.mk", []byte(src))
		var se *SyntaxError
		if !errors.As(err, &se) {
			t.Errorf("%q: %v", src, err)
		}
	}
}
