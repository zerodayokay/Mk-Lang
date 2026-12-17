// Why: each v0.14.0 canonical round rewrites code into a newer syntactic form,
// so every round needs positive tests, negative safety tests (soundness,
// comments, ambiguity, line-width preservation), and strict idempotence checks.
//
// What: TestCanonicalFieldShorthand, TestCanonicalElseJump,
// TestCanonicalReborrow, TestCanonicalForBind, TestCanonicalZeroInit, and
// TestCanonicalV014Composition.
//
// How: each test runs canonicalFix (which checks clean compile, runs mk fix
// --canonical twice to verify idempotence, and checks mk fmt fixed point) and
// asserts exact kept and untouched lines.

package driver

import (
	"os"
	"path/filepath"
	"testing"

	"mk/internal/diag"
	"mk/internal/format"
	"mk/internal/source"
)

func hasPhase(rounds []FixRound, phase string) bool {
	for _, r := range rounds {
		if r.Phase == phase && len(r.Applied) > 0 {
			return true
		}
	}
	return false
}

func TestCanonicalFieldShorthand(t *testing.T) {
	t.Parallel()
	src := `struct Point {
    x: int
    y: int
}

enum Shape {
    Rect(w: int, h: int)
    Dot
}

error BadInput(code: int, pos: int)

Make(
    x: int,
    y: int,
    w: int,
    h: int,
    code: int,
): BadInput!(p: Point, sh: Shape, rec: (x: int, y: int), one: (x: int)) {
    p := Point(x: x, y: y)
    p2 := Point(x: x, ..zero)
    p3 := Point(x: y, y: x)
    p4 := Point(
        x: // keep comment
        x,
        y: 1,
    )
    _ = (p2, p3, p4)
    sh := Shape.Rect(w: w, h: h)
    rec := (x: x, y: y)
    one := (x: x)
    if code != 0 {
        pos := 4
        fail BadInput(code: code, pos: pos)
    }
    return (p: p, sh: sh, rec: rec, one: one)
}

MakeFn(): Point {
    f := fn(x: int, a: int): Point {
        return Point(x: x, y: a)
    }
    return f(1, 2)
}
`
	got, rounds := canonicalFix(t, src)
	if !hasPhase(rounds, "field-shorthand") {
		t.Fatalf("expected field-shorthand round, got %+v\n%s", rounds, got)
	}
	wantLines(t, got,
		"    p := Point(x, y)\n",
		"    p2 := Point(x, ..zero)\n",
		// Different names untouched.
		"    p3 := Point(x: y, y: x)\n",
		// Comment between name and value untouched.
		"    p4 := Point(\n        x: // keep comment\n        x,\n        y: 1,\n    )\n",
		"    sh := Shape.Rect(w, h)\n",
		"    rec := (x, y)\n",
		"    one := (x)\n",
		// Inside fn literal: x is shorthand, y: a is kept.
		"        return Point(x, y: a)\n",
		"        fail BadInput(code, pos)\n",
		"    return (p, sh, rec, one)\n",
	)
}

