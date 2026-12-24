// Why: a fix offered as "compiles" is applied on trust; one that leaves an
// error of its own in the function it edits breaks the word.
//
// What: TestCompilesHoldsInItem, TestCompilesSignatureCallers,
// TestCompilesPastDependency, TestCompilesEverySurface,
// TestCompilesPropertyCorpus, TestCompilesManyFixes and
// TestCompilesPastUnknownName.
//
// How: programs whose mistake has a one-token repair are given that repair as
// a compiles fix and verified; and every compiles fix that the check of the
// conformance units offers is applied alone and the result checked again.

package driver

import (
	"os"
	"path/filepath"
	"strings"
	"testing"

	"mk/internal/ast"
	"mk/internal/diag"
	"mk/internal/source"
	"mk/internal/syntax"
)

// offerSlice gives each E0301 of an array where a slice is expected the edit
// that writes `[..]` after it, in place of what the check itself suggests.
func offerSlice(res Result) {
	for _, e := range res.Report.Diags {
		if d := e.Diag; d.Code == diag.E0301 && strings.Contains(d.Message, "[]u8") {
			d.Fixes, d.Alternatives = nil, nil
			at := source.Span{File: d.At.File, Start: d.At.End, End: d.At.End}
			d.Fix(diag.Fix{Class: diag.Compiles, Edits: []diag.Edit{{Span: at, Text: "[..]"}}, Why: "view the array"})
		}
	}
}

const compilesEscape = `F(): []u8 {
    a: [4]u8 = [0; 4]
    x: []u8 = a
    return x
}
`

// TestCompilesHoldsInItem: a fix is compiles only when the function it edits
// has no error of any phase left that the report did not show there; else it
// is an alternative that names the next error. Errors of other functions,
// even of an earlier phase, change nothing.
func TestCompilesHoldsInItem(t *testing.T) {
	t.Parallel()
	const ends = "view the array (not checked to compile: recompiled, then E0603: "
	const good = "F(): u8 {\n    a: [4]u8 = [0; 4]\n    x: []u8 = a\n    return x[0]\n}\n"
	for _, c := range []struct {
		name, src string
		kept      bool
		alt       string
	}{
		{"view of a local returned", compilesEscape, false, ends},
		{"beside a type error elsewhere", compilesEscape + "\nG(): int {\n    return \"x\"\n}\n", false, ends},
		{"exclusive conflict", "Set(xs: mut []u8, ys: []u8) {\n    xs[0] = ys[0]\n}\n\nF() {\n    var a: [4]u8 = [0; 4]\n    x: []u8 = a\n    Set(mut a, x)\n}\n",
			false, "view the array (not checked to compile: recompiled, then E050"},
		{"beside an unused local elsewhere", compilesEscape + "\nG(): int {\n    z := 3\n    return 1\n}\n", false, ends},
		{"beside an unused import", "import std.time\n\n" + compilesEscape, false, ends},
		{"beside an unused local of its own", "F(): []u8 {\n    z := 3\n    a: [4]u8 = [0; 4]\n    x: []u8 = a\n    return x\n}\n", false, ends},
		{"in a fn literal", "Run(const f: fn(): int): int {\n    return f()\n}\n\nF(): int {\n    return Run(fn(): int {\n        a: [4]u8 = [0; 4]\n        var n := 1\n        r := &n\n        n = 2\n        x: []u8 = a\n        return *r + int(x[0])\n    })\n}\n",
			false, "view the array (not checked to compile: recompiled, then E050"},
		{"holds", good, true, ""},
		{"holds beside an unused local elsewhere", good + "\nG(): int {\n    z := 3\n    return 1\n}\n", true, ""},
		{"holds beside an unused import", "import std.time\n\n" + good, true, ""},
		{"after other fixes of its group", strings.Repeat(good, 3) + compilesEscape + "\nG(): int {\n    return \"x\"\n}\n", false, ends},
		{"with other fixes of its group", compilesEscape + strings.Repeat("\n"+good, 3) + "\nG(): int {\n    return \"x\"\n}\n", true, ""},
		{"type error elsewhere", good + "\nG(): int {\n    return \"x\"\n}\n", true, ""},
		{"borrow error elsewhere", good + "\nG(): &int {\n    n := 1\n    return &n\n}\n", true, ""},
		{"hidden borrow error beside it", "F(): &int {\n    n := 1\n    a: [4]u8 = [0; 4]\n    x: []u8 = a\n    _ = x\n    return &n\n}\n",
			false, "view the array (not checked to compile: recompiled, then E060"},
		{"another type error beside it", "F(): int {\n    a: [4]u8 = [0; 4]\n    x: []u8 = a\n    _ = x\n    return \"x\"\n}\n", true, ""},
	} {
		t.Run(c.name, func(t *testing.T) {
			src := c.src
			for i := 0; strings.Count(src, "\nF(") > 0; i++ { // each F a name of its own
				src = strings.Replace(src, "\nF(", "\nF"+itoaQ(i)+"(", 1)
			}
			r, _ := verifyWith(t, src, maxVerify, offerSlice)
			var d *diag.Diagnostic
			for _, e := range r.Report.Diags { // the last one is judged
				if e.Diag.Code == diag.E0301 && (len(e.Diag.Fixes) > 0 || strings.Contains(strings.Join(e.Diag.Alternatives, ""), "view the array")) {
					d = e.Diag
				}
			}
			if d == nil {
				t.Fatalf("the suggestion is gone:\n%s", diagLines(r))
			}
			if kept := len(d.Fixes) == 1; kept != c.kept {
				t.Errorf("kept %v, want %v: %q", kept, c.kept, d.Alternatives)
			}
			if !c.kept && !strings.Contains(strings.Join(d.Alternatives, "|"), c.alt) {
				t.Errorf("alternatives %q, want %q", d.Alternatives, c.alt)
			}
		})
	}
}

