// Why: whether a keyword-named local is used or its keyword is meant depends
// on the token after the word, and there are as many cases as keywords times
// tokens. A word read wrongly leaves a program that computes something else.
//
// What: TestFixRename_EveryKeywordEveryToken, over keywordUses (a local used
// before every token that can follow a name) and keywordOwn (the keyword's own
// production beside a local of its name).
//
// How: each use is written as a function three ways: with the keyword, as mk
// fix is given it; with an ordinary name, as the control; and with the name
// mk fix chooses. mk fix must give the third exactly or leave the function as
// it is with a diagnostic. Every repaired function is then built and run
// beside its control and must return the same value.

package driver

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"mk/internal/ast"
	"mk/internal/diag"
)

const keywordSupport = `struct Box {
    n: int
}

Box.Get(&self): int {
    return self.n
}

Twice(x: int): int {
    return x * 2
}

Two(a: int, b: int): int {
    return a * 10 + b
}

Drop(x: int) {
    Assert(x > 0)
}

error Low(n: int)

May(n: int): Low!int {
    if n < 0 { fail Low(n: n) }
    return n + 1
}
`

// keywordUses are the bodies of `(n: int): int`, called with 5; KW is the
// local. The first line of each declares it.
var keywordUses = func() []string {
	var out []string
	// Every binary operator, where the local starts a block's value, a
	// binding, an argument, a condition and a parenthesis.
	for _, op := range []string{"+", "-", "*", "/", "%", "+%", "-%", "*%", "&", "|", "^", "<<", ">>"} {
		e := "KW " + op + " 2"
		out = append(out,
			"KW := n\n    left := if n > 2 { "+e+" } else { 0 }\n    return left",
			"KW := n\n    left := if n > 2 {\n        "+e+"\n    } else {\n        0\n    }\n    return left",
			"KW := n\n    left := "+e+"\n    return left",
			"KW := n\n    left := Two("+e+", KW)\n    return left",
			"KW := n\n    if "+e+" > 1 { return 7 }\n    return ("+e+") + 1")
	}
	for _, op := range []string{"==", "!=", "<", "<=", ">", ">="} {
		e := "KW " + op + " 2"
		out = append(out,
			"KW := n\n    left := if n > 2 { "+e+" } else { false }\n    return if left { 1 } else { 2 }",
			"KW := n\n    if "+e+" { return 7 }\n    return 8")
	}
	for _, op := range []string{"&&", "||"} {
		e := "KW " + op + " n > 9"
		out = append(out,
			"KW := n > 3\n    left := if n > 2 { "+e+" } else { false }\n    return if left { 1 } else { 2 }",
			"KW := n > 3\n    if "+e+" { return 7 }\n    return 8")
	}
	for _, op := range []string{"=", "+=", "-=", "*=", "/=", "%=", "&=", "|=", "^=", "<<=", ">>="} {
		out = append(out, "var KW := n\n    KW "+op+" 2\n    return KW")
	}
	return append(out,
		// An opening bracket, on the word and apart from it.
		"KW: fn(int): int = Twice\n    left := if n > 2 { KW(n) } else { 0 }\n    return left",
		"KW: fn(int): int = Twice\n    left := if n > 2 { KW (n) } else { 0 }\n    return left",
		"KW: fn(int): int = Twice\n    left := KW(n) + 1\n    return left",
		"KW: fn(int): int = Twice\n    _ = KW(n)\n    return 1",
		"KW := [n, 7]\n    left := if n > 2 { KW[1] } else { 0 }\n    return left",
		"KW := [n, 7]\n    left := KW[1] + KW [0]\n    return left",
		"var KW := [n, 7]\n    KW[1] = 3\n    return KW[1]",
		"KW := Box(n: n)\n    left := if n > 2 { KW.n } else { 0 }\n    return left",
		"KW := Box(n: n)\n    return KW.Get() + KW.n",
		"var KW := Box(n: n)\n    KW.n = 3\n    return KW.n",
		// Closers, separators and a brace.
		"KW := n\n    return Two(1, KW)",
		"KW := n\n    return [KW, 1][0] + [1, KW][1] + [KW; 3][2]",
		"KW := n\n    return [4, 5, 6, 7, 8, 9][KW]",
		"KW := n\n    return (KW + 1) + (1 + KW)",
		"KW := n\n    return (a: KW, b: 1).a",
		"KW := n\n    left := if n > 2 { KW } else { 0 }\n    return left",
		"KW := n\n    left := if n > 2 {\n        KW\n    } else {\n        0\n    }\n    return left",
		"KW := n > 2\n    if KW { return 7 }\n    return 8",
		"var left := 0\n    KW := n\n    for i in 0..KW { left += i }\n    for i in KW..9 { left += i }\n    return left",
		"KW := n\n    return match KW {\n        5 { 7 }\n        _ { 8 }\n    }",
		"KW := n\n    return match n {\n        5 if KW == 5 { 7 }\n        _ { 8 }\n    }",
		"KW: ?int = some(n)\n    left := KW else { 0 }\n    return left",
		"KW := n\n    left := May(KW) else { KW }\n    return left",
		// A line end after the word, and after the token before it.
		"KW := n\n    left := KW\n    return left",
		"KW := n\n    left := 1 +\n        KW\n    return left",
		"KW := n\n    return KW",
		"KW := n\n    return 1 + // a note\n        KW * // a note\n        2",
		"KW := n\n    left := Two(\n        KW,\n        KW\n    )\n    return left",
		"KW := &n\n    left := *KW + 1\n    return left",
		"KW := n\n    left := -KW + ~KW\n    return left",
		"KW := n > 2\n    return if !KW { 1 } else { 2 }",
		"KW: int = n\n    return KW",
	)
}()