func TestCanonicalElseJump(t *testing.T) {
	t.Parallel()
	src := `error FailA(code: int)
error FailB(code: int)

MayFail(ok: bool): FailA!int {
    if !ok {
        fail FailA(code: 1)
    }
    return 7
}

MayOpt(ok: bool): ?int {
    if !ok {
        return none
    }
    return some(9)
}

Wrap(e: FailA): FailB {
    return FailB(code: e.code)
}

Run(flag: bool): FailB!int {
    a := MayOpt(flag) else {
        return 0
    }
    b := MayFail(flag) else err {
        fail Wrap(err)
    }
    c := MayFail(flag) else {
        fail FailB(code: 2)
    }
    var sum := a + b + c
    outer: for i in 0..3 {
        x := MayOpt(i < 2) else {
            break outer
        }
        y := MayOpt(i > 0) else {
            continue outer
        }
        z := MayOpt(flag) else {
            // keep comment
            return 1
        }
        w := MayFail(flag) else err {
            _ = err
            return 2
        }
        v := MayOpt(flag) else { 42 }
        sum += x + y + z + w + v
    }
    // Over 100 columns if collapsed onto one line: keep braced so mk fmt stays fixed.
    very_long_result_variable := MayOpt(flag) else {
        return sum + 1000000000 + 2000000000 + 3000000000 + 4000000000
    }
    return sum + very_long_result_variable
}

VoidRun(flag: bool) {
    x := MayOpt(flag) else {
        return
    }
    _ = x
}
`
	got, rounds := canonicalFix(t, src)
	if !hasPhase(rounds, "else-jump") {
		t.Fatalf("expected else-jump round, got %+v\n%s", rounds, got)
	}
	wantLines(t, got,
		"    a := MayOpt(flag) else return 0\n",
		"    b := MayFail(flag) else err fail Wrap(err)\n",
		"    c := MayFail(flag) else fail FailB(code: 2)\n",
		"        x := MayOpt(i < 2) else break outer\n",
		"        y := MayOpt(i > 0) else continue outer\n",
		// Commented handler untouched.
		"        z := MayOpt(flag) else {\n            // keep comment\n            return 1\n        }\n",
		// Multi-statement handler untouched.
		"        w := MayFail(flag) else err {\n            _ = err\n            return 2\n        }\n",
		// Value fallback untouched.
		"        v := MayOpt(flag) else { 42 }\n",
		// Too long (>100 cols) untouched.
		"    very_long_result_variable := MayOpt(flag) else {\n        return sum + 1000000000 + 2000000000 + 3000000000 + 4000000000\n    }\n",
		// Bare return.
		"    x := MayOpt(flag) else return\n",
	)
}

func TestCanonicalReborrow(t *testing.T) {
	t.Parallel()
	src := `struct Box {
    v: int
}

Read(b: &Box): int {
    return b.v
}

Write(b: mut Box) {
    b.v += 1
}

Fill(xs: mut []u8) {
    if xs.Len() > 0 {
        xs[0] = 1
    }
}

Sum(xs: []u8): int {
    return xs.Len()
}

Swap[T](a: mut T, b: mut T) {
}

Inspect[T](r: &T): int {
    return 0
}

ReturnRef(p: mut Box): &Box from p {
    return &*p
}

ReturnMut(p: mut Box): mut Box from p {
    return mut *p
}

Use(st: mut Box, r: &Box, s: mut []u8, arr: mut [4]u8, a: mut int, b: mut int): int {
    Write(mut *st)
    n := Read(&*st) + Read(&*r)
    Fill(mut *s)
    Fill(mut *arr)
    m := Sum(&*arr)
    Swap[int](mut *a, mut *b)
    // Negative safety cases: MUST NOT be rewritten.
    tag := Inspect(&*st)
    Swap(mut *a, mut *b)
    inferred := &*st
    _ = (tag, inferred)
    return n + m
}
`
	got, rounds := canonicalFix(t, src)
	if !hasPhase(rounds, "reborrow") {
		t.Fatalf("expected reborrow round, got %+v\n%s", rounds, got)
	}
	wantLines(t, got,
		"    return &p\n",
		"    return mut p\n",
		"    Write(mut st)\n",
		"    n := Read(&st) + Read(&r)\n",
		"    Fill(mut s)\n",
		"    Fill(mut arr)\n",
		"    m := Sum(&arr)\n",
		"    Swap[int](mut a, mut b)\n",
		// Soundness: every open/inferred site stays untouched!
		"    tag := Inspect(&*st)\n",
		"    Swap(mut *a, mut *b)\n",
		"    inferred := &*st\n",
	)

	// Package with unsafe_modules: verify raw.Of(&*st) and raw pointer &*rawp stay untouched.
	t.Run("raw.Of and raw pointer untouched", func(t *testing.T) {
		t.Parallel()
		dir := t.TempDir()
		pkgMk := `const Package = pkg.Package(
    name: "reborrow_raw",
    bins: [pkg.Bin(name: "app", root: "src", subsystem: "console")],
    unsafe_modules: ["src"],
)
`
		mainMk := `import std.raw

struct Box {
    v: int
}

Read(b: &Box): int {
    return b.v
}

Check(st: mut Box, rawp: *Box): int {
    a := Read(&*st)
    addr := raw.Of(&*st)
    var b := 0
    unsafe "raw pointer read in test" {
        b = Read(&*rawp)
    }
    _ = addr
    return a + b
}

export Main(sys: &System) {
    _ = sys
}
`
		if err := os.WriteFile(filepath.Join(dir, "pkg.mk"), []byte(pkgMk), 0o644); err != nil {
			t.Fatal(err)
		}
		if err := os.MkdirAll(filepath.Join(dir, "src"), 0o755); err != nil {
			t.Fatal(err)
		}
		mainPath := filepath.Join(dir, "src", "main.mk")
		if err := os.WriteFile(mainPath, []byte(mainMk), 0o644); err != nil {
			t.Fatal(err)
		}
		run := func() *FixResult {
			s, err := NewSession(Config{Root: dir})
			if err != nil {
				t.Fatal(err)
			}
			res, err := s.Fix(FixOptions{Canonical: true})
			if err != nil || res.Stopped != "clean" || len(res.Final.Report.Diags) != 0 {
				t.Fatalf("mk fix --canonical: %v %q\n%s", err, res.Stopped, diagLines(res.Final))
			}
			return res
		}
		res := run()
		if !hasPhase(res.Rounds, "reborrow") {
			t.Fatalf("expected reborrow round, got %+v", res.Rounds)
		}
		rawGot, err := os.ReadFile(mainPath)
		if err != nil {
			t.Fatal(err)
		}
		gotStr := string(rawGot)
		wantLines(t, gotStr,
			"    a := Read(&st)\n",
			"    addr := raw.Of(&*st)\n",
			"        b = Read(&*rawp)\n",
		)
		if again := run(); len(again.Rounds) != 0 {
			t.Errorf("second run rewrote again: %+v\n%s", again.Rounds, gotStr)
		}
		if out, err := format.Source("main.mk", rawGot); err != nil || string(out) != gotStr {
			t.Errorf("not a fixed point of mk fmt (%v):\n%s", err, gotStr)
		}
	})
}

