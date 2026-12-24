// Why: an error that suggests code which does not compile, or that does
// something else than it says, costs more than one that suggests nothing.
// What: TestArrayViewFix and TestArrayViewNoFix (E0301 for an array where a
// slice is expected), TestSliceViewFixShown, TestNarrowingChoices
// and TestNarrowingBounds (E0303), TestNextStepJSON,
// TestStrIndexChoices (E0308), TestByteAccessBounds, TestConflictNextStep and
// TestConflictTemporary (E0501, E0502 and E0504), TestFlowClauseCost (E0601
// and E0604).
// How: every quoted replacement is written over the rejected expression and
// the program checked again; values are asserted in a const, which the
// compiler evaluates.

package driver

import (
	"regexp"
	"slices"
	"strings"
	"testing"

	"mk/internal/diag"
)

const viewDecls = `const Base: [4]u8 = [1, 2, 3, 4]

struct Page {
    buf: [4]u8
}

struct Hold {
    data: []u8
}

Read(xs: []u8): int {
    return xs.Len()
}

Fill(xs: mut []u8) {
    xs[0] = 1
}

Make(): [4]u8 {
    return [1, 2, 3, 4]
}

`

// oneDiag is the verified check of src, which must report code once and no
// other code; an E0301 may repeat on the record or struct that holds it.
func oneDiag(t *testing.T, src string, code diag.Code) *diag.Diagnostic {
	t.Helper()
	r, _ := verifiedCheck(t, src)
	var at *diag.Diagnostic
	for _, e := range r.Report.Diags {
		if e.Diag.Code != code || at != nil {
			t.Fatalf("want one %v:\n%s", code, diagLines(r))
		}
		at = e.Diag
	}
	if at == nil {
		t.Fatalf("want one %v, got none", code)
	}
	return at
}

func mustCheck(t *testing.T, src string) {
	t.Helper()
	if r := checkText(t, src); len(r.Report.Diags) != 0 {
		t.Errorf("does not check:\n%s\n%s", src, diagLines(r))
	}
}