// keywordOwn are bodies in which the keyword itself, written @, stands beside
// the local of its name.
var keywordOwn = map[string][]string{
	"return": {"KW := n\n    @ KW", "KW := n\n    @ (KW + 1) * 2", "KW := n\n    @ -KW", "KW := n\n    @ [KW, 2][0]",
		"KW := &n\n    @ *KW", "KW := n\n    @ -\n        KW", "KW := n\n    left := May(KW) else { @ 3 }\n    @ left", "KW := n\n    left := May(KW) else @ -3\n    @ left",
		"KW := n\n    if KW > 2 { @ - 1 }\n    @ KW", "KW := n\n    @ if KW > 2 { 1 } else { 2 }", "KW := n\n    @ Two(KW, 1)"},
	"if": {"KW := n\n    @ KW > 2 { return KW }\n    return 1", "KW := n\n    @ -KW < 2 { return KW }\n    return 1",
		"KW := n\n    return @ -KW < 2 { KW } else { 2 }", "KW := n\n    @ [KW][0] > 2 { return KW }\n    return 1", "KW := &n\n    @ *KW > 2 { return 7 }\n    return 1",
		"KW := n\n    @ (KW + 1) > 2 { return KW }\n    return 1"},
	"match":    {"KW := n\n    @ KW {\n        5 { return 7 }\n        _ { return KW }\n    }", "KW := n\n    @ -KW {\n        -5 { return 7 }\n        _ { return KW }\n    }", "KW := n\n    return @ (KW + 1) {\n        6 { 7 }\n        _ { KW }\n    }"},
	"for":      {"var KW := n\n    @ KW > 2 { KW -= 1 }\n    return KW", "var KW := n\n    @ -KW < -2 { KW -= 1 }\n    return KW", "var KW := n\n    @ { KW -= 1\n        if KW < 0 { break } }\n    return KW", "var KW := n\n    @ (a: x, b: y) in [(a: 1, b: 2)] { KW += x * y }\n    return KW"},
	"in":       {"KW := n\n    var left := 0\n    for i @ 0..KW { left += i }\n    return left", "KW := n\n    var left := 0\n    for i @ [KW, 2] { left += i }\n    return left", "KW := n\n    var left := 0\n    for i @ -KW..3 { left += i }\n    return left"},
	"else":     {"KW := n\n    return if KW > 2 { 1 } @ { KW }", "KW := n\n    return May(KW) @ { 3 }", "KW := n\n    return May(KW) @ e {\n        _ = e\n        3\n    }"},
	"fn":       {"KW: @(int): int = Twice\n    return KW(n)", "KW := n\n    g := @(x: int): int { return x }\n    return g(KW)", "KW := n\n    g := @(): int { return 3 }\n    return g() + KW"},
	"mut":      {"var KW := n\n    p := @ KW\n    *p = 3\n    return KW", "var KW := [n, 2]\n    p := @ KW[1]\n    *p = 3\n    return KW[1]"},
	"defer":    {"var KW := n\n    @ { _ = KW }\n    KW -= 1\n    return KW", "var KW := n\n    @ Drop(KW)\n    return KW"},
	"var":      {"KW := n\n    @ left := KW\n    left += 1\n    return left"},
	"become":   {"KW := n\n    @ Twice(KW)"},
	"break":    {"var KW := n\n    for {\n        KW -= 1\n        if KW < 2 { @ }\n    }\n    return KW", "var KW := n\n    for {\n        KW -= 1\n        if KW < 2 {\n            @\n        }\n    }\n    return KW"},
	"continue": {"var KW := 0\n    for i in 0..n {\n        if i == 2 { @ }\n        KW += i\n    }\n    return KW"},
}

// keywordFuncs are the functions of a file by name, as text from the name's
// line to the closing brace.
func keywordFuncs(text string) map[string]string {
	out := map[string]string{}
	for _, part := range strings.Split(text, "\n\n") {
		if name, _, ok := strings.Cut(part, "("); ok {
			out[name] = strings.TrimSuffix(part, "\n")
		}
	}
	return out
}