func TestCanonicalForBind(t *testing.T) {
	t.Parallel()
	src := `error Boom

NextOpt(n: mut int): ?int {
    if *n <= 0 {
        return none
    }
    *n -= 1
    return some(*n)
}

NextErr(n: mut int): Boom!int {
    if *n <= 0 {
        fail Boom
    }
    *n -= 1
    return *n
}

Loops(var n: int): int {
    var sum := 0
    for {
        x := NextOpt(mut n) else break
        sum += x
    }
    for {
        x := NextOpt(mut n) else {
            break
        }
        sum += x
    }
    outer: for {
        x := NextOpt(mut n) else break
        sum += x
        break outer
    }
    // Negative: fallible E!T must NOT become for x := NextErr(...)!
    for {
        x := NextErr(mut n) else break
        sum += x
    }
    // Negative: labeled break must NOT become for x := ...!
    top: for {
        for {
            x := NextOpt(mut n) else break top
            sum += x
        }
    }
    // Negative: var binding stays as written.
    for {
        var x := NextOpt(mut n) else break
        x += 1
        sum += x
    }
    // Negative: comment before bind stays as written.
    for {
        // pull next
        x := NextOpt(mut n) else break
        sum += x
    }
    // Negative: comment inside else block stays as written.
    for {
        x := NextOpt(mut n) else {
            // done
            break
        }
        sum += x
    }
    return sum
}
`
	got, rounds := canonicalFix(t, src)
	if !hasPhase(rounds, "for-bind") {
		t.Fatalf("expected for-bind round, got %+v\n%s", rounds, got)
	}
	wantLines(t, got,
		"    for x := NextOpt(mut n) {\n        sum += x\n    }\n    for x := NextOpt(mut n) {\n        sum += x\n    }\n    outer: for x := NextOpt(mut n) {\n",
		// Fallible E!T untouched.
		"    for {\n        x := NextErr(mut n) else break\n        sum += x\n    }\n",
		// Labeled break untouched.
		"    top: for {\n        for {\n            x := NextOpt(mut n) else break top\n",
		// var bind untouched.
		"    for {\n        var x := NextOpt(mut n) else break\n",
		// Comment before bind untouched.
		"    for {\n        // pull next\n        x := NextOpt(mut n) else break\n",
		// Comment inside else untouched.
		"    for {\n        x := NextOpt(mut n) else {\n            // done\n            break\n        }\n",
	)
}