// TestCompilesSignatureCallers: a fix of a signature is compiles only when no
// caller gets an error of a later phase, also where an error elsewhere keeps
// that phase out of the report.
func TestCompilesSignatureCallers(t *testing.T) {
	t.Parallel()
	const view = "F(p: &[4]u8): int from p {\n    return p[..]\n}\n\n"
	const other = "\nG(): int {\n    return \"x\"\n}\n"
	for _, c := range []struct {
		name, src string
		kept      bool
	}{
		{"caller holds", view + "C(): int {\n    var a: [4]u8 = [0; 4]\n    x := F(&a)\n    _ = x\n    a[0] = 1\n    return int(a[0])\n}\n" + other, true},
		{"caller conflicts", view + "C(): int {\n    var a: [4]u8 = [0; 4]\n    x := F(&a)\n    a[0] = 1\n    _ = x\n    return int(a[0])\n}\n" + other, false},
	} {
		r, _ := verifyWith(t, c.src, maxVerify, func(res Result) {
			for _, e := range res.Report.Diags {
				if d := e.Diag; strings.Contains(d.Message, "found `[]u8`") {
					at := source.Span{File: d.At.File, Start: uint32(strings.Index(c.src, "int from")), End: uint32(strings.Index(c.src, " from"))}
					d.Fixes, d.Alternatives = nil, nil
					d.Fix(diag.Fix{Class: diag.Compiles, Edits: []diag.Edit{{Span: at, Text: "[]u8"}}, Why: "return the view"})
				}
			}
		})
		found := false
		for _, e := range r.Report.Diags {
			if d := e.Diag; strings.Contains(d.Message, "found `[]u8`") {
				found = true
				if kept := len(d.Fixes) == 1; kept != c.kept {
					t.Errorf("%s: kept %v, want %v: %q", c.name, kept, c.kept, d.Alternatives)
				}
			}
		}
		if !found {
			t.Errorf("%s: no mismatch:\n%s", c.name, diagLines(r))
		}
	}
}

