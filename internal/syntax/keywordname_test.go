// Why: the rename of a keyword-named local is proven only when it reaches
// every use; one missed use leaves a program that no longer parses or means
// something else.
//
// What: TestKeywordName_EveryKeyword, TestKeywordName_UseRecognised,
// TestKeywordName_KeywordKept, TestKeywordName_Withheld and
// TestKeywordName_FreshName.
//
// How: parses a function that declares a keyword as a local, applies the
// fixes offered, and parses the result, which must be the same function with
// another name.

package syntax

import (
	"strings"
	"testing"

	"mk/internal/ast"
	"mk/internal/diag"
)

// repairName parses src, applies its proven fixes and returns the text with
// the codes that are left.
func repairName(t *testing.T, src string) (string, string) {
	t.Helper()
	r := parse(t, src, Options{})
	out := r.src.Text
	for i := len(r.diags) - 1; i >= 0; i-- {
		if len(r.diags[i].Fixes) > 0 {
			out = applyFix(out, r.diags[i])
		}
	}
	return out, parse(t, out, Options{}).codeList()
}

func allKeywords() []string {
	var out []string
	for k := range ast.TokenKind(ast.NumTokenKinds) {
		if k.IsKeyword() {
			out = append(out, k.FixedText())
		}
	}
	return out
}

// TestKeywordName_EveryKeyword: each keyword as a parameter, used in every
// position whose next token rules the keyword's own meaning out, is renamed
// throughout or keeps every spelling. None is renamed in part.
func TestKeywordName_EveryKeyword(t *testing.T) {
	t.Parallel()
	uses := []string{
		"    x := KW == 1\n",
		"    x := (1 + KW)\n",
		"    G(KW, 1)\n",
		"    G(1, KW)\n",
		"    if 2 != KW {\n    }\n",
		"    for i in 0..KW {\n    }\n",
		"    for i in KW..9 {\n    }\n",
		"    match KW {\n        _ {}\n    }\n",
		"    return KW\n",
		"    x := KW\n    y := 1\n",
		"    x := [KW, 1]\n",
		"    x := [KW; 3]\n",
		"    x := (KW)\n",
		"    x := (a: KW)\n",
		"    x := KW as u8\n",
		"    x := H(KW) else { KW }\n",
		"    x := fn(): int { return KW }\n",
		"    KW += 1\n",
		"    KW = 1\n",
		"    x := KW.a\n",
		"    KW.a = 1\n",
		"    x := 1 + // a comment, KW\n        KW * 2\n",
		"    Print(\"{KW} KW\", (v: KW))\n",
	}
	renamed := 0
	for _, kw := range allKeywords() {
		for _, use := range uses {
			tmpl := "F(KW: int): int {\n" + use + "}\n"
			if kw == "const" || kw == "var" { // a parameter's modifier
				tmpl = "F(): int {\n    KW := 3\n" + use + "}\n"
			}
			src := strings.ReplaceAll(tmpl, "KW", kw)
			fixed, left := repairName(t, src)
			// The comment and the string keep the keyword.
			want := strings.ReplaceAll(tmpl, "KW", kw+"_")
			for _, text := range []string{"comment, ", "\"{", "} "} {
				want = strings.ReplaceAll(want, text+kw+"_", text+kw)
			}
			switch {
			case fixed == want && (left == "" || left == "E1222" && strings.Contains(use, " as ")):
				renamed++
			case fixed == src && left != "":
				t.Logf("%s: left unrenamed in %q", kw, use)
			default:
				t.Errorf("%s: %q became %q, left %s", kw, src, fixed, left)
			}
		}
	}
	if all := len(allKeywords()) * len(uses); renamed < all*19/20 {
		t.Errorf("%d of %d uses renamed", renamed, all)
	}
}

