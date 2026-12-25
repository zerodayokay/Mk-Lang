// Why: mk fix --canonical rewrites code into the canonical style, so each
// rewrite must keep the program's meaning, converge, and agree with mk fmt.
// What: tests of the value-arm, for-in and else-default rounds, std as the
// subject (mk fix --canonical --std=<module>), error formatting, kept
// comments, and TestCanonicalIdempotentOnTree over every clean example,
// program and package in the repository.
// How: runs the rounds on sample sources, recompiles each rewrite, and runs
// mk fix twice to check the second run changes nothing.

package driver

import (
	"io/fs"
	"os"
	"path"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"testing"

	"mk/internal/format"
)

// canonicalFix runs mk fix --canonical on src as one file and returns the
// rewritten text and the rounds; a second run must change nothing and the
// text must be a fixed point of mk fmt.
func canonicalFix(t *testing.T, src string) (string, []FixRound) {
	t.Helper()
	file := filepath.Join(t.TempDir(), "main.mk")
	if err := os.WriteFile(file, []byte(src), 0o644); err != nil {
		t.Fatal(err)
	}
	run := func() *FixResult {
		s, err := NewSession(Config{Root: file})
		if err != nil {
			t.Fatal(err)
		}
		res, err := s.Fix(FixOptions{Canonical: true})
		if err != nil || res.Stopped != "clean" || len(res.Final.Report.Diags) != 0 {
			t.Fatalf("mk fix --canonical: %v %q", err, res.Stopped)
		}
		return res
	}
	res := run()
	got, _ := os.ReadFile(file)
	if again := run(); len(again.Rounds) != 0 {
		t.Errorf("second run rewrote again: %+v\n%s", again.Rounds, got)
	}
	if out, err := format.Source("main.mk", got); err != nil || string(out) != string(got) {
		t.Errorf("not a fixed point of mk fmt (%v):\n%s", err, got)
	}
	return string(got), res.Rounds
}

// laidOut is src as mk fmt writes it, for a test of what a round leaves as it
// is: formatting is then no round of its own.
func laidOut(t *testing.T, src string) string {
	t.Helper()
	out, err := format.Source("main.mk", []byte(src))
	if err != nil {
		t.Fatal(err)
	}
	return string(out)
}

func wantLines(t *testing.T, got string, want ...string) {
	t.Helper()
	for _, w := range want {
		if !strings.Contains(got, w) {
			t.Errorf("missing %q in\n%s", w, got)
		}
	}
}

func TestCanonicalValueArm(t *testing.T) {
	t.Parallel()
	src := `enum Shape {
    Circle(r: f64)
    Rect(w: f64, h: f64)
    Empty
}

Name(s: Shape): str {
    var kind: str
    match s {
        .Circle {
            kind = "circle"
        }
        .Rect(w, h) {
            _ = w + h
            kind = "rect"
        }
        .Empty {
            return "nothing"
        }
    }
    return kind
}

Sign(n: int): i8 {
    var v: i8
    if n < 0 {
        v = -1
    } else if n == 0 {
        v = 0
    } else {
        v = 1
    }
    return v
}

Later(n: int): i8 {
    var v: i8
    if n < 0 {
        v = -1
    } else {
        v = 1
    }
    v += 1
    return v
}

Kept(n: int): int {
    var v: int
    if n < 0 {
        v = 1
    }
    v = 2
    var w: int
    if n < 0 {
        w = 1
    } else {
        w = 2
        w = w + 2
    }
    return v + w
}
`
	got, rounds := canonicalFix(t, src)
	if len(rounds) != 1 || rounds[0].Phase != "value-arm" || len(rounds[0].Applied) != 2 {
		t.Fatalf("rounds %+v\n%s", rounds, got)
	}
	wantLines(t, got,
		"    kind: str = match s {\n        .Circle {\n            \"circle\"\n        }\n",
		"            _ = w + h\n            \"rect\"\n",
		"    v: i8 = if n < 0 {\n        -1\n    } else if n == 0 {\n        0\n    } else {\n        1\n    }\n    return v\n",
		// assigned after the construct ("nothing else assigns it"): left
		"    var v: i8\n    if n < 0 {\n        v = -1\n    } else {\n        v = 1\n    }\n    v += 1\n",
		// no else: left; w read in an arm: left
		"    var v: int\n    if n < 0 {\n        v = 1\n    }\n",
		"        w = w + 2\n")
}