func TestCanonicalZeroInit(t *testing.T) {
	t.Parallel()
	// Case 1: std.mem is also used by mem.Null(), so rewriting mem.Zeroed -> Zero keeps import std.mem used.
	src := `import std.mem

struct Pair {
    a: i32
    b: u64
}

Make(): Pair {
    _ = mem.Null()
    a := mem.Zeroed[Pair]()
    b: Pair = mem.Zeroed()
    f := mem.Zeroed[i32]
    _ = (b, f)
    return a
}
`
	got, rounds := canonicalFix(t, src)
	if !hasPhase(rounds, "zero-init") {
		t.Fatalf("expected zero-init round, got %+v\n%s", rounds, got)
	}
	wantLines(t, got,
		"    a := Zero[Pair]()\n",
		"    b: Pair = Zero()\n",
		// Function value (not called) untouched.
		"    f := mem.Zeroed[i32]\n",
	)

	// Case 2: std.mem is ONLY used by mem.Zeroed -> applyProven skips rather than breaking with E0208.
	onlyZeroed := `import std.mem

Make(): int {
    return mem.Zeroed[int]()
}
`
	got2, rounds2 := canonicalFix(t, onlyZeroed)
	if len(rounds2) != 0 || got2 != onlyZeroed {
		t.Fatalf("expected unused-import case skipped cleanly, got rounds %+v\n%s", rounds2, got2)
	}
}

func TestCanonicalV014Composition(t *testing.T) {
	t.Parallel()
	// for-bind feeds for-in in a single mk fix --canonical run (strictly idempotent on run 2).
	src := `struct Counter {
    n: int
}

Counter.Next(mut self): ?int {
    if self.n == 0 {
        return none
    }
    self.n -= 1
    return some(self.n)
}

Sum(n: int): int {
    var total := 0
    var it := Counter(n: n)
    for {
        x := it.Next() else {
            break
        }
        total += x
    }
    return total
}
`
	got, rounds := canonicalFix(t, src)
	if !hasPhase(rounds, "field-shorthand") || !hasPhase(rounds, "for-bind") || !hasPhase(rounds, "for-in") {
		t.Fatalf("expected field-shorthand + for-bind + for-in in one run, got %+v\n%s", rounds, got)
	}
	wantLines(t, got, "    var total := 0\n    for x in Counter(n) {\n        total += x\n    }\n")

	// else-jump feeds for-bind when collapsing a nested braced else makes the
	// optional expression single-line (as in std/http/h3/session.mk).
	nested := `error NetErr

Accept(n: mut int): NetErr!?int {
    if *n <= 0 {
        return none
    }
    *n -= 1
    return some(*n)
}

Drain(var n: int): NetErr!int {
    var total := 0
    for {
        x := (Accept(mut n) else e {
            fail e
        }) else {
            break
        }
        total += x
    }
    return total
}
`
	gotNested, roundsNested := canonicalFix(t, nested)
	if !hasPhase(roundsNested, "else-jump") || !hasPhase(roundsNested, "for-bind") {
		t.Fatalf("expected else-jump + for-bind in one run, got %+v\n%s", roundsNested, gotNested)
	}
	wantLines(t, gotNested, "    for x := (Accept(mut n) else e fail e) {\n        total += x\n    }\n")
}