// TestArrayViewFix: an array that is a place gets the edit that views it,
// with the mutability the slice asks for and the parentheses it needs, and
// both spellings the text names compile.
func TestArrayViewFix(t *testing.T) {
	t.Parallel()
	for _, c := range []struct{ name, body, at, view, loan string }{
		{"local", "F(): int {\n    a: [4]u8 = [0; 4]\n    return Read(@)\n}\n", "a", "a[..]", "&a"},
		{"parameter", "F(a: [4]u8): int {\n    return Read(@)\n}\n", "a", "a[..]", "&a"},
		{"field", "F(p: &Page): []u8 {\n    return @\n}\n", "p.buf", "p.buf[..]", "&p.buf"},
		{"element", "F(ps: []Page, i: int): int {\n    return Read(@)\n}\n", "ps[i].buf", "ps[i].buf[..]", "&ps[i].buf"},
		{"dereference", "F(p: &[4]u8): int {\n    return Read(@)\n}\n", "*p", "(*p)[..]", "&*p"},
		{"binding", "F(a: [4]u8): int {\n    s: []u8 = @\n    return s.Len()\n}\n", "a", "a[..]", "&a"},
		{"struct field", "F(a: [4]u8): int {\n    h := Hold(data: @)\n    return h.data.Len()\n}\n", "a", "a[..]", "&a"},
		{"mut local", "F() {\n    var a: [4]u8 = [0; 4]\n    Fill(@)\n}\n", "a", "mut a[..]", "mut a"},
		{"mut var field", "F() {\n    var p := Page(buf: [0; 4])\n    Fill(@)\n}\n", "p.buf", "mut p.buf[..]", "mut p.buf"},
		{"mut reference field", "F(p: mut Page) {\n    Fill(@)\n}\n", "p.buf", "mut p.buf[..]", "mut p.buf"},
		{"mut slice element", "F(ps: mut []Page) {\n    Fill(@)\n}\n", "ps[0].buf", "mut ps[0].buf[..]", "mut ps[0].buf"},
		{"mut dereference", "F(p: mut [4]u8) {\n    Fill(@)\n}\n", "*p", "mut (*p)[..]", "mut *p"},
		{"mut reference bound by a pattern", "F(o: ?mut Page) {\n    match o {\n        some(p) { Fill(@) }\n        none { }\n    }\n}\n", "p.buf", "mut p.buf[..]", "mut p.buf"},
		{"mut slice bound by a pattern", "F(o: ?mut []Page) {\n    match o {\n        some(ps) { Fill(@) }\n        none { }\n    }\n}\n", "ps[0].buf", "mut ps[0].buf[..]", "mut ps[0].buf"},
	} {
		t.Run(c.name, func(t *testing.T) {
			t.Parallel()
			src := viewDecls + strings.Replace(c.body, "@", c.at, 1)
			d := oneDiag(t, src, diag.E0301)
			if len(d.Fixes) != 1 || d.Fixes[0].Class != diag.Compiles || len(d.Alternatives) != 0 {
				t.Fatalf("want one compiles fix, got %+v and %q", d.Fixes, d.Alternatives)
			}
			for _, w := range []string{"`" + c.at + "` is an array", "`" + c.view + "`", "`" + c.loan + "` also works"} {
				if !strings.Contains(d.Fixes[0].Why, w) {
					t.Errorf("reason %q does not say %q", d.Fixes[0].Why, w)
				}
			}
			if strings.Contains(d.Fixes[0].Why, "mut") != strings.HasPrefix(c.view, "mut ") {
				t.Errorf("reason %q names mut for the wrong slice", d.Fixes[0].Why)
			}
			fixed := viewDecls + strings.Replace(c.body, "@", c.view, 1)
			if out := applyFix(src, d.Fixes[0]); out != fixed {
				t.Errorf("applied:\n%s\nwant:\n%s", out, fixed)
			}
			mustCheck(t, fixed)
			mustCheck(t, viewDecls+strings.Replace(c.body, "@", c.loan, 1))
		})
	}
	// A const is viewed through `&`: `Base[..]` is a view of a copy.
	for _, body := range []string{"F(): int {\n    return Read(Base)\n}\n", "F(): []u8 {\n    return Base\n}\n", "F(): int {\n    s: []u8 = Base\n    n := Read(s)\n    return s.Len() + n\n}\n"} {
		src := viewDecls + body
		d := oneDiag(t, src, diag.E0301)
		if len(d.Fixes) != 1 || len(d.Alternatives) != 0 || !strings.Contains(d.Fixes[0].Why, "`&Base` is a shared view") {
			t.Fatalf("const: fixes %+v, alternatives %q", d.Fixes, d.Alternatives)
		}
		mustCheck(t, applyFix(src, d.Fixes[0]))
	}
	// In parentheses the expression inside carries the one fix.
	paren := viewDecls + "F(p: &Page): int {\n    return Read((p.buf))\n}\n"
	r, _ := verifiedCheck(t, paren)
	var fixes []diag.Fix
	for _, e := range r.Report.Diags {
		fixes = append(fixes, e.Diag.Fixes...)
	}
	if len(fixes) != 1 || !strings.Contains(applyFix(paren, fixes[0]), "Read((p.buf[..]))") {
		t.Fatalf("parentheses: fixes %+v", fixes)
	}
	mustCheck(t, applyFix(paren, fixes[0]))
	src := viewDecls + "F(): int {\n    data: [4]u8 = [0; 4]\n    h := Hold(data)\n    return h.data.Len()\n}\n"
	d := oneDiag(t, src, diag.E0301)
	if len(d.Fixes) != 1 {
		t.Fatalf("shorthand: fixes %+v", d.Fixes)
	}
	out := applyFix(src, d.Fixes[0])
	if !strings.Contains(out, "Hold(data: data[..])") {
		t.Errorf("shorthand: applied:\n%s", out)
	}
	mustCheck(t, out)
}