func TestCanonicalForIn(t *testing.T) {
	t.Parallel()
	src := `struct Count {
    n: int
}

Count.Next(mut self): ?int {
    if self.n == 0 {
        return none
    }
    self.n -= 1
    return some(self.n)
}

Sum(k: int): int {
    var total := 0
    var it := Count(n: k)
    for x := it.Next() {
        total += x
    }
    var it2 := Count(n: k)
    for x := it2.Next() {
        total += x
    }
    _ = it2.Next()
    return total
}
`
	got, rounds := canonicalFix(t, laidOut(t, src))
	if len(rounds) != 1 || rounds[0].Phase != "for-in" || len(rounds[0].Applied) != 1 {
		t.Fatalf("rounds %+v\n%s", rounds, got)
	}
	wantLines(t, got, "    var total := 0\n    for x in Count(n: k) {\n        total += x\n    }\n    var it2 := Count(n: k)\n    for x := it2.Next() {\n")
}

// TestCanonicalElseDefaultOperand: an Or that is an operand or an argument's
// part is parenthesised; a return's is not. The rewrite is E0207's proven
// fix, applied by mk fix's ordinary rounds.
func TestCanonicalElseDefaultOperand(t *testing.T) {
	t.Parallel()
	src := `Find(xs: []int, k: int): ?int {
    for x in xs {
        if x == k {
            return some(x)
        }
    }
    return none
}

Pick(xs: []int): int {
    Assert(Find(xs, 1).Or(-1) == -1)
    n := Find(xs, 2).Or(0) + 1
    return Find(xs, 3).Or(n)
}
`
	got, rounds := canonicalFix(t, src)
	applied := 0
	for _, r := range rounds {
		if r.Phase != layoutPhase {
			applied += len(r.Applied)
		}
	}
	if applied != 3 {
		t.Fatalf("rounds %+v\n%s", rounds, got)
	}
	wantLines(t, got, "    Assert((Find(xs, 1) else { -1 }) == -1)\n", "    n := (Find(xs, 2) else { 0 }) + 1\n", "    return Find(xs, 3) else { n }\n")
}

// TestCanonicalStdSubject: mk fix --canonical --std=std.hash rewrites std's own
// files under MK_STD, touches no other module, and a second run changes
// nothing.
func TestCanonicalStdSubject(t *testing.T) {
	t.Parallel()
	const hashFile = "Pickt12(o: ?int): int {\n    return o.Or(0)\n}\n"
	const textFile = "Pickt12(o: ?int): int {\n    return o else { 1 }\n}\n"
	dir := copyStd(t, map[string]string{"hash/t12.mk": hashFile, "text/t12.mk": textFile}, nil)
	cache := t.TempDir()
	run := func() *FixResult {
		s, err := NewSession(Config{StdTests: "std.hash", StdDir: dir, CacheDir: cache})
		if err != nil {
			t.Fatal(err)
		}
		res, err := s.Fix(FixOptions{Canonical: true})
		if err != nil || res.Stopped != "clean" {
			t.Fatalf("mk fix --canonical --std=std.hash: %v %q", err, res.Stopped)
		}
		return res
	}
	// Warm the cache first: the subject must load whole even when every
	// std module is a module-cache hit (release.go loadsWhole).
	warm, err := NewSession(Config{StdTests: "std.hash", StdDir: dir, CacheDir: cache})
	if err != nil {
		t.Fatal(err)
	}
	if r := warm.Check(); len(r.Report.Diags) != 1 {
		t.Fatalf("std copy: want the one E0207 of hash/t12.mk:\n%s", diagLines(r))
	}
	res := run()
	sawT12 := false
	for _, f := range res.Files {
		if !strings.Contains(filepath.ToSlash(f), "/hash/") {
			t.Fatalf("edited file outside std.hash: %v (rounds %+v)", res.Files, res.Rounds)
		}
		if filepath.Base(f) == "t12.mk" {
			sawT12 = true
		}
	}
	if !sawT12 {
		t.Fatalf("missing hash/t12.mk in files %v rounds %+v", res.Files, res.Rounds)
	}
	got, _ := os.ReadFile(filepath.Join(dir, "hash", "t12.mk"))
	if !strings.Contains(string(got), "return o else { 0 }\n") {
		t.Errorf("std/hash/t12.mk:\n%s", got)
	}
	if other, _ := os.ReadFile(filepath.Join(dir, "text", "t12.mk")); string(other) != textFile {
		t.Errorf("std/text/t12.mk changed:\n%s", other)
	}
	if again := run(); len(again.Rounds) != 0 {
		t.Errorf("second run: %+v", again.Rounds)
	}
	// The embedded std is never the subject.
	s, err := NewSession(Config{StdTests: "std.hash", CacheDir: cache})
	if err != nil {
		t.Fatal(err)
	}
	if _, err := s.Fix(FixOptions{Canonical: true}); err == nil {
		t.Errorf("mk fix --std without MK_STD: no usage error")
	}
}