func TestFixRename_EveryKeywordEveryToken(t *testing.T) {
	t.Parallel()
	cache := t.TempDir()
	const main = "export Main(sys: &System) {\n}\n"
	fix := func(t *testing.T, path, text string) (string, Result) {
		if err := os.WriteFile(path, []byte(text), 0o644); err != nil {
			t.Fatal(err)
		}
		s, err := NewSession(Config{Root: path, CacheDir: cache, LazyStd: true})
		if err != nil {
			t.Fatal(err)
		}
		res, err := s.Fix(FixOptions{})
		if err != nil {
			t.Fatal(err)
		}
		b, err := os.ReadFile(path)
		if err != nil {
			t.Fatal(err)
		}
		return string(b), res.Final
	}
	// The controls, with an ordinary name, must be programs.
	body := func(tmpl, name, own string) string {
		return "(n: int): int {\n    " + strings.ReplaceAll(strings.ReplaceAll(tmpl, "KW", name), "@", own) + "\n}"
	}
	var controls strings.Builder
	for i, use := range keywordUses {
		fmt.Fprintf(&controls, "\nCu%d%s\n", i, body(use, "word", ""))
	}
	for kw, own := range keywordOwn {
		for i, use := range own {
			fmt.Fprintf(&controls, "\nCo%d%s%s\n", i, kw, body(use, "word", kw))
		}
	}
	path := filepath.Join(t.TempDir(), "main.mk")
	control := "\n" + controls.String()
	if err := os.WriteFile(path, []byte(keywordSupport+"\n"+main+control), 0o644); err != nil {
		t.Fatal(err)
	}
	if r := check(t, Config{Root: path, CacheDir: cache}); len(r.Report.Diags) != 0 {
		t.Fatalf("the controls have errors:\n%s", r.Report.Text(r.Sources))
	}

	var fixed, asserts strings.Builder
	renamed, withheld := 0, 0
	for k := range ast.TokenKind(ast.NumTokenKinds) {
		if !k.IsKeyword() {
			continue
		}
		kw := k.FixedText()
		type fn struct{ name, control, tmpl string }
		var fns []fn
		for i, use := range keywordUses {
			fns = append(fns, fn{fmt.Sprintf("Fu%d%s", i, kw), fmt.Sprintf("Cu%d", i), use})
		}
		for i, use := range keywordOwn[kw] {
			fns = append(fns, fn{fmt.Sprintf("Fo%d%s", i, kw), fmt.Sprintf("Co%d%s", i, kw), use})
		}
		src := keywordSupport + "\n" + main
		for _, f := range fns {
			src += "\n" + f.name + body(f.tmpl, kw, kw) + "\n"
		}
		after, left := fix(t, path, src)
		got := keywordFuncs(after)
		reported := map[string]bool{}
		for _, e := range left.Report.Diags {
			if e.Diag.Code == diag.E0102 {
				reported[itemNameAt(after, e.Diag.At.Start)] = true
			}
		}
		for _, f := range fns {
			switch got[f.name] {
			case f.name + body(f.tmpl, kw+"_", kw):
				renamed++
				fmt.Fprintf(&fixed, "\n%s\n", got[f.name])
				fmt.Fprintf(&asserts, "    Assert(%s(5) == %s(5))\n", f.name, f.control)
			case f.name + body(f.tmpl, kw, kw):
				withheld++
				if !reported[f.name] {
					t.Errorf("%s is left with no E0102:\n%s", kw, got[f.name])
				}
			default:
				t.Errorf("%s: renamed in part:\n%s", kw, got[f.name])
			}
		}
	}
	t.Logf("%d renamed, %d withheld", renamed, withheld)
	if renamed < 3*withheld {
		t.Errorf("too few renames: %d renamed, %d withheld", renamed, withheld)
	}
	if t.Failed() {
		return
	}
	tools := needTools(t)
	text := keywordSupport + "\nexport Main(sys: &System) {\n" + asserts.String() + "}\n" + fixed.String() + control
	if err := os.WriteFile(path, []byte(text), 0o644); err != nil {
		t.Fatal(err)
	}
	s, err := NewSession(Config{Root: path, CacheDir: cache, Tools: tools, Target: HostTarget()})
	if err != nil {
		t.Fatal(err)
	}
	res, paths, err := s.Build(filepath.Join(filepath.Dir(path), "app"+exeSuffix(HostTarget())))
	if err != nil || len(res.Report.Diags) > 0 || len(paths) != 1 {
		t.Fatalf("build: %v\n%s", err, res.Report.Text(res.Sources))
	}
	if _, errOut, code := runExe(t, HostTarget(), paths[0], ""); code != 0 {
		t.Errorf("a repaired function returns another value: exit %d\n%s", code, errOut)
	}
}