// TestArrayViewNoFix: where no edit in place is right, there is none: a
// value is not repeated, a local that is not var is not borrowed `mut`, a
// view that would outlive its array is not claimed to work, and another
// element type gets no suggestion at all.
func TestArrayViewNoFix(t *testing.T) {
	t.Parallel()
	for _, c := range []struct{ name, body, alt string }{
		{"call", "F(): int {\n    return Read(Make())\n}\n", "bind the array to a local first and use `x[..]`"},
		{"literal", "F(b: u8): int {\n    return Read([b, b])\n}\n", "bind the array to a local first"},
		{"mut call", "F() {\n    Fill(Make())\n}\n", "bind the array to a `var` local first and use `mut x[..]`"},
		{"not var", "F(a: [4]u8) {\n    Fill(a)\n}\n", "declare `a` with `var`, then write `mut a[..]`"},
		{"part of a local that is not var", "F() {\n    p := Page(buf: [0; 4])\n    Fill(p.buf)\n}\n", "declare `p` with `var`, then write `mut p.buf[..]`"},
		{"loop variable", "F(xs: [2][4]u8) {\n    for x in xs { Fill(x) }\n}\n", "copy it to a `var` local `y` first, then write `mut y[..]`"},
		{"part of a loop variable", "F(ps: [2]Page) {\n    for p in ps { Fill(p.buf) }\n}\n", "copy it to a `var` local `y` first, then write `mut y.buf[..]`"},
		{"match binding", "F(o: ?[4]u8) {\n    match o {\n        some(x) { Fill(x) }\n        none { }\n    }\n}\n", "`x` has no `var` form here: copy it to a `var` local `y` first, then write `mut y[..]`"},
		{"behind a shared reference", "F(p: &Page) {\n    Fill(p.buf)\n}\n", ""},
		{"behind a shared slice", "F(ps: []Page) {\n    Fill(ps[0].buf)\n}\n", ""},
		{"mut const", "F() {\n    Fill(Base)\n}\n", ""},
		{"returned local", "F(): []u8 {\n    a: [4]u8 = [0; 4]\n    return a\n}\n", "a view of the local `a` ends with this function"},
		{"returned parameter", "F(p: Page): []u8 {\n    return p.buf\n}\n", "a view of the local `p` ends with this function"},
		{"returned in a struct", "F(): Hold {\n    a: [4]u8 = [0; 4]\n    return Hold(data: a)\n}\n", "a view of the local `a` ends with this function"},
		{"returned call", "F(): []u8 {\n    return Make()\n}\n", "a view of an array made here ends with this function"},
		{"another element type", "F(a: [4]u16): int {\n    return Read(a)\n}\n", ""},
	} {
		t.Run(c.name, func(t *testing.T) {
			t.Parallel()
			d := oneDiag(t, viewDecls+c.body, diag.E0301)
			if len(d.Fixes) != 0 {
				t.Errorf("fixes %+v, want none", d.Fixes)
			}
			if c.alt == "" && len(d.Alternatives) != 0 || c.alt != "" && (len(d.Alternatives) != 1 || !strings.Contains(d.Alternatives[0], c.alt)) {
				t.Errorf("alternatives %q, want %q", d.Alternatives, c.alt)
			}
		})
	}
	// Each arm of a returned `if` leaves the function too.
	r, _ := verifiedCheck(t, viewDecls+"F(c: bool): []u8 {\n    a: [4]u8 = [0; 4]\n    b: [4]u8 = [1; 4]\n    return if c { a } else { b }\n}\n")
	for _, e := range r.Report.Diags {
		if len(e.Diag.Fixes) != 0 || len(e.Diag.Alternatives) != 1 || !strings.Contains(e.Diag.Alternatives[0], "ends with this function") {
			t.Errorf("arm: fixes %+v alternatives %q", e.Diag.Fixes, e.Diag.Alternatives)
		}
	}
	// A view that escapes through a binding is seen by the flow check alone:
	// the edit types and then draws E0603, so it is an alternative that says so.
	src := viewDecls + "F(): []u8 {\n    a: [4]u8 = [0; 4]\n    x: []u8 = a\n    return x\n}\n"
	d := oneDiag(t, src, diag.E0301)
	if len(d.Fixes) != 0 || len(d.Alternatives) != 1 ||
		!strings.Contains(d.Alternatives[0], "a shared view of it while `a` lives") ||
		!strings.Contains(d.Alternatives[0], "(not checked to compile: recompiled, then E0603") {
		t.Fatalf("escape through a binding: fixes %+v, alternatives %q", d.Fixes, d.Alternatives)
	}
	oneDiag(t, strings.Replace(src, "= a\n", "= a[..]\n", 1), diag.E0603)
	// The way out the text names does check.
	mustCheck(t, viewDecls+"F() {\n    var a: [4]u8 = [0; 4]\n    Fill(mut a[..])\n    x := Make()\n    _ = Read(x[..])\n    var y := Make()\n    Fill(mut y[..])\n}\n")
}