func TestCanonicalErrorFormat(t *testing.T) {
	t.Parallel()
	src := `error NotFound(id: i64, code: u8)
error Denied

Show(w: mut Writer, e: NotFound | Denied): WriteError!void {
    match e {
        NotFound(code, id) {
            try Print(w, "error: NotFound(id: {id}, code: {code})\n", (id, code))
        }
        Denied {
            try Print(w, "error: Denied\n")
        }
    }
}

Other(w: mut Writer, e: NotFound | Denied): WriteError!void {
    match e {
        NotFound(id, code) {
            try Print(w, "missing {code}\n", (code))
            _ = id
        }
        Denied {
            try Print(w, "error: Denied\n")
        }
    }
}
`
	got, rounds := canonicalFix(t, src)
	if len(rounds) != 2 || rounds[0].Phase != "error-format" || len(rounds[0].Applied) != 1 || rounds[1].Phase != "hole-name" {
		t.Fatalf("rounds %+v\n%s", rounds, got)
	}
	wantLines(t, got, "    try Print(w, \"error: {e}\\n\")\n}\n", "            try Print(w, \"missing {code}\\n\")\n")
	// The arms may name their bindings in the holes already.
	got2, rounds := canonicalFix(t, strings.Replace(src, ", (id, code))", ")", 1))
	if got2 != got || len(rounds) == 0 || rounds[0].Phase != "error-format" {
		t.Errorf("without records: %+v\n%s", rounds, got2)
	}
}

// TestCanonicalErrorFormatOther: a callee that may print the text as it stands
// keeps its match, whatever its shape.
func TestCanonicalErrorFormatOther(t *testing.T) {
	t.Parallel()
	src := `error Gone
error Lost(at: int)

// Sends a template and its values.
Track[A: Plain](w: mut Writer, template: str, values: A): WriteError!void {
    _ = values
    try w.Str(template)
}

Raw[A: Fields[Format] + Plain](w: mut Writer, const f: str, args: A): WriteError!void {
    try w.Str(f)
    try Print(w, f, args)
}

A(w: mut Writer, e: Gone | Lost): WriteError!void {
    match e {
        Gone { try Track(w, "failed: Gone", ()) }
        Lost(at) { try Track(w, "failed: Lost(at: {at})", (at)) }
    }
}

B(w: mut Writer, e: Gone | Lost): WriteError!void {
    match e {
        Gone { try Raw(w, "failed: Gone") }
        Lost(at) { try Raw(w, "failed: Lost(at: {at})") }
    }
}
`
	got, rounds := canonicalFix(t, src)
	for _, r := range rounds {
		if r.Phase == "error-format" {
			t.Errorf("error-format ran: %+v\n%s", r, got)
		}
	}
	wantLines(t, got, "        Gone { try Track(", "        Gone { try Raw(")
}