// TestCompilesPastDependency: an error in a function of an imported module
// does not keep the edited function from being checked in full. One in what the
// module declares may change what its importers' functions mean, so nothing is
// promised about them, and the alternative says that this was not checked.
func TestCompilesPastDependency(t *testing.T) {
	t.Parallel()
	const keep = "Keep(xs: []u8): []u8 from xs {\n    return xs\n}\n\n"
	const escape = keep + "A(): []u8 {\n    page: [4]u8 = [1, 2, 3, 4]\n    return Keep(page)\n}\n"
	const good = keep + "A(): int {\n    page: [4]u8 = [1, 2, 3, 4]\n    return Keep(page).Len()\n}\n"
	const main = "import src.util\n\n%s\nexport Main(sys: &System) {\n    _ = A()\n    Assert(util.One() == 1)\n}\n"
	const inBody = "export One(): int {\n    return \"x\"\n}\n"
	const inType = "export One(): int {\n    return 1\n}\n\nexport struct Loop {\n    next: Loop\n}\n"
	for _, c := range []struct{ name, main, util, alt string }{
		{"escape, error in a body", escape, inBody, "(not checked to compile: recompiled, then E0603: "},
		{"holds, error in a body", good, inBody, ""},
		{"holds, unused local", good, "export One(): int {\n    z := 3\n    return 1\n}\n", ""},
		{"escape, error in another function", escape + "\nG(): int {\n    return \"x\"\n}\n", inBody, "(not checked to compile: recompiled, then E0603: "},
		{"holds, error in another function", good + "\nG(): int {\n    return \"x\"\n}\n", "export One(): int {\n    return 1\n}\n", ""},
		{"escape, error in a type", escape, inType, "(not checked to compile: "},
		{"unknown, error in a type", good, inType, "(not checked to compile: recompiled, but the borrow check did not reach the function"},
	} {
		dir := writeTree(t, map[string]string{"pkg.mk": fixBecomeManifest, "src/main.mk": strings.Replace(main, "%s", c.main, 1), "src/util/util.mk": c.util})
		cache := t.TempDir() // the second check finds what the first one stored
		session := func() *Session {
			s, err := NewSession(Config{Root: dir, CacheDir: cache, LazyStd: true})
			if err != nil {
				t.Fatal(err)
			}
			return s
		}
		checked, err := session().CheckVerified()
		if err != nil {
			t.Fatal(err)
		}
		warm, err := session().CheckVerified()
		if err != nil {
			t.Fatal(err)
		}
		fixed, err := session().Fix(FixOptions{DryRun: true})
		if err != nil {
			t.Fatal(err)
		}
		for i, r := range []Result{checked, warm, fixed.Final} {
			found := false
			for _, e := range r.Report.Diags {
				if e.Diag.Code != diag.E0301 || !strings.Contains(e.Diag.Message, "[]u8") {
					continue
				}
				found = true
				if kept := len(e.Diag.Fixes) == 1; kept != (c.alt == "") || !kept && !strings.Contains(strings.Join(e.Diag.Alternatives, "|"), c.alt) {
					t.Errorf("%s, surface %d: kept %v, alternatives %q, want %q", c.name, i, kept, e.Diag.Alternatives, c.alt)
				}
			}
			if !found {
				t.Errorf("%s, surface %d: the error is gone:\n%s", c.name, i, diagLines(r))
			}
		}
	}
}

// TestCompilesEverySurface: mk check, its JSON and mk fix --dry-run show the
// same class for one fix: `try` clears F's type error, and the borrow phase
// then reports the reference to its local.
func TestCompilesEverySurface(t *testing.T) {
	t.Parallel()
	src := "error Bad\n\nMay(x: int): Bad!int {\n    if x < 0 {\n        fail Bad\n    }\n    return x\n}\n\nF(x: int): Bad!&int {\n    v := May(x)\n    n := v + 1\n    return &n\n}\n"
	r, file := verifiedCheck(t, src)
	texts := []string{r.Report.Text(r.Sources), string(r.ReportJSON())}
	s, err := NewSession(Config{Root: file, LazyStd: true})
	if err != nil {
		t.Fatal(err)
	}
	fixed, err := s.Fix(FixOptions{DryRun: true})
	if err != nil {
		t.Fatal(err)
	}
	texts = append(texts, fixed.Final.Report.Text(fixed.Final.Sources))
	for i, text := range texts {
		if !strings.Contains(text, "(not checked to compile: recompiled, then E060") || strings.Contains(text, "fix (compiles)") || strings.Contains(text, `"compiles"`) {
			t.Errorf("surface %d:\n%s", i, text)
		}
	}
}