// TestKeywordName_UseRecognised: a use before the brace that opens the body
// of its head, and one that ends its line, is renamed with the declaration.
func TestKeywordName_UseRecognised(t *testing.T) {
	t.Parallel()
	for _, body := range []string{
		"    gen := 3\n    if gen > 2 && n != gen {\n        return gen\n    }\n",
		"    gen := 3\n    if n == 1 {\n    } else if n != gen {\n    }\n",
		"    gen := 3\n    x := if n != gen { gen } else { 1 }\n",
		"    gen := 3\n    for n != gen {\n    }\n",
		"    gen := 3\n    x := gen\n    y := gen\n\n    return y\n",
		"    var gen := 3\n    gen = 4\n    gen += gen\n",
		"    if n > 0 {\n        gen := 3\n        G(gen)\n    } else {\n        gen := 4\n        G(gen)\n    }\n",
	} {
		src := "F(n: int): int {\n" + body + "}\n"
		fixed, left := repairName(t, src)
		if want := strings.ReplaceAll(src, "gen", "gen_"); fixed != want || left != "" {
			t.Errorf("%q became\n%s\nleft %s", src, fixed, left)
		}
	}
	// The brace may follow a contract clause too.
	src := "F(gen: int): int\n    requires 0 < gen\n{\n    return gen\n}\n"
	if fixed, left := repairName(t, src); fixed != strings.ReplaceAll(src, "gen", "gen_") || left != "" {
		t.Errorf("a contract: %s left %s", fixed, left)
	}
}

// TestKeywordName_KeywordKept: beside a local of its spelling a keyword that
// starts an expression or a statement is still that keyword.
func TestKeywordName_KeywordKept(t *testing.T) {
	t.Parallel()
	for _, c := range []struct{ src, want string }{
		{"F(if: int): int {\n    return if if > 2 { 1 } else { if }\n}\n",
			"F(if_: int): int {\n    return if if_ > 2 { 1 } else { if_ }\n}\n"},
		{"F(fn: int): int {\n    g := fn(x: int): int { return x }\n    return g(fn)\n}\n",
			"F(fn_: int): int {\n    g := fn(x: int): int { return x }\n    return g(fn_)\n}\n"},
		{"F(try: int): E!int {\n    x := try G(try)\n    return x\n}\n",
			"F(try_: int): E!int {\n    x := try G(try_)\n    return x\n}\n"},
		{"F(match: int): int {\n    match match {\n        _ { return match }\n    }\n}\n",
			"F(match_: int): int {\n    match match_ {\n        _ { return match_ }\n    }\n}\n"},
		{"F(return: int): int {\n    return return\n}\n",
			"F(return_: int): int {\n    return return_\n}\n"},
		// No local of that name: the keyword is what it was.
		{"F(n: int): int {\n    if n > 2 {\n        return 1\n    }\n    return n\n}\n",
			"F(n: int): int {\n    if n > 2 {\n        return 1\n    }\n    return n\n}\n"},
	} {
		if fixed, left := repairName(t, c.src); fixed != c.want || left != "" {
			t.Errorf("%q became %q, left %s", c.src, fixed, left)
		}
	}
}

// TestKeywordName_Withheld: where the tokens cannot show that every use was
// found, the rename is an alternative that says why and where the spelling
// stands; the other errors are still reported.
func TestKeywordName_Withheld(t *testing.T) {
	t.Parallel()
	for _, c := range []struct{ name, src, codes, why string }{
		{"syntax error", "F() {\n    gen := 3\n    x := )\n    G(gen)\n}\n", "E0102 E0101", "a syntax error in this declaration may hide a use of it"},
		{"keyword or name", "F() {\n    try := 3\n    G(try, 1)\n    x := try - 1\n}\n", "E0102", "`try` may be the keyword or the name at 4:10"},
		{"operator after a statement's keyword", "F(): int {\n    return := 3\n    x := if return > 2 { return - 1 } else { 0 }\n    return x\n}\n", "E0102", "`return` may be the keyword or the name at 3:26"},
		{"bracket after a statement's keyword", "F() {\n    fail := [1]\n    x := if G(fail) { fail[0] } else { 0 }\n}\n", "E0102", "`fail` may be the keyword or the name at 3:23"},
		{"keyword before a line", "F() {\n    mut := 3\n    x := mut\n    if x == 1 { }\n}\n", "", "`mut` may be the keyword or the name at 3:10"},
		{"body ended early", "F() {\n    gen := 3\n    }\n    x += gen\n}\n", "", "the code after this declaration may belong to it, with uses at 4:10"},
		{"unclosed bracket", "F() {\n    gen := 3\n    x := (gen\n", "", "a syntax error in this declaration may hide a use of it"},
	} {
		r := parse(t, c.src, Options{})
		var d *diag.Diagnostic
		for _, x := range r.diags {
			if x.Code == diag.E0102 && d == nil {
				d = x
			}
			for _, f := range x.Fixes {
				if x.Code == diag.E0102 {
					t.Errorf("%s: a fix is offered: %s", c.name, f.Why)
				}
			}
		}
		if d == nil || len(d.Alternatives) != 1 || !strings.Contains(d.Alternatives[0], c.why) {
			t.Errorf("%s: want an alternative with %q: %v", c.name, c.why, r.codes())
			if d != nil {
				t.Logf("  %q", d.Alternatives)
			}
			continue
		}
		if c.codes != "" && r.codeList() != c.codes {
			t.Errorf("%s: codes %s, want %s", c.name, r.codeList(), c.codes)
		}
	}
	// The next function is no part of the broken one.
	r := parse(t, "F() {\n    x := )\n}\n\nG() {\n    gen := 3\n    H(gen)\n}\n", Options{})
	if d := r.diags[len(r.diags)-1]; d.Code != diag.E0102 || len(d.Fixes) != 1 || len(d.Fixes[0].Edits) != 2 {
		t.Errorf("a sound function keeps its fix: %v", r.codes())
	}
}