// TestCanonicalErrorFormatHidden: a call that names the arm's binding beside its
// text stays, since outside the arm the name is the import's.
func TestCanonicalErrorFormatHidden(t *testing.T) {
	t.Parallel()
	src := `import std.math

struct Pos {
    n: int
}

Pos.Abs(&self, x: f64): f64 { return x + 1.0 }

impl Format for Pos {
    Format(&self, w: mut Writer): WriteError!void {
        try Print(w, "{self.n}")
    }
}

error Lost(math: Pos)

Out[A: Fields[Format] + Plain](w: mut Writer, n: f64, const f: str, args: A): WriteError!void {
    try Print(w, "{n}: ", (n))
    try Print(w, f, args)
}

Size(x: f64): f64 { return math.Abs(x) }

A(w: mut Writer, e: Lost): WriteError!void {
    match e {
        Lost(math) { try Out(w, math.Abs(7.0), "failed: Lost(math: {math})\n", (math)) }
    }
}

B(w: mut Writer, e: Lost): WriteError!void {
    match e {
        Lost(math) { try Out(w, 7.0, "failed: Lost(math: {math})\n", (math)) }
    }
}
`
	got, _ := canonicalFix(t, src)
	wantLines(t, got, `        Lost(math) { try Out(w, math.Abs(7.0), `, `    try Out(w, 7.0, "failed: {e}\n")`)
}

// TestCanonicalForInReferred: an iterator reached through a reference is moved
// on by the loop, which for in over the reference would do to a copy.
func TestCanonicalForInReferred(t *testing.T) {
	t.Parallel()
	src := `struct Count {
    n: int
}

Count.Next(mut self): ?int {
    if self.n >= 4 { return none }
    self.n += 1
    return some(self.n)
}

struct Hold {
    c: Count
}

Hold.Cur(mut self): mut Count from self {
    return mut self.c
}

Hold.Start(&self): Count {
    return Count(n: self.c.n)
}

A(h: mut Hold): int {
    var it := h.Cur()
    for e := it.Next() {
        if e == 2 { break }
    }
    return h.c.n
}

B(h: &Hold): int {
    var sum := 0
    var it := h.Start()
    for e := it.Next() {
        sum += e
    }
    return sum
}
`
	got, _ := canonicalFix(t, src)
	wantLines(t, got, "    var it := h.Cur()\n    for e := it.Next() {\n", "    for e in h.Start() {\n")
}