// TestSliceViewFixShown: a `mut []T` where a `[]T` is expected shows the
// expression it re-slices, and the fix checks.
func TestSliceViewFixShown(t *testing.T) {
	t.Parallel()
	src := viewDecls + "F(s: mut []u8): int {\n    n := Read(s)\n    s[0] = 2\n    return n\n}\n"
	r, _ := verifiedCheck(t, src)
	if txt := r.Report.Text(r.Sources); !strings.Contains(txt, "fix (compiles): a `mut []T` is passed where a `[]T` is expected as its shared view: `s[..]`\n") {
		t.Errorf("text:\n%s", txt)
	}
	mustCheck(t, applyFixes(r, src))
}

// TestNextStepJSON: the edits and alternatives reach the JSON report, at the
// expression's own place.
func TestNextStepJSON(t *testing.T) {
	t.Parallel()
	for _, c := range []struct{ src, want string }{
		{"Read(xs: []u8): int {\n    return xs.Len()\n}\n\nF(a: [4]u8): int {\n    return Read(a)\n}\n",
			`"line":6,"col":18,"end_line":6,"end_col":18,"text":"[..]"}],"why":"` + "`a` is an array: `a[..]` is a shared view of it while `a` lives (`&a` also works)" + `"}],"alternatives":[]`},
		{"Read(xs: []u8): int {\n    return xs.Len()\n}\n\nF(s: mut []u8): int {\n    return Read(s)\n}\n",
			`"line":6,"col":18,"end_line":6,"end_col":18,"text":"[..]"}],"why":"` + "a `mut []T` is passed where a `[]T` is expected as its shared view: `s[..]`" + `"}],"alternatives":[]`},
		{"F(word: str, i: int): u8 {\n    return word[i]\n}\n",
			`"alternatives":["` + "`word.Byte(i)` for the byte there, bounds-checked" + `","` + "`word.Scalars()` to loop over its characters, `word.AsBytes()` for a view of its bytes" + `"]`},
		{"F(n: int): u8 {\n    return u8(n)\n}\n",
			`"fixes":[],"alternatives":["` + "`Cast[u8](n)`, which panics outside 0 to 255" + `","` + "`Trunc[u8](n)`, which keeps the low 8 bits" + `"]`},
	} {
		r, _ := verifiedCheck(t, c.src)
		if out := string(r.Report.WriteJSON(r.Sources)); !strings.Contains(out, c.want) {
			t.Errorf("%s\nwant %s", out, c.want)
		}
	}
}

// TestNarrowingBounds: the ranges and wrapped values E0303 names for each
// pair of signs and widths are what Cast and Trunc do, run at the bounds and
// one past them.
func TestNarrowingBounds(t *testing.T) {
	t.Parallel()
	for _, c := range []struct {
		from, to string
		ok, bad  []string    // Cast accepts, Cast panics
		trunc    [][2]string // value, Trunc's result
		says     []string
	}{
		{"i8", "u16", []string{"0", "127"}, []string{"-1", "-128"}, [][2]string{{"-1", "65535"}, {"-128", "65408"}}, []string{"panics on a negative value", "-1 becomes 65535"}},
		{"i64", "u32", []string{"0", "4294967295"}, []string{"-1", "4294967296"}, [][2]string{{"-1", "4294967295"}, {"4294967296", "0"}}, []string{"outside 0 to 4294967295", "low 32 bits"}},
		{"u64", "i64", []string{"0", "9223372036854775807"}, []string{"9223372036854775808"}, [][2]string{{"9223372036854775808", "-9223372036854775808"}, {"18446744073709551615", "-1"}}, []string{"above 9223372036854775807", "top one as the sign"}},
		{"int", "i8", []string{"-128", "127"}, []string{"-129", "128"}, [][2]string{{"128", "-128"}, {"-129", "127"}}, []string{"outside -128 to 127", "low 8 bits"}},
	} {
		d := oneDiag(t, "F(x: "+c.from+"): "+c.to+" {\n    return "+c.to+"(x)\n}\n", diag.E0303)
		for _, w := range c.says {
			if !strings.Contains(strings.Join(d.Alternatives, "\n"), w) {
				t.Errorf("%s to %s: alternatives %q do not say %q", c.from, c.to, d.Alternatives, w)
			}
		}
		run := func(fn, v, want string) []string {
			return codes(checkText(t, "F(x: "+c.from+"): "+c.to+" {\n    return "+fn+"["+c.to+"](x)\n}\n\nRun(): int {\n    Assert(F("+v+") == "+want+")\n    return 0\n}\n\nconst Ran: int = Run()\n"))
		}
		for _, v := range c.ok {
			if got := run("Cast", v, v); len(got) != 0 {
				t.Errorf("Cast[%s](%s): %v", c.to, v, got)
			}
		}
		for _, v := range c.bad {
			if got := run("Cast", v, "0"); !slices.Equal(got, []string{"E0901"}) {
				t.Errorf("Cast[%s](%s): %v, want a panic", c.to, v, got)
			}
		}
		for _, v := range c.trunc {
			if got := run("Trunc", v[0], v[1]); len(got) != 0 {
				t.Errorf("Trunc[%s](%s) is not %s: %v", c.to, v[0], v[1], got)
			}
		}
	}
}