func TestCanonicalV014AdversarialFixes(t *testing.T) {
	t.Parallel()

	// [H3] Named args in generic struct constructors, nested arg subtrees
	// (`some(&*a)`), and fn-typed generic params must not be half-rewritten.
	t.Run("reborrow named generic and constructor args", func(t *testing.T) {
		t.Parallel()
		src := `view struct Pair[T] {
    tag: int
    a: &T
    b: &T
}

WrapOpt[T](v: ?&T, w: ?&T) {
    _ = (v, w)
}

Apply[T](f: fn(&T): int, x: &T): int {
    return f(x)
}

ReadInt(p: &int): int {
    return *p
}

Run(a: mut int, b: mut int): int {
    p := Pair(b: &*b, tag: 1, a: &*a)
    WrapOpt(some(&*a), some(&*b))
    r := Apply(ReadInt, &*a)
    _ = p
    return r
}
`
		got, rounds := canonicalFix(t, src)
		if hasPhase(rounds, "reborrow") {
			t.Fatalf("expected inferred generic reborrow sites untouched, got rounds %+v\n%s", rounds, got)
		}
		wantLines(t, got,
			"    p := Pair(b: &*b, tag: 1, a: &*a)\n",
			"    WrapOpt(some(&*a), some(&*b))\n",
			"    r := Apply(ReadInt, &*a)\n",
		)
	})

	// [H4] Local variable shadowing `mem` must not fool zeroInits into thinking
	// `import std.mem` is still used and half-rewriting multiple `mem.Zeroed` calls.
	t.Run("zeroInit shadowed mem local", func(t *testing.T) {
		t.Parallel()
		src := `import std.mem

struct Holder {
    x: int
}

Read(mem: Holder): int {
    return mem.x
}

Make(): (a: Holder, b: Holder) {
    a := mem.Zeroed[Holder]()
    b := mem.Zeroed[Holder]()
    return (a, b)
}
`
		got, rounds := canonicalFix(t, src)
		if len(rounds) != 0 || got != src {
			t.Fatalf("expected shadowed mem.Zeroed calls skipped cleanly, got rounds %+v\n%s", rounds, got)
		}
	})

	// [M5] applyProven must not mutate caller's cands backing array when bisecting.
	t.Run("applyProven does not alias caller slice", func(t *testing.T) {
		t.Parallel()
		ov := &overlay{files: map[string]string{"a.mk": "0123456789"}}
		mkCand := func(start, end uint32, rep string) fixCand {
			return fixCand{
				path:  "a.mk",
				edits: []diag.Edit{{Span: source.Span{Start: start, End: end}, Text: rep}},
			}
		}
		cands := []fixCand{
			mkCand(0, 1, "A"),
			mkCand(2, 3, "B"), // fails
			mkCand(4, 5, "C"),
			mkCand(6, 7, "D"),
		}
		orig := append([]fixCand(nil), cands...)
		fullChecks, probeChecks := 0, 0
		checkFn := func() (Result, *Session, error) {
			fullChecks++
			if ov.files["a.mk"][2] == 'B' {
				return Result{Report: diag.Report{Diags: []diag.Emitted{{}}}}, nil, nil
			}
			return Result{}, nil, nil
		}
		probeFn := func() (Result, error) {
			probeChecks++
			if ov.files["a.mk"][2] == 'B' {
				return Result{Report: diag.Report{Diags: []diag.Emitted{{}}}}, nil
			}
			return Result{}, nil
		}
		kept, _, _, err := applyProven(cands, ov, checkFn, probeFn)
		if err != nil {
			t.Fatalf("applyProven: %v", err)
		}
		if len(kept) != 3 {
			t.Fatalf("kept = %d, want 3", len(kept))
		}
		if fullChecks != 2 || probeChecks == 0 {
			t.Errorf("checks = (full=%d, probe=%d), want full=2 and probe>0", fullChecks, probeChecks)
		}
		for i := range orig {
			if cands[i].edits[0].Text != orig[i].edits[0].Text {
				t.Errorf("caller cands[%d] mutated: got %q, want %q", i, cands[i].edits[0].Text, orig[i].edits[0].Text)
			}
		}
	})

	// [M6] `for{` without a space before `{` rewrites cleanly to `for x := opt {`.
	t.Run("forBind tight brace", func(t *testing.T) {
		t.Parallel()
		src := `NextOpt(n: mut int): ?int {
    if *n <= 0 {
        return none
    }
    *n -= 1
    return some(*n)
}

Run(var n: int): int {
    var sum := 0
    for{
        x := NextOpt(mut n) else break
        sum += x
    }
    return sum
}
`
		got, rounds := canonicalFix(t, src)
		if !hasPhase(rounds, "for-bind") {
			t.Fatalf("expected for-bind round, got %+v\n%s", rounds, got)
		}
		wantLines(t, got, "    for x := NextOpt(mut n) {\n        sum += x\n    }\n")
	})

	// [M7] String literals containing `//` (like `"https://..."`) must not be
	// mistaken for comments in hasCommentSpan or codeTail.
	t.Run("url string with double slash not treated as comment", func(t *testing.T) {
		t.Parallel()
		src := `error BadUrl(url: str)

Fetch(ok: bool): ?str {
    if !ok {
        return none
    }
    return some("https://example.com")
}

Run(ok: bool): BadUrl!str {
    u := Fetch(ok) else {
        fail BadUrl(url: "https://example.com")
    }
    return u
}
`
		got, rounds := canonicalFix(t, src)
		if !hasPhase(rounds, "else-jump") {
			t.Fatalf("expected else-jump round for URL string, got %+v\n%s", rounds, got)
		}
		wantLines(t, got, "    u := Fetch(ok) else fail BadUrl(url: \"https://example.com\")\n")
	})

	// Double-deref `mut **ps` (`ps: mut mut T`) rewrites one hop to `mut *ps`,
	// stays idempotent (never over-eliding to `mut ps`), and runs cleanly.
	t.Run("mut double deref reborrow one hop", func(t *testing.T) {
		t.Parallel()
		src := `Bump(x: mut int) {
    *x += 1
}

Forward(ps: mut mut int) {
    Bump(mut **ps)
}

export Main(sys: &System): WriteError!void {
    var v := 41
    var r := mut v
    Forward(mut r)
    try sys.Print("{v}\n", (v))
}
`
		got, rounds := canonicalFix(t, src)
		if !hasPhase(rounds, "reborrow") {
			t.Fatalf("expected reborrow round, got %+v\n%s", rounds, got)
		}
		wantLines(t, got, "    Bump(mut *ps)\n")
		// Second pass must be idempotent (single-hop rule).
		got2, rounds2 := canonicalFix(t, got)
		if len(rounds2) != 0 || got2 != got {
			t.Fatalf("second canonical pass not idempotent: rounds=%+v\n%s", rounds2, got2)
		}
	})

	// Fix keeps syntax only on the root package (pkgB), releasing front-end
	// state on dependency packages and allowing warm dependency cache hits.
	t.Run("fix keeps syntax on subject package only", func(t *testing.T) {
		t.Parallel()
		ws := writeTree(t, map[string]string{
			"dep/pkg.mk": manifest(map[string]string{"name": `"dep"`}),
			"dep/src/lib.mk": `export struct Pair {
    export x: int
    export y: int
}

export Sum(p: Pair): int {
    return p.x + p.y
}
`,
			"app/pkg.mk": `const Package = pkg.Package(
    name: "app",
    deps: [pkg.Dep(name: "dep", path: "../dep")],
)
`,
			"app/src/main.mk": `import dep.src

export Make(x: int, y: int): int {
    p := src.Pair(x: x, y: y)
    return src.Sum(p)
}
`,
		})
		cacheDir := t.TempDir()
		cfg := Config{
			Root:              filepath.Join(ws, "app"),
			StdDir:            fakeStd(t),
			CacheDir:          cacheDir,
			ReleaseFront:      true,
			keepSubjectSyntax: true,
		}
		// Warm the dependency cache once, then check with keepSubjectSyntax.
		s1, err := NewSession(cfg)
		if err != nil {
			t.Fatal(err)
		}
		if r := s1.Check(); len(r.Report.Diags) != 0 {
			t.Fatalf("warm check failed:\n%s", diagLines(r))
		}
		// Root package retained syntax; dependency package released it.
		for _, m := range s1.pkgB.mods {
			if m.info == nil {
				t.Errorf("subject module %s lost resolve.Info", m.path)
			}
		}
		for _, db := range s1.depBs {
			for _, m := range db.mods {
				if m.info != nil {
					t.Errorf("dependency module %s retained resolve.Info", m.path)
				}
			}
		}
		// Run mk fix --canonical end-to-end across the package with a dep.
		sf, err := NewSession(Config{Root: filepath.Join(ws, "app"), StdDir: fakeStd(t), CacheDir: cacheDir})
		if err != nil {
			t.Fatal(err)
		}
		fres, err := sf.Fix(FixOptions{Canonical: true})
		if err != nil || fres.Stopped != "clean" || len(fres.Final.Report.Diags) != 0 {
			t.Fatalf("Fix failed: err=%v stopped=%q\n%s", err, fres.Stopped, diagLines(fres.Final))
		}
		got := readFile(t, filepath.Join(ws, "app", "src", "main.mk"))
		wantLines(t, got, "    p := src.Pair(x, y)\n")
	})
}