// TestCompilesPropertyCorpus: every compiles fix offered over the conformance
// units, applied alone, leaves no error in the items it edits that the report
// did not show there, whatever stands elsewhere.
func TestCompilesPropertyCorpus(t *testing.T) {
	t.Parallel()
	var files []string
	err := filepath.WalkDir("../../tests/conformance", func(p string, d os.DirEntry, err error) error {
		if err == nil && !d.IsDir() && strings.HasSuffix(p, ".mk") {
			files = append(files, p)
		}
		return err
	})
	if err != nil {
		t.Fatal(err)
	}
	cache := t.TempDir()
	check := func(path string, ov *overlay, verify bool) (Result, bool) {
		s, err := NewSession(Config{Root: path, CacheDir: cache, LazyStd: true, ReadFile: ov.read, everyPhase: true, TestHooks: TestHooks{CheckPastNames: !verify}})
		if err != nil {
			return Result{}, false
		}
		if !verify {
			return s.Check(), true
		}
		r, err := s.CheckVerified()
		return r, err == nil
	}
	units, fixes := 0, 0
	least := 10
	if testing.Short() {
		// Every fifth file: the whole set takes a minute or more.
		var some []string
		for i := 0; i < len(files); i += 5 {
			some = append(some, files[i])
		}
		files, least = some, 3
	}
	for _, p := range files {
		src, err := os.ReadFile(p)
		if err != nil {
			t.Fatal(err)
		}
		if !strings.Contains(string(src), "reject") {
			continue
		}
		path := filepath.Join(t.TempDir(), "main.mk")
		if err := os.WriteFile(path, src, 0o644); err != nil {
			t.Fatal(err)
		}
		ov := &overlay{files: map[string]string{}, base: os.ReadFile}
		s, err := NewSession(Config{Root: path, CacheDir: cache, LazyStd: true, ReadFile: ov.read})
		if err != nil {
			continue
		}
		plain := s.Check() // most units offer no such fix, and this check can use the cache
		units++
		if !hasCompilesFix(plain) {
			continue
		}
		r, ok := check(path, ov, true)
		if !ok {
			t.Fatalf("%s: no verified check", p)
		}
		for _, e := range r.Report.Diags {
			for _, f := range e.Diag.Fixes {
				if f.Class != diag.Compiles {
					continue
				}
				fixes++
				if left := errorsLeft(t, path, r, e.Diag, f, check); left != "" {
					t.Errorf("%s: %s `%s` leaves %s", p, e.Diag.Code, f.Why, left)
				}
			}
		}
	}
	t.Logf("%d reject units, %d compiles fixes", units, fixes)
	if units < 100 || fixes < least {
		t.Errorf("the units exercise too little: %d units, %d fixes", units, fixes)
	}
}

// errorsLeft applies f and names the errors of the named function it edits
// that r did not report there, by code, or a body of it that was not
// checked in full. It finds the function by name, so it
// shares nothing with the verifier.
func errorsLeft(t *testing.T, path string, r Result, d *diag.Diagnostic, f diag.Fix, check func(string, *overlay, bool) (Result, bool)) string {
	t.Helper()
	edited := map[string]bool{}
	before := r.Sources.File(d.At.File).Text
	for _, e := range append([]diag.Edit{{Span: d.At}}, f.Edits...) {
		edited[itemNameAt(before, e.Span.Start)] = true
	}
	had := map[string]int{}
	for _, e := range r.Report.Diags {
		if e.Diag != d {
			had[itemNameAt(before, e.Diag.At.Start)+" "+e.Diag.Code.String()]++
		}
	}
	ov := &overlay{files: map[string]string{path: before}, base: os.ReadFile}
	ov.apply([]fixCand{{path: path, edits: f.Edits}})
	after, ok := check(path, ov, false)
	if !ok {
		return "no session"
	}
	seen := map[string]bool{}
	for _, x := range after.found {
		file := after.Sources.File(x.At.File)
		if file == nil || file.Path != r.Sources.File(d.At.File).Path || seen[x.Code.String()+x.Message+posText(after, x.At)] {
			continue
		}
		seen[x.Code.String()+x.Message+posText(after, x.At)] = true
		name := itemNameAt(ov.files[path], x.At.Start)
		if key := name + " " + x.Code.String(); edited[name] && had[key] == 0 {
			return x.Code.String() + ": " + x.Message
		} else if edited[name] {
			had[key]--
		}
	}
	if strings.Contains(f.Why, "its borrows are not") {
		return "" // it says so
	}
	for _, m := range after.marks {
		file := after.Sources.File(m.at.File)
		if file != nil && file.Path == r.Sources.File(d.At.File).Path && !m.done && edited[itemNameAt(ov.files[path], m.at.Start)] {
			return "a body the borrow check did not reach"
		}
	}
	return ""
}