// quoted is every `...` of s that starts with one of heads.
func quoted(s string, heads ...string) []string {
	var out []string
	for _, m := range regexp.MustCompile("`([^`]+)`").FindAllStringSubmatch(s, -1) {
		for _, h := range heads {
			if strings.HasPrefix(m[1], h) {
				out = append(out, m[1])
			}
		}
	}
	return out
}

// over is src with d's expression replaced by text.
func over(src string, d *diag.Diagnostic, text string) string {
	return src[:d.At.Start] + text + src[d.At.End:]
}

// TestNarrowingChoices: `u8(x)` of a literal, a named constant and a
// variable at -1, 0, 255 and 256. A constant that fits converts; one that
// does not is named with the range and offered no Cast, which would always
// panic; a variable is offered both. Every call the text quotes compiles in
// the operand's place, and the value it names for Trunc is the one computed.
func TestNarrowingChoices(t *testing.T) {
	t.Parallel()
	for _, v := range []struct {
		n, low string
		fits   bool
	}{{"-1", "255", false}, {"0", "0", true}, {"255", "255", true}, {"256", "0", false}} {
		for _, form := range []string{"literal", "constant", "variable"} {
			t.Run(form+" "+v.n, func(t *testing.T) {
				t.Parallel()
				src := "const N: int = " + v.n + "\n\nF(n: int): u8 {\n    return u8(@)\n}\n\nRun(): int {\n    Assert(F(" + v.n + ") == " + v.low + ")\n    return 0\n}\n\nconst Ran: int = Run()\n"
				arg := map[string]string{"literal": v.n, "constant": "N", "variable": "n"}[form]
				src = strings.Replace(src, "@", arg, 1)
				if v.fits && form != "variable" {
					mustCheck(t, src)
					return
				}
				d := oneDiag(t, src, diag.E0303)
				all := strings.Join(d.Alternatives, "\n")
				calls := quoted(all, "Cast[", "Trunc[")
				want := []string{"Cast[u8](n)", "Trunc[u8](n)"}
				if form != "variable" {
					want = []string{"Trunc[u8](" + arg + ")"}
					if !strings.Contains(d.Message, v.n+" does not fit `u8`, which holds 0 to 255") || !strings.Contains(all, "which gives "+v.low) {
						t.Errorf("message %q, alternatives %q", d.Message, d.Alternatives)
					}
				} else if !strings.Contains(all, "outside 0 to 255") || !strings.Contains(all, "low 8 bits") {
					t.Errorf("alternatives %q", d.Alternatives)
				}
				if len(d.Fixes) != 0 || !slices.Equal(calls, want) {
					t.Fatalf("fixes %+v, calls %q, want none and %q", d.Fixes, calls, want)
				}
				for _, call := range calls {
					r := checkText(t, over(src, d, call))
					// Run asserts the low bits, so a Cast that panics is
					// E0901 at Ran and nothing else is an error.
					if panics := strings.HasPrefix(call, "Cast") && !v.fits; panics != slices.Equal(codes(r), []string{"E0901"}) || !panics && len(r.Report.Diags) != 0 {
						t.Errorf("%s:\n%s", call, diagLines(r))
					}
				}
			})
		}
	}
	// The other pairs, an alias and a name of another case of operand: the
	// quoted calls compile as well.
	const decls = "type Byte = u8\n\nenum Color: u8 {\n    Red\n    Green\n}\n\nNext(): int {\n    return 300\n}\n\n"
	for _, c := range []struct{ from, to, arg string }{
		{"int", "i8", "x"}, {"u16", "i8", "x"}, {"i64", "u32", "x + 1"}, {"u64", "i64", "x"}, {"i32", "u64", "-x"},
		{"f64", "f32", "x * 2.0"}, {"f64", "u8", "x"}, {"int", "f32", "x"}, {"char", "u8", "x"}, {"u32", "char", "x"},
		{"u8", "Color", "x"}, {"int", "Byte", "x"}, {"int", "u8", "Next()"}, {"int", "u8", "(x + 1)"}, {"[]int", "u8", "x[0]"},
	} {
		src := decls + "F(x: " + c.from + "): " + c.to + " {\n    return " + c.to + "(" + c.arg + ")\n}\n"
		d := oneDiag(t, src, diag.E0303)
		calls := quoted(strings.Join(d.Alternatives, "\n"), "Cast[", "Trunc[")
		if len(calls) == 0 || !strings.HasSuffix(calls[0], "]("+c.arg+")") {
			t.Errorf("%+v: calls %q", c, calls)
		}
		for _, call := range calls {
			mustCheck(t, over(src, d, call))
		}
	}
}