// TestCanonicalIdempotentOnTree runs over the documentation's example blocks,
// tests/programs and Dogfoods: on a copy of every `ok` block, every
// single-file program and every package (a directory with a pkg.mk, copied
// with its top directory so path deps resolve) that checks clean, mk fix
// --canonical runs, and a second run with the same cache changes nothing.
// A first run that rewrites is logged: the tree is meant to be a fixed
// point of the canonical style. A first run that stops clean with no round
// wrote nothing, so a second run would see the same text; it runs only
// under MK_SLOW=1 (the nightly gate sets it). std is covered by
// TestCanonicalIdempotentOnStd (the whole std, both targets) and
// TestCanonicalStdSubject (one module as the subject).
func TestCanonicalIdempotentOnTree(t *testing.T) {
	if testing.Short() {
		t.Skip("-short: every design block and program is checked and fixed")
	}
	t.Parallel()
	// A unit is one file's text, or a package: top (a directory of the
	// tree, copied whole) and rel (the package directory under it).
	type unit struct{ name, text, top, rel string }
	var units []unit
	for _, b := range designBlocks(t) {
		if b.verdict == "ok" {
			units = append(units, unit{name: b.name, text: b.text})
		}
	}
	pkgDirs := map[string]bool{}
	for _, root := range []string{"../../tests/programs", "../../Dogfoods"} {
		_ = filepath.WalkDir(root, func(p string, d fs.DirEntry, err error) error {
			if err == nil && !d.IsDir() && d.Name() == "pkg.mk" {
				pkgDirs[filepath.ToSlash(filepath.Dir(p))] = true
			}
			return nil
		})
	}
	inPkg := func(p string) bool {
		for d := path.Dir(filepath.ToSlash(p)); strings.HasPrefix(d, "../../"); d = path.Dir(d) {
			if pkgDirs[d] {
				return true
			}
		}
		return false
	}
	progs, _ := filepath.Glob("../../tests/programs/*.mk")
	more, _ := filepath.Glob("../../tests/programs/*/*.mk")
	for _, p := range append(progs, more...) {
		if inPkg(p) {
			continue
		}
		raw, err := os.ReadFile(p)
		if err != nil {
			t.Fatal(err)
		}
		units = append(units, unit{name: strings.TrimPrefix(filepath.ToSlash(p), "../../"), text: string(raw)})
	}
	for d := range pkgDirs {
		rel := strings.TrimPrefix(d, "../../")
		parts := strings.Split(rel, "/")
		top := "../../" + parts[0] + "/" + parts[1] // tests/programs/<dir> or Dogfoods/<name>
		if parts[0] == "tests" {
			top += "/" + parts[2]
		}
		inner, err := filepath.Rel(top, d)
		if err != nil {
			t.Fatal(err)
		}
		units = append(units, unit{name: rel, top: top, rel: inner})
	}
	slices.SortFunc(units, func(a, b unit) int { return strings.Compare(a.name, b.name) })
	// Pre-warm the shared cache once before fanning out across parallel subtests.
	warmFile := filepath.Join(t.TempDir(), "warm.mk")
	if err := os.WriteFile(warmFile, []byte("export Main(sys: &System) {\n}\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if ws, err := NewSession(Config{Root: warmFile, LazyStd: true}); err == nil {
		_ = ws.Check()
	}
	var mu sync.Mutex
	checked, rewritten, pkgs := 0, 0, 0
	t.Run("units", func(t *testing.T) {
		for _, u := range units {
			t.Run(strings.NewReplacer("/", "_", "#", "_").Replace(u.name), func(t *testing.T) {
				t.Parallel()
				// place writes a fresh copy of the unit and returns its root.
				place := func() string {
					file := filepath.Join(t.TempDir(), "main.mk")
					if u.top != "" {
						tmp := t.TempDir()
						if err := copyTreeNoCache(u.top, tmp); err != nil {
							t.Fatal(err)
						}
						return filepath.Join(tmp, u.rel)
					}
					if err := os.WriteFile(file, []byte(u.text), 0o644); err != nil {
						t.Fatal(err)
					}
					return file
				}
				file := place()
				tryFix := func() (*FixResult, error) {
					s, err := NewSession(Config{Root: file})
					if err != nil {
						return nil, err
					}
					return s.Fix(FixOptions{Canonical: true})
				}
				fix := func() *FixResult {
					res, err := tryFix()
					if err != nil {
						t.Fatal(err)
					}
					return res
				}
				// The first fix starts with a check of the unit as it is.
				// When it stops clean with no round and no file, that
				// check was clean and nothing was written: the unit is
				// already a fixed point, and a second run would see the
				// same text, now with a warm cache (run under MK_SLOW=1).
				// Otherwise a fresh copy says whether the unit checks clean,
				// and a clean one is fixed a second time.
				first, err := tryFix() // an error is judged once the unit is known to check clean
				fixedPoint := err == nil && len(first.Rounds) == 0 && len(first.Files) == 0 && first.Stopped == "clean"
				if fixedPoint && os.Getenv("MK_SLOW") == "1" {
					if second := fix(); len(second.Rounds) != 0 || second.Stopped != "clean" {
						t.Errorf("%s: second run with a warm cache %q %+v", u.name, second.Stopped, second.Rounds)
					}
				}
				if !fixedPoint {
					s, serr := NewSession(Config{Root: place(), LazyStd: true})
					if serr != nil {
						t.Fatal(serr)
					}
					if r := s.Check(); len(r.Report.Diags) > 0 {
						if u.top != "" {
							t.Logf("package %s skipped: it does not check clean here: %s", u.name, r.Report.Diags[0].Diag.Message)
						}
						return // needs the test prelude, another module or a target: not a unit here
					}
					if err != nil {
						t.Fatal(err)
					}
					if len(first.Rounds) > 0 {
						t.Logf("%s is not a fixed point: %+v", u.name, first.Rounds)
					}
					second := fix()
					if len(second.Rounds) != 0 || second.Stopped != "clean" {
						t.Errorf("%s: second run %q %+v", u.name, second.Stopped, second.Rounds)
					}
				}
				mu.Lock()
				checked++
				if u.top != "" {
					pkgs++
				}
				if len(first.Rounds) > 0 {
					rewritten++
				}
				mu.Unlock()
			})
		}
	})
	t.Logf("%d units checked clean and fixed (%d packages), %d rewritten by the first run", checked, pkgs, rewritten)
	if pkgs < 2 {
		t.Errorf("only %d packages checked clean: the package walk lost its subject", pkgs)
	}
	if checked < 50 {
		t.Errorf("only %d units checked clean: the harness lost its subject", checked)
	}
}

// copyTreeNoCache copies the tree at src into dst, skipping every
// .mk-cache directory: a package's sources are the unit, and a dogfood's
// caches (Dogfoods/notes and its repro packages hold gigabytes) copied once
// per unit would fill the disk.
func copyTreeNoCache(src, dst string) error {
	return filepath.WalkDir(src, func(p string, d fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		rel, err := filepath.Rel(src, p)
		if err != nil {
			return err
		}
		to := filepath.Join(dst, rel)
		if d.IsDir() {
			if d.Name() == ".mk-cache" {
				return filepath.SkipDir
			}
			return os.MkdirAll(to, 0o755)
		}
		if !d.Type().IsRegular() {
			return nil
		}
		b, err := os.ReadFile(p)
		if err != nil {
			return err
		}
		return os.WriteFile(to, b, 0o644)
	})
}

// TestCanonicalOnlyThatLocal: the value-arm round rewrites a construct only
// when every arm assigns that one local; arms that also assign another
// outer local stay a statement, as the memory model's Late example does. A
// local declared inside an arm may be assigned there.
func TestCanonicalOnlyThatLocal(t *testing.T) {
	t.Parallel()
	src := `Late(c: bool): i32 {
    x: i32
    y: i32
    if c {
        x = 1
        y = 10
    } else {
        x = 2
        y = 20
    }
    return x + y
}

Inner(c: bool): int {
    x: int
    if c {
        var t := 1
        t += 1
        x = t
    } else {
        x = 2
    }
    return x
}
`
	got, rounds := canonicalFix(t, src)
	if len(rounds) != 1 || len(rounds[0].Applied) != 1 {
		t.Fatalf("rounds %+v\n%s", rounds, got)
	}
	wantLines(t, got, "    x: i32\n    y: i32\n    if c {\n        x = 1\n        y = 10\n", "    x: int = if c {\n        var t := 1\n        t += 1\n        t\n")
}

// TestCanonicalCommentsKept: a round never deletes a comment. A comment between
// the declaration and the construct (value-arm), between `var it` and the
// loop (for-in), or inside the match (error-format) leaves the code as
// written; for-in also leaves a place, which `for in` would iterate in
// place.
func TestCanonicalCommentsKept(t *testing.T) {
	t.Parallel()
	src := `error NotFound(id: i64)
error Denied

struct Count {
    n: int
}

Count.Next(mut self): ?int {
    if self.n == 0 {
        return none
    }
    self.n -= 1
    return some(self.n)
}

Pick(c: bool): int {
    x: int
    // chosen below
    if c {
        x = 1
    } else {
        x = 2
    }
    return x
}

Sum(k: int): int {
    var total := 0
    var it := Count(n: k)
    // counts down
    for x := it.Next() {
        total += x
    }
    var saved := Count(n: k)
    var it2 := saved
    for x := it2.Next() {
        total += x
    }
    _ = saved.Next()
    return total
}

Show(w: mut Writer, e: NotFound | Denied): WriteError!void {
    match e {
        NotFound(id) {
            // the id is the key
            try Print(w, "NotFound(id: {id})")
        }
        Denied {
            try Print(w, "Denied")
        }
    }
}
`
	src = laidOut(t, src)
	got, rounds := canonicalFix(t, src)
	if got != src {
		t.Errorf("rounds %+v rewrote:\n%s", rounds, got)
	}
}