// itemNameAt is the number of the item at off, which no edit of a fix changes
// unless it adds one, with the text it starts with.
func itemNameAt(text string, off uint32) string {
	f := source.NewSourceMap().Add("x.mk", []byte(text))
	file, _ := syntax.ParseFile(f, source.NewInterner(), syntax.Options{AllowBodiless: true})
	for _, it := range file.Items {
		if sp := it.Span(); off >= sp.Start && off <= sp.End {
			if _, imp := it.(*ast.Import); imp {
				return "import"
			}
			head, _, _ := strings.Cut(text[sp.Start:sp.End], "(")
			return head
		}
	}
	return ""
}

// TestCompilesManyFixes: among a thousand fixes, the five that do not hold
// are found from the errors on the functions they edit, and every other one
// is offered, though an error hidden behind the first phase appears elsewhere.
func TestCompilesManyFixes(t *testing.T) {
	t.Parallel()
	const n, wrong = 1000, 5
	var b strings.Builder
	b.WriteString("Keep(xs: []u8): []u8 from xs {\n    return xs\n}\n")
	for i := range n {
		if i%(n/wrong) == 7 {
			b.WriteString("\nR" + itoaQ(i) + "(): []u8 {\n    a: [4]u8 = [0; 4]\n    x: []u8 = a\n    return Keep(x)\n}\n")
			continue
		}
		b.WriteString("\nR" + itoaQ(i) + "(): int {\n    a: [4]u8 = [0; 4]\n    x: []u8 = a\n    return Keep(x).Len()\n}\n")
	}
	r, rechecks := verifyWith(t, b.String(), maxVerify, offerSlice)
	kept, dropped := countCompiles(r), 0
	for _, e := range r.Report.Diags {
		if strings.Contains(strings.Join(e.Diag.Alternatives, "|"), "recompiled, then E0603: ") {
			dropped++
		}
	}
	if kept != n-wrong || dropped != wrong {
		t.Errorf("%d kept and %d refuted, want %d and %d", kept, dropped, n-wrong, wrong)
	}
	if rechecks > 1+wrong+1 {
		t.Errorf("%d rechecks", rechecks)
	}
	t.Logf("%d rechecks", rechecks)
}

// TestCompilesPastUnknownName: a fix in a report of unknown names is judged by
// what its own function comes to, borrows included, although the unknown name
// of another function would end the check before the types.
func TestCompilesPastUnknownName(t *testing.T) {
	t.Parallel()
	const src = "Keep(xs: []u8): []u8 from xs {\n    return xs\n}\n\n" +
		"A(): %s {\n    page: [4]u8 = [1, 2, 3, 4]\n    return Gone(page)\n}\n\n" +
		"B(): int {\n    return Missing()\n}\n"
	for _, c := range []struct{ name, result, text, alt string }{
		{"holds", "int", "Keep(page[..]).Len()", ""},
		{"escapes", "[]u8", "Keep(page[..])", "(not checked to compile: recompiled, then E0603: "},
		{"another type", "int", "Keep(page[..])", "(not checked to compile: recompiled, then E0301: "},
	} {
		text := strings.Replace(src, "%s", c.result, 1)
		r, _ := verifyWith(t, text, maxVerify, func(res Result) {
			d := res.Report.Diags[0].Diag
			at := strings.Index(text, "Gone(page)")
			d.Fixes, d.Alternatives = nil, nil
			d.Fix(diag.Fix{Class: diag.Compiles, Why: "call another", Edits: []diag.Edit{{Text: c.text,
				Span: source.Span{File: d.At.File, Start: uint32(at), End: uint32(at + len("Gone(page)"))}}}})
		})
		d := r.Report.Diags[0].Diag
		if kept := len(d.Fixes) == 1; r.Report.Phase != diag.PhaseNames || len(r.Report.Diags) != 2 || kept != (c.alt == "") ||
			!kept && !strings.Contains(d.Alternatives[0], c.alt) {
			t.Errorf("%s: kept %v, %q:\n%s", c.name, kept, d.Alternatives, diagLines(r))
		}
	}
}