// TestStrIndexChoices: an index on a `str` quotes the base and the index it
// was written with, adapts an index of another integer type, and every
// quoted call compiles.
func TestStrIndexChoices(t *testing.T) {
	t.Parallel()
	const decls = "struct Tok {\n    text: str\n}\n\nName(): str {\n    return \"name\"\n}\n\n"
	for _, c := range []struct{ index, call string }{
		{"word[i]", "word.Byte(i)"},
		{"word[0]", "word.Byte(0)"},
		{"word[i + 1]", "word.Byte(i + 1)"},
		{"word[b]", "word.Byte(int(b))"},
		{"word[w]", "word.Byte(Cast[int](w))"},
		{"\"abc\"[1]", "\"abc\".Byte(1)"},
		{"tok.text[i]", "tok.text.Byte(i)"},
		{"tok.text[1..][i]", ""},
		{"Name()[i]", "Name().Byte(i)"},
		{"word[i * 1000000 + i * 2000000 + i * 3000000 + 1]", "word.Byte(i)"},
	} {
		src := decls + "F(word: str, tok: &Tok, i: int, b: u8, w: u64): u8 {\n    return " + c.index + "\n}\n"
		d := oneDiag(t, src, diag.E0308)
		all := strings.Join(d.Alternatives, "\n")
		if strings.Contains(all, "Len") || len(d.Alternatives) != 2 || len(d.Fixes) != 0 {
			t.Errorf("%s: alternatives %q, fixes %+v", c.index, d.Alternatives, d.Fixes)
		}
		if c.call == "" {
			if strings.Contains(all, "...") || !strings.Contains(all, "`.Byte(i)`") {
				t.Errorf("%s: alternatives %q", c.index, d.Alternatives)
			}
			continue
		}
		if !strings.Contains(all, "`"+c.call+"`") {
			t.Errorf("%s: alternatives %q do not quote %s", c.index, d.Alternatives, c.call)
			continue
		}
		mustCheck(t, over(src, d, c.call))
		base := c.index[:strings.LastIndexByte(c.index, '[')]
		if !strings.Contains(all, "`"+base+".Scalars()`") || !strings.Contains(all, "`"+base+".AsBytes()`") {
			t.Errorf("%s: alternatives %q", c.index, d.Alternatives)
		}
		mustCheck(t, over(src, d, base+".AsBytes()[0]"))
		mustCheck(t, decls+"F(word: str, tok: &Tok): int {\n    var n := word.Len() + tok.text.Len()\n    for _ in "+base+".Scalars() {\n        n += 1\n    }\n    return n\n}\n")
	}
}

// TestByteAccessBounds: what the suggested calls read. Byte counts bytes: a
// hex digit, both bytes of a two-byte character, and nothing at the end of
// the text or in an empty one, where it panics. Scalars counts characters.
func TestByteAccessBounds(t *testing.T) {
	t.Parallel()
	const count = "Count(s: str): int {\n    var n := 0\n    for _ in s.Scalars() {\n        n += 1\n    }\n    return n\n}\n\n"
	mustCheck(t, count+"Run(): int {\n    Assert(\"aF\".Byte(1) == b'F')\n    Assert(\"\u00e9x\".Byte(0) == 0xC3)\n    Assert(\"\u00e9x\".Byte(1) == 0xA9)\n    Assert(\"\u00e9x\".AsBytes().Len() == 3)\n    Assert(Count(\"\u00e9x\") == 2)\n    Assert(Count(\"\") == 0)\n    return 0\n}\n\nconst Ran: int = Run()\n")
	for _, bad := range []string{`"".Byte(0)`, `"aF".Byte(2)`, "\"\u00e9x\".Byte(3)", `"aF".Byte(-1)`} {
		if r := checkText(t, "const B: u8 = "+bad+"\n"); !slices.Equal(codes(r), []string{"E0901"}) {
			t.Errorf("%s: want E0901:\n%s", bad, diagLines(r))
		}
	}
}