// TestKeywordName_FreshName: the name offered is free under the rule that
// ignores case and underscores, for a keyword and for a universe name.
func TestKeywordName_FreshName(t *testing.T) {
	t.Parallel()
	// A field or member is named as its declaration is, not freely.
	member := parse(t, "struct T {\n    type_: int\n}\n\nF(t: T): T {\n    G(t.type)\n    return T(type: 1)\n}\n", Options{})
	for _, d := range member.diags {
		if d.Code != diag.E0102 || len(d.Fixes) != 0 || len(d.Alternatives) != 1 || d.Alternatives[0] != "rename it to `type_`" {
			t.Errorf("a member: %v %q", d.Code, d.Alternatives)
		}
	}
	if len(member.diags) != 2 {
		t.Errorf("members: %v", member.codes())
	}
	// One declared in the file under the keyword gets one name everywhere.
	field := parse(t, "struct T {\n    type: int\n}\n\nF(t: T): T {\n    type_ := t.type\n    return T(type: type_)\n}\n", Options{})
	for _, d := range field.diags {
		if d.Code != diag.E0102 || len(d.Fixes) != 0 || len(d.Alternatives) != 1 || d.Alternatives[0] != "rename it to `type_2`" {
			t.Errorf("a field: %v %q", d.Code, d.Alternatives)
		}
	}
	if len(field.diags) != 3 {
		t.Errorf("fields: %v", field.codes())
	}
	for _, c := range []struct{ src, want string }{
		{"F() {\n    gen := 1\n    G(gen)\n}\n", "`gen_`"},
		{"F() {\n    gen := 1\n    gen_ := 2\n    G(gen)\n}\n", "`gen_2`"},
		{"F() {\n    gen := 1\n    Gen := 2\n    G(gen)\n}\n", "`gen_2`"},
		{"F() {\n    gen := 1\n    gen_ := 2\n    gen2 := 2\n    G(gen)\n}\n", "`gen_3`"},
		{"F(type: Type) {\n    G(type)\n}\n", "`type_`"},
		{"F() {\n    fields := 4\n}\n", "`fields_`"},
		{"F() {\n    fields := 4\n    fields_ := 7\n}\n", "`fields_2`"},
		{"F(fields_: int) {\n    fields := 4\n}\n", "`fields_2`"},
		{"F() {\n    Fields := 4\n}\n", "`fields_`"},
	} {
		r := parse(t, c.src, Options{})
		if len(r.diags) != 1 || r.diags[0].Code != diag.E0102 {
			t.Errorf("%q: %v", c.src, r.codes())
			continue
		}
		d := r.diags[0]
		got := strings.Join(d.Alternatives, "; ")
		for _, f := range d.Fixes {
			got += f.Why
		}
		if !strings.HasSuffix(got, c.want) {
			t.Errorf("%q: offered %q, want %s", c.src, got, c.want)
		}
	}
}