// TestConflictNextStep: a conflict with a named holder says what the holder
// reaches, and offers a copy only where a copy is free of the loan. The use
// that keeps the holder live is given although a `try` puts it in a later
// block.
func TestConflictNextStep(t *testing.T) {
	t.Parallel()
	const boxed = "plain view struct Boxed {\n    p: &int\n}\n\nSet(n: mut int) {\n    *n = 1\n}\n\n"
	for _, c := range []struct {
		name, src string
		code      diag.Code
		live, alt string
		fixed     string // the program with the copy made, "" for none
	}{
		{"reference across growth", "F(xs: mut List[int]): OutOfMemory!int {\n    held := &xs[0]\n    try xs.Push(8)\n    return *held\n}\n", diag.E0501, "4:5",
			"finish using `held`, which points into `*xs`, before this, or first copy the value out: `*held`",
			"F(xs: mut List[int]): OutOfMemory!int {\n    held := &xs[0]\n    copied := *held\n    try xs.Push(8)\n    return copied\n}\n"},
		{"slice across a write", "F(): u8 {\n    var a: [2]u8 = [7, 9]\n    s := a[..]\n    a[0] = 1\n    return s[1]\n}\n", diag.E0502, "5:12",
			"finish using `s`, which points into `a`, before this, or first copy the elements you need out of it",
			"F(): u8 {\n    var a: [2]u8 = [7, 9]\n    s := a[..]\n    copied := s[1]\n    a[0] = 1\n    return copied\n}\n"},
		{"record holding a reference", boxed + "F(): int {\n    var n := 7\n    v := Boxed(p: &n)\n    Set(mut n)\n    return *v.p\n}\n", diag.E0501, "13:5",
			"finish using `v`, which points into `n`, before this; a copy of it holds the same reference", ""},
		{"view of records holding references", boxed + "F(): int {\n    var n := 7\n    a := [Boxed(p: &n)]\n    s := a[..]\n    Set(mut n)\n    return *s[0].p\n}\n", diag.E0501, "14:13",
			"finish using `s`, which leads to `n`, before this; a copy of what it holds refers to `n` too", ""},
		{"exclusive holder", "F(): int {\n    var n := 7\n    r := mut n\n    x := n\n    *r = 2\n    return x\n}\n", diag.E0504, "",
			"finish using `r`, which borrows `n` exclusively, before this", ""},
	} {
		t.Run(c.name, func(t *testing.T) {
			t.Parallel()
			d := oneDiag(t, c.src, c.code)
			if !slices.Equal(d.Alternatives, []string{c.alt}) {
				t.Errorf("alternatives %q, want %q", d.Alternatives, c.alt)
			}
			if _, ok := d.FactValue("kept_live_by"); c.live != "" && !ok {
				t.Errorf("no kept_live_by: %+v", d.Facts)
			}
			r := checkText(t, c.src)
			if txt := r.Report.Text(r.Sources); !strings.Contains(txt, "main.mk:"+c.live) {
				t.Errorf("text does not give the use at %s:\n%s", c.live, txt)
			}
			if c.fixed != "" {
				mustCheck(t, c.fixed)
			}
		})
	}
}

// TestConflictTemporary: a conflict with a temporary names the expression
// that made it, keeps the holder fact, and gets no try line.
func TestConflictTemporary(t *testing.T) {
	t.Parallel()
	const decls = "Swap(a: mut int, b: mut int) {\n    x := *a\n    *a = *b\n    *b = x\n}\n\n"
	for _, c := range []struct {
		body, held string
		code       diag.Code
	}{
		{"F() {\n    var n := 7\n    Swap(mut n, mut n)\n}\n", "exclusive loan held by `mut n`", diag.E0501},
		{"F(a: &Arena) {\n    var xs := List[int].New(a)\n    xs.Sort(fn(p: &int, q: &int): bool { return xs.Len() > 1 && *p < *q })\n}\n", "exclusive loan held by a borrow of `xs`", diag.E0504},
	} {
		d := oneDiag(t, decls+c.body, c.code)
		if !strings.HasSuffix(d.Message, c.held) || factText(d, "holder") != "this temporary" || len(d.Alternatives) != 0 {
			t.Errorf("message %q, facts %+v, alternatives %q; want %q", d.Message, d.Facts, d.Alternatives, c.held)
		}
	}
}

// TestFlowClauseCost: the clause E0601 and E0604 offer says what a caller
// gives up for it, and a caller that does it anyway is rejected.
func TestFlowClauseCost(t *testing.T) {
	t.Parallel()
	pick := "export Pick(a: &int, b: &int): &int@ {\n    if *b > 0 {\n        return a\n    }\n    return a\n}\n"
	d := oneDiag(t, strings.Replace(pick, "@", "", 1), diag.E0601)
	if len(d.Fixes) != 1 || !strings.HasSuffix(d.Fixes[0].Why, "; a caller then cannot change what `a` refers to while the result is in use") {
		t.Errorf("E0601: %+v", d.Fixes)
	}
	if len(d.Fixes) == 1 && d.Fixes[0].Class == diag.Proven {
		t.Error("E0601: the clause of an exported function is proven, so mk fix would write it")
	}
	use := "\nUse(): int {\n    var x := 1\n    var y := 2\n    r := Pick(&x, &y)\n    @ = 3\n    return *r\n}\n"
	pick = strings.Replace(pick, "@", " from a", 1)
	mustCheck(t, pick+strings.Replace(use, "@", "y", 1))
	oneDiag(t, pick+strings.Replace(use, "@", "x", 1), diag.E0502)

	put := "export Put(dst: mut &int, x: &int@) {\n    *dst = x\n}\n"
	d = oneDiag(t, strings.Replace(put, "@", "", 1), diag.E0604)
	if len(d.Fixes) != 1 || !strings.HasSuffix(d.Fixes[0].Why, "; a caller then cannot change what `x` refers to while `dst` is in use") {
		t.Errorf("E0604: %+v", d.Fixes)
	}
	if len(d.Fixes) == 1 && d.Fixes[0].Class == diag.Proven {
		t.Error("E0604: the clause of an exported function is proven, so mk fix would write it")
	}
	use = "\nUse(): int {\n    var a := 1\n    var x := 2\n    var p := &a\n    Put(mut p, &x)\n    x = 3\n    return *p\n}\n"
	oneDiag(t, strings.Replace(put, "@", " into dst", 1)+use, diag.E0502)

	// A `mut` parameter cannot even be read, and `*x into p` is about what
	// the references inside x refer to.
	for _, c := range []struct {
		src, why, use string
		code          diag.Code
	}{
		{"export Pick(a: mut int, b: mut int): &int {\n    if *b > 0 {\n        return &*a\n    }\n    return &*a\n}\n",
			"; a caller then cannot use what `a` refers to while the result is in use",
			"\nUse(): int {\n    var x := 1\n    var y := 2\n    r := Pick(mut x, mut y)\n    z := x\n    return *r + z\n}\n", diag.E0504},
		{"export struct Hold {\n    export f: mut int\n}\n\nexport Put(h: mut Hold, x: mut int) {\n    h.f = x\n}\n",
			"; a caller then cannot use what `x` refers to while `h` is in use",
			"\nUse(): int {\n    var a := 1\n    var x := 2\n    var h := Hold(f: mut a)\n    Put(mut h, mut x)\n    z := x\n    *h.f = 4\n    return z\n}\n", diag.E0504},
		{"export Put(dst: mut &int, x: & &int) {\n    *dst = *x\n}\n",
			"; a caller then cannot change what the references in `x` refer to while `dst` is in use",
			"\nUse(): int {\n    var a := 1\n    var x := 2\n    var p := &a\n    q := &x\n    Put(mut p, &q)\n    x = 3\n    return *p\n}\n", diag.E0502},
	} {
		r, _ := verifiedCheck(t, c.src)
		if len(r.Report.Diags) == 0 || len(r.Report.Diags[0].Diag.Fixes) != 1 {
			t.Fatalf("%s", diagLines(r))
		}
		f := r.Report.Diags[0].Diag.Fixes[0]
		if !strings.HasSuffix(f.Why, c.why) {
			t.Errorf("reason %q, want %q", f.Why, c.why)
		}
		if c.use != "" {
			mustCheck(t, applyFix(c.src, f))
			oneDiag(t, applyFix(c.src, f)+c.use, c.code)
		}
	}
}
