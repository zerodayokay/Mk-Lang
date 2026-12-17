// Why: Verifies the compiler-backed LSP driver APIs (SymbolAt, ImplementationsAt,
// ReferencesAt, CompletionsAtWithText, SignatureAtWithText, SemanticTokensForFile,
// StdModuleList, MaterializeAllStd) across v0.14 syntax, generics, impls,
// ?T/E!T members, records, field shorthand, ..zero, and stdlib.
//
// What: Unit tests exercising every new driver LSP API directly.
//
// How: Uses LazyStd: true sessions with temporary trees so tests are fast and
// independent of unrelated stdlib modules.

package driver

import (
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"mk/internal/types"
)

func v014Session(t *testing.T, files map[string]string) (*Session, Result) {
	t.Helper()
	dir := writeTree(t, files)
	s, err := NewSession(Config{
		Root:       dir,
		CacheDir:   t.TempDir(),
		KeepSyntax: true,
		LazyStd:    true,
	})
	if err != nil {
		t.Fatalf("NewSession: %v", err)
	}
	res := s.Check()
	if len(res.Report.Diags) != 0 {
		t.Fatalf("fixture failed to check:\n%s", res.Report.Text(res.Sources))
	}
	return s, res
}

func offIn(t *testing.T, res Result, path, anchor, what string) uint32 {
	t.Helper()
	f, ok := res.Sources.ByPath(path)
	if !ok {
		t.Fatalf("no file %q in SourceMap", path)
	}
	a := strings.Index(f.Text, anchor)
	if a < 0 {
		t.Fatalf("%s: no anchor %q", path, anchor)
	}
	i := strings.Index(f.Text[a:], what)
	if i < 0 {
		t.Fatalf("%s: no %q after %q", path, what, anchor)
	}
	return uint32(a + i)
}

func TestLSPV014StdCatalogAndMaterialize(t *testing.T) {
	t.Parallel()
	mods := StdModuleList()
	for _, want := range []string{"std.fs", "std.json", "std.math"} {
		if !slices.Contains(mods, want) {
			t.Errorf("StdModuleList lacks %q (got %d modules)", want, len(mods))
		}
	}
	for _, bad := range []string{"std.core", "std.rt", "std.sys"} {
		if slices.Contains(mods, bad) {
			t.Errorf("StdModuleList should exclude internal module %q", bad)
		}
	}
	dst := filepath.Join(t.TempDir(), "std-copy")
	if err := MaterializeAllStd(dst); err != nil {
		t.Fatalf("MaterializeAllStd: %v", err)
	}
	for _, rel := range []string{"core/core_str.mk", "json/parse.mk", "fs/fs.mk"} {
		p := filepath.Join(dst, filepath.FromSlash(rel))
		fi, err := os.Stat(p)
		if err != nil {
			t.Errorf("missing materialized %s: %v", rel, err)
			continue
		}
		if fi.Mode().Perm()&0o222 != 0 {
			t.Errorf("%s is writable (%v), want read-only", rel, fi.Mode())
		}
	}
	// Second call is an idempotent no-op.
	if err := MaterializeAllStd(dst); err != nil {
		t.Fatalf("second MaterializeAllStd: %v", err)
	}
}

func TestLSPV014SymbolAndImplementations(t *testing.T) {
	t.Parallel()
	longDoc := strings.Repeat("Documentation sentence explaining Point geometry in detail. ", 18) // > 1000 bytes
	src := `/// ` + longDoc + `
/// Second paragraph of Point docs.
export struct Point {
    export x: int
    export y: int
}

export struct Box[T] {
    export val: T
}

export interface Shape {
    Area(&self): int
}

impl Shape for Point {
    Area(&self): int {
        return self.x * self.y
    }
}

export enum Color {
    Red
    Rgb(r: u8, g: u8, b: u8)
}

export error BadInput(code: int)

Fallible(ok: bool): BadInput!Point {
    if !ok {
        fail BadInput(code: 42)
    }
    return Point(x: 3, y: 4)
}

UseShape[S: Shape](s: &S): int {
    return s.Area()
}

export Main(sys: &System) {
    var x := 10
    p := Point(x, ..zero)
    bx := Box[Point](val: p)
    v := bx.val
    var list := List[Point].New(sys.arena)
    list.Push(v).Must()
    _ = UseShape(&p)
    z := Zero[Point]()
    _ = z.x
    pt := Fallible(true) else e {
        _ = e.code
        return
    }
    Point(x: px, ..) := pt
    _ = px
}
`
	s, res := v014Session(t, map[string]string{
		"pkg.mk":  "const Package = pkg.Package(name: \"v14\", bins: [pkg.Bin(name: \"v14\", root: \".\")])\n",
		"main.mk": src,
	})

	// 1. Untruncated doc lines (>1000 bytes, no /// prefix) & Zero fact.
	hit, ok := s.SymbolAt("main.mk", offIn(t, res, "main.mk", "p := Point(", "Point"))
	if !ok {
		t.Fatal("SymbolAt Point: not found")
	}
	joined := strings.Join(hit.DocLines, "\n")
	if !strings.Contains(joined, "Second paragraph of Point docs.") || len(joined) < 900 || strings.Contains(joined, "///") {
		t.Errorf("Point DocLines truncated or raw: len=%d %q", len(joined), joined)
	}
	if !hit.ZeroValid || !strings.Contains(hit.Facts, "Zero") {
		t.Errorf("Point facts: ZeroValid=%v Facts=%q", hit.ZeroValid, hit.Facts)
	}

	// 2. Instantiated generic field `bx.val`: TypeText == "Point", TypeDeclPos -> struct Point.
	vhit, ok := s.SymbolAt("main.mk", offIn(t, res, "main.mk", "v := bx.val", "val"))
	if !ok || vhit.TypeText != "Point" || !vhit.TypeDeclPos.IsValid() || vhit.TypeDeclPos.Line != 3 {
		t.Errorf("bx.val hit: ok=%v TypeText=%q TypeDeclPos=%+v", ok, vhit.TypeText, vhit.TypeDeclPos)
	}

	// 3. Instantiated generic method `list.Push`: substituted `Point` parameter!
	phit, ok := s.SymbolAt("main.mk", offIn(t, res, "main.mk", "list.Push(v)", "Push"))
	if !ok || !strings.Contains(phit.SigText, "Point") {
		t.Errorf("list.Push hit: ok=%v SigText=%q", ok, phit.SigText)
	}

	// 4. `var` local mutability & field shorthand `Point(x, ..zero)`.
	shHit, ok := s.SymbolAt("main.mk", offIn(t, res, "main.mk", "Point(x, ..zero)", "x"))
	if !ok || !shHit.IsVar || !shHit.IsFieldShorthand || !shHit.FieldDeclPos.IsValid() || !shHit.LocalDeclPos.IsValid() {
		t.Errorf("shorthand x hit: ok=%v IsVar=%v Shorthand=%v FieldDecl=%+v LocalDecl=%+v",
			ok, shHit.IsVar, shHit.IsFieldShorthand, shHit.FieldDeclPos, shHit.LocalDeclPos)
	}

	// 5. `Zero[Point]()` builtin hit.
	zhit, ok := s.SymbolAt("main.mk", offIn(t, res, "main.mk", "Zero[Point]()", "Zero"))
	if !ok || zhit.Kind != SymBuiltin || !strings.Contains(zhit.SigText, "Zero") {
		t.Errorf("Zero hit: ok=%v %+v", ok, zhit)
	}

	// 6. `else e` error binding -> TypeDeclPos points to BadInput.
	ehit, ok := s.SymbolAt("main.mk", offIn(t, res, "main.mk", "_ = e.code", "e"))
	if !ok || !strings.Contains(ehit.TypeText, "BadInput") || !ehit.TypeDeclPos.IsValid() {
		t.Errorf("else e hit: ok=%v TypeText=%q TypeDeclPos=%+v", ok, ehit.TypeText, ehit.TypeDeclPos)
	}

	// 7. ImplementationsAt on interface call site `s.Area()`.
	impls, ok := s.ImplementationsAt("main.mk", offIn(t, res, "main.mk", "return s.Area()", "Area"))
	if !ok || len(impls) != 1 || impls[0].Owner != "Point" || impls[0].Name != "Area" {
		t.Errorf("ImplementationsAt s.Area(): ok=%v %+v", ok, impls)
	}
}

func TestLSPV014References(t *testing.T) {
	t.Parallel()
	src := `export struct Point {
    export x: int
    export y: int
}

export enum Mode {
    Fast
    Slow(ms: int)
}

export interface Runner {
    Run(&self): int
}

impl Runner for Point {
    Run(&self): int {
        return self.x
    }
}

Invoke[R: Runner](r: &R): int {
    return r.Run()
}

ExtractX(p: Point): int {
    Point(x, ..) := p
    return x
}

Apply(const f: fn(): int): int {
    return f()
}

export Main(sys: &System) {
    var x := 1
    var p := Point(x, y: 2)
    p.x = p.x + 1
    Point(x: a, ..) := p
    _ = a + ExtractX(p)
    m := Mode.Fast
    match m {
        .Fast {
            _ = Invoke(&p)
            _ = p.Run()
        }
        .Slow(ms) {
            _ = ms
        }
    }
    var captured := 5
    captured = Apply(fn(): int {
        return captured
    })
}
`
	s, res := v014Session(t, map[string]string{
		"pkg.mk":  "const Package = pkg.Package(name: \"refs\", bins: [pkg.Bin(name: \"refs\", root: \".\")])\n",
		"main.mk": src,
	})

	// 1. Struct field Point.x: finds decl, shorthand Point(x), write p.x=, read p.x, Point(x: a), shorthand destructure Point(x, ..).
	frefs, ok := s.ReferencesAt("main.mk", offIn(t, res, "main.mk", "export x: int", "x: int"), true)
	if !ok || len(frefs) < 6 {
		t.Fatalf("Point.x refs: ok=%v count=%d %+v", ok, len(frefs), frefs)
	}
	shorthandCount, writeCount := 0, 0
	for _, r := range frefs {
		if r.IsFieldShorthand {
			shorthandCount++
		}
		if r.Access == RefWrite {
			writeCount++
		}
	}
	if shorthandCount < 2 {
		t.Errorf("Point.x shorthand refs = %d, want >= 2 (Point(x) and Point(x, ..) := p)", shorthandCount)
	}
	if writeCount < 2 {
		t.Errorf("Point.x write refs = %d, want >= 2", writeCount)
	}

	// 2. Enum variant Mode.Fast: decl, Mode.Fast, .Fast.
	vrefs, ok := s.ReferencesAt("main.mk", offIn(t, res, "main.mk", ".Fast {", "Fast"), true)
	if !ok || len(vrefs) != 3 {
		t.Errorf("Mode.Fast refs: ok=%v count=%d %+v", ok, len(vrefs), vrefs)
	}

	// 3. Interface + impl method family Runner.Run: iface decl, impl decl, r.Run(), p.Run().
	mrefs, ok := s.ReferencesAt("main.mk", offIn(t, res, "main.mk", "return r.Run()", "Run"), true)
	if !ok || len(mrefs) != 4 {
		t.Errorf("Runner.Run refs: ok=%v count=%d %+v", ok, len(mrefs), mrefs)
	}

	// 4. Local + closure capture (`captured`): decl, capture read inside fn(), write `captured = f()`.
	crefs, ok := s.ReferencesAt("main.mk", offIn(t, res, "main.mk", "var captured := 5", "captured"), true)
	if !ok || len(crefs) != 3 {
		t.Errorf("captured refs: ok=%v count=%d %+v", ok, len(crefs), crefs)
	}
}

func TestLSPV014CompletionsAndSignature(t *testing.T) {
	t.Parallel()
	src := `import std.json

export struct Point {
    export x: int
    export y: int
}

export type MyPt = Point

export struct Pair[T] {
    export first: T
    export second: T
}

export interface Metric {
    Score(&self): int
}

impl Metric for Point {
    Score(&self): int {
        return self.x + self.y
    }
}

export enum Color {
    Red
    Green
    Blue
}

export error Bad(msg: str)

MakePt(): Point {
    return Point(x: 1, y: 2)
}

FalliblePt(): Bad!Point {
    return Point(x: 1, y: 2)
}

Pick[T: Plain](first: T, second: T): T {
    return first
}

CheckBound[T: Metric](v: &T): int {
    return v.Score()
}

export Main(sys: &System) {
    _ = json.ParseDom
    p := MakePt()
    alias_p: MyPt = p
    opt: ?Point = some(p)
    rec := (a: 1, b: "hi")
    c := Color.Red
    x := 10
    _ = alias_p.x
    _ = opt.IsSome()
    _ = FalliblePt().Must()
    _ = rec.a
    _ = c
    _ = x
    _ = Pick[int](1, 2)
    _ = Point(y: 2, x: 1)
    _ = CheckBound(&p)
}
`
	s, res := v014Session(t, map[string]string{
		"pkg.mk":  "const Package = pkg.Package(name: \"comp\", bins: [pkg.Bin(name: \"comp\", root: \".\")])\n",
		"main.mk": src,
	})

	labelsOf := func(hits []CompletionHit) map[string]CompletionHit {
		m := map[string]CompletionHit{}
		for _, h := range hits {
			if _, exists := m[h.Label]; !exists {
				m[h.Label] = h
			}
		}
		return m
	}

	// 1. Dot completion on `MakePt().` -> fields + impl method `Score`!
	t1 := strings.Replace(src, "_ = alias_p.x", "_ = MakePt().", 1)
	o1 := uint32(strings.Index(t1, "_ = MakePt().") + len("_ = MakePt()."))
	h1, ok := s.CompletionsAtWithText("main.mk", t1, o1, ".")
	if !ok {
		t.Fatal("CompletionsAt MakePt().: false")
	}
	m1 := labelsOf(h1)
	if _, hasX := m1["x"]; !hasX {
		t.Errorf("MakePt(). missing field x: %v", m1)
	}
	if _, hasScore := m1["Score"]; !hasScore {
		t.Errorf("MakePt(). missing impl method Score: %v", m1)
	}

	// 2. Dot completion on user type alias `alias_p.` -> fields + impl method!
	t2 := strings.Replace(src, "_ = alias_p.x", "_ = alias_p.", 1)
	o2 := uint32(strings.Index(t2, "_ = alias_p.") + len("_ = alias_p."))
	h2, ok := s.CompletionsAtWithText("main.mk", t2, o2, ".")
	if !ok {
		t.Fatal("CompletionsAt alias_p.: false")
	}
	m2 := labelsOf(h2)
	if _, hasX := m2["x"]; !hasX {
		t.Errorf("alias_p. missing field x")
	}
	if _, hasScore := m2["Score"]; !hasScore {
		t.Errorf("alias_p. missing impl method Score")
	}

	// 3. `?Point` dot completion: MUST offer IsSome/IsNone/Must, MUST NOT leak Point.x!
	t3 := strings.Replace(src, "_ = opt.IsSome()", "_ = opt.", 1)
	o3 := uint32(strings.Index(t3, "_ = opt.") + len("_ = opt."))
	h3, ok := s.CompletionsAtWithText("main.mk", t3, o3, ".")
	if !ok {
		t.Fatal("CompletionsAt opt.: false")
	}
	m3 := labelsOf(h3)
	for _, want := range []string{"IsSome", "IsNone", "Must"} {
		if _, has := m3[want]; !has {
			t.Errorf("opt. missing %s", want)
		}
	}
	if _, leaked := m3["x"]; leaked {
		t.Errorf("opt. leaked inner Point field x!")
	}

	// 4. `Bad!Point` dot completion: MUST offer Must, MUST NOT leak Point.x!
	t4 := strings.Replace(src, "_ = FalliblePt().Must()", "_ = FalliblePt().", 1)
	o4 := uint32(strings.Index(t4, "_ = FalliblePt().") + len("_ = FalliblePt()."))
	h4, ok := s.CompletionsAtWithText("main.mk", t4, o4, ".")
	if !ok {
		t.Fatal("CompletionsAt FalliblePt().: false")
	}
	m4 := labelsOf(h4)
	if _, has := m4["Must"]; !has {
		t.Errorf("FalliblePt(). missing Must")
	}
	if _, leaked := m4["x"]; leaked {
		t.Errorf("FalliblePt(). leaked inner Point field x!")
	}

	// 5. Record dot completion `rec.` -> fields a, b!
	t5 := strings.Replace(src, "_ = rec.a", "_ = rec.", 1)
	o5 := uint32(strings.Index(t5, "_ = rec.") + len("_ = rec."))
	h5, ok := s.CompletionsAtWithText("main.mk", t5, o5, ".")
	if !ok {
		t.Fatal("CompletionsAt rec.: false")
	}
	m5 := labelsOf(h5)
	if _, hasA := m5["a"]; !hasA {
		t.Errorf("rec. missing field a")
	}
	if _, hasB := m5["b"]; !hasB {
		t.Errorf("rec. missing field b")
	}

	// 6. Generic bound method completion inside `CheckBound[T: Metric](v: &T)`: `v.` -> `Score`!
	t6 := strings.Replace(src, "return v.Score()", "return v.", 1)
	o6 := uint32(strings.Index(t6, "return v.") + len("return v."))
	h6, ok := s.CompletionsAtWithText("main.mk", t6, o6, ".")
	if !ok {
		t.Fatal("CompletionsAt bound v.: false")
	}
	if _, has := labelsOf(h6)["Score"]; !has {
		t.Errorf("bound v. missing Metric.Score")
	}

	// 7. Leading `.` enum completion in `match c { .`!
	t7 := strings.Replace(src, "_ = c", "match c { .", 1)
	o7 := uint32(strings.Index(t7, "match c { .") + len("match c { ."))
	h7, ok := s.CompletionsAtWithText("main.mk", t7, o7, ".")
	if !ok {
		t.Fatal("CompletionsAt match c { .: false")
	}
	m7 := labelsOf(h7)
	for _, v := range []string{"Red", "Green", "Blue"} {
		if _, has := m7[v]; !has {
			t.Errorf("leading dot missing variant %s", v)
		}
	}

	// 8. Generic struct construction `Pair[int](` + `..zero`, and Point construction with shorthand `x`!
	t8 := strings.Replace(src, "_ = x", "_ = Pair[int](", 1)
	o8 := uint32(strings.Index(t8, "_ = Pair[int](") + len("_ = Pair[int]("))
	h8, ok := s.CompletionsAtWithText("main.mk", t8, o8, "(")
	if !ok {
		t.Fatal("CompletionsAt Pair[int](: false")
	}
	m8 := labelsOf(h8)
	if f, has := m8["first"]; !has || !strings.Contains(f.Detail, "int") {
		t.Errorf("Pair[int]( missing substituted field first: int, got %+v", f)
	}
	if _, hasZero := m8["..zero"]; !hasZero {
		t.Errorf("Pair[int]( missing ..zero")
	}

	// 9. SignatureAt on generic call `Pick[int](1, 2)` and named constructor `Point(y: 2, x: 1)`!
	sig1, ok := s.SignatureAt("main.mk", offIn(t, res, "main.mk", "Pick[int](1, 2)", "2"))
	if !ok || sig1.ActiveParam != 1 || !strings.Contains(sig1.Label, "second: int") {
		t.Errorf("SignatureAt Pick[int](1, 2): ok=%v %+v", ok, sig1)
	}
	sig2, ok := s.SignatureAt("main.mk", offIn(t, res, "main.mk", "Point(y: 2, x: 1)", "1"))
	if !ok || sig2.ActiveParam != 0 || sig2.Params[0].Name != "x" {
		t.Errorf("SignatureAt Point(y: 2, x: 1) named arg x: ok=%v %+v", ok, sig2)
	}
}

func TestLSPV014SemanticTokens(t *testing.T) {
	t.Parallel()
	src := `export enum Color {
    Red
    Blue
}

export interface Draw {
    Paint(&self): int
}

export struct Canvas {
    export id: int
}

impl Draw for Canvas {
    Paint(&self): int {
        code := self.id
        client := code + 1
        return client
    }
}

export Main(sys: &System) {
    c := Color.Red
    match c {
        .Red {
            _ = Canvas(id: 1).Paint()
        }
        .Blue {}
    }
}
`
	s, res := v014Session(t, map[string]string{
		"pkg.mk":  "const Package = pkg.Package(name: \"sem\", bins: [pkg.Bin(name: \"sem\", root: \".\")])\n",
		"main.mk": src,
	})
	toks, ok := s.SemanticTokensForFile("main.mk")
	if !ok || len(toks) == 0 {
		t.Fatal("SemanticTokensForFile returned empty")
	}
	byStart := map[uint32]SemTokenHit{}
	for _, tk := range toks {
		byStart[tk.Start] = tk
	}
	// Locals `code` and `client` inside impl method must be SemLocal, not SemType/SemStruct!
	codeOff := offIn(t, res, "main.mk", "client := code + 1", "code")
	if tk := byStart[codeOff]; tk.Kind != SemLocal {
		t.Errorf("impl local code got kind %d, want SemLocal (%d)", tk.Kind, SemLocal)
	}
	// `.Red` pattern must be SemEnumMember, not SemProperty!
	redOff := offIn(t, res, "main.mk", ".Red {", "Red")
	if tk := byStart[redOff]; tk.Kind != SemEnumMember {
		t.Errorf(".Red got kind %d, want SemEnumMember (%d)", tk.Kind, SemEnumMember)
	}
	// [M8] `&self` receiver token must cover only the 4-byte `self` ident, not `&self`.
	selfOff := offIn(t, res, "main.mk", "Paint(&self): int {", "self")
	tk, ok := byStart[selfOff]
	if !ok || tk.Kind != SemParam || tk.End-tk.Start != 4 {
		t.Errorf("&self receiver token at %d: ok=%v %+v, want SemParam len 4", selfOff, ok, tk)
	}
}

func TestLSPV014AdversarialRefsShadowAndStd(t *testing.T) {
	t.Parallel()

	// [C2, C3, H10] References inside unrolled `fields(...)` loops, record shorthand, and array destructure.
	t.Run("fields unrolled refs, record shorthand, and array destructure", func(t *testing.T) {
		t.Parallel()
		src := `export struct Box {
    export val: int
}

export enum Tag {
    One
    Two
}

export struct Pair {
    export a: Box
    export b: Box
}

Box.Get(&self): int {
    return self.val
}

Helper(n: int): int {
    return n + 1
}

export Main(sys: &System) {
    _ = sys
    p := Pair(a: Box(val: 1), b: Box(val: 2))
    var acc := 0
    for _, f in fields(&p) {
        _ = Tag.One
        acc += Helper(f.Get())
        acc += f.val
    }
    rx := 10
    ry := 20
    rec := (rx, ry)
    arr := [1, 2]
    [ax, ay] := arr
    _ = (acc, rec, ax, ay)
}
`
		s, res := v014Session(t, map[string]string{
			"pkg.mk":  "const Package = pkg.Package(name: \"adv\", bins: [pkg.Bin(name: \"adv\", root: \".\")])\n",
			"main.mk": src,
		})
		// Field `val` referenced via `f.val` inside unrolled fields loop.
		valRefs, ok := s.ReferencesAt("main.mk", offIn(t, res, "main.mk", "export val: int", "val"), true)
		if !ok || len(valRefs) < 3 {
			t.Fatalf("Box.val refs = %d (%+v), want >=3 including f.val in fields loop", len(valRefs), valRefs)
		}
		// Variant `Tag.One` inside unrolled fields loop.
		oneRefs, ok := s.ReferencesAt("main.mk", offIn(t, res, "main.mk", "    One", "One"), true)
		if !ok || len(oneRefs) < 2 {
			t.Fatalf("Tag.One refs = %d (%+v), want >=2 including unrolled fields loop", len(oneRefs), oneRefs)
		}
		// Method `Box.Get` inside unrolled fields loop.
		getRefs, ok := s.ReferencesAt("main.mk", offIn(t, res, "main.mk", "Box.Get(&self)", "Get"), true)
		if !ok || len(getRefs) < 2 {
			t.Fatalf("Box.Get refs = %d (%+v), want >=2 including unrolled fields loop", len(getRefs), getRefs)
		}
		// Top-level `Helper` inside unrolled fields loop.
		helpRefs, ok := s.ReferencesAt("main.mk", offIn(t, res, "main.mk", "Helper(n: int)", "Helper"), true)
		if !ok || len(helpRefs) < 2 {
			t.Fatalf("Helper refs = %d (%+v), want >=2 including unrolled fields loop", len(helpRefs), helpRefs)
		}
		// Record shorthand `(rx, ry)`: rx usage must have IsFieldShorthand == true.
		rxRefs, ok := s.ReferencesAt("main.mk", offIn(t, res, "main.mk", "rx := 10", "rx"), true)
		if !ok {
			t.Fatal("rx refs failed")
		}
		foundRecShort := false
		for _, rh := range rxRefs {
			if rh.IsFieldShorthand {
				foundRecShort = true
			}
		}
		if !foundRecShort {
			t.Errorf("record literal shorthand (rx, ry) missing IsFieldShorthand on rx: %+v", rxRefs)
		}
		// Array destructure `[ax, ay] := arr`: ax declaration must NOT have IsFieldShorthand!
		axRefs, ok := s.ReferencesAt("main.mk", offIn(t, res, "main.mk", "[ax, ay] := arr", "ax"), true)
		if !ok || len(axRefs) < 2 {
			t.Fatalf("ax refs = %+v", axRefs)
		}
		for _, rh := range axRefs {
			if rh.IsDecl && rh.IsFieldShorthand {
				t.Errorf("array destructure [ax, ay] := arr falsely set IsFieldShorthand: %+v", rh)
			}
		}
	})

	// [H5] Raw strings (`r"..."`, `rb"..."`, `br"..."`), `"""..."""`, and `//` comments in shadow/sig helpers.
	t.Run("raw strings, multiline strings, and comments in shadow helpers", func(t *testing.T) {
		t.Parallel()
		s1 := `x := r"C:\temp\" + y`
		if inCommentOrString(s1, uint32(strings.Index(s1, "y"))) {
			t.Errorf("r\"C:\\temp\\\" falsely left inCommentOrString true at y")
		}
		s2 := `x := rb"a\" + br"b\" + z`
		if inCommentOrString(s2, uint32(strings.Index(s2, "z"))) {
			t.Errorf("rb/br raw strings falsely left inCommentOrString true at z")
		}
		s3 := "x := \"\"\"\n\"hello\"\n\"\"\"\ny := 1"
		if !inCommentOrString(s3, uint32(strings.Index(s3, "hello"))) {
			t.Errorf("multiline string should report inCommentOrString true")
		}
		if inCommentOrString(s3, uint32(strings.Index(s3, "y := 1"))) {
			t.Errorf("after closing multiline string should report inCommentOrString false")
		}
		if got := closeUnclosedOnLine(`f(r"(", x.`, ` // )`); got != ")" {
			t.Errorf("closeUnclosedOnLine with raw string and comment = %q, want %q", got, ")")
		}
		if got := unclosedBraces("match x {\n    _ := r\"{\"}\n", ""); got != 0 {
			t.Errorf("unclosedBraces with raw string brace = %d, want 0", got)
		}

		src := `Take(a: str, b: int, c: int): int {
    _ = a
    return b + c
}

export Main(sys: &System) {
    _ = sys
    _ = Take(
        r"a,b\", // ,
        1,
        2,
    )
}
`
		s, res := v014Session(t, map[string]string{
			"pkg.mk":  "const Package = pkg.Package(name: \"sigraw\", bins: [pkg.Bin(name: \"sigraw\", root: \".\")])\n",
			"main.mk": src,
		})
		sig, ok := s.SignatureAt("main.mk", offIn(t, res, "main.mk", "        1,", "1"))
		if !ok || sig.ActiveParam != 1 {
			t.Errorf("SignatureAt after r\"a,b\\\", // , = ok=%v ActiveParam=%d, want 1", ok, sig.ActiveParam)
		}
	})

	// [H6] Editing another open buffer invalidates mm.shadowSess via shadowKey fingerprint.
	t.Run("shadow memo invalidates on other buffer change", func(t *testing.T) {
		t.Parallel()
		dir := writeTree(t, map[string]string{
			"pkg.mk":   "const Package = pkg.Package(name: \"shfp\", bins: [pkg.Bin(name: \"shfp\", root: \".\")])\n",
			"types.mk": "export struct Item {\n    export alpha: int\n}\n",
			"main.mk":  "export Main(sys: &System) {\n    _ = sys\n    it := Item(alpha: 1)\n    _ = it.alpha\n}\n",
		})
		otherText := "export struct Item {\n    export alpha: int\n}\n"
		typesAbs := filepath.Join(dir, "types.mk")
		s, err := NewSession(Config{
			Root:       dir,
			CacheDir:   t.TempDir(),
			KeepSyntax: true,
			LazyStd:    true,
			ReadFile: func(p string) ([]byte, error) {
				if sameOSPath(p, typesAbs) {
					return []byte(otherText), nil
				}
				return os.ReadFile(p)
			},
		})
		if err != nil {
			t.Fatal(err)
		}
		if res := s.Check(); len(res.Report.Diags) != 0 {
			t.Fatalf("check: %s", res.Report.Text(res.Sources))
		}
		dotSrc := "export Main(sys: &System) {\n    _ = sys\n    it := Item(alpha: 1)\n    _ = it.\n}\n"
		dotOff := uint32(strings.Index(dotSrc, "it.") + len("it."))
		h1, ok := s.CompletionsAtWithText("main.mk", dotSrc, dotOff, ".")
		if !ok {
			t.Fatal("first shadow completion failed")
		}
		hasLabel := func(hits []CompletionHit, want string) bool {
			for _, h := range hits {
				if h.Label == want {
					return true
				}
			}
			return false
		}
		if hasLabel(h1, "beta") {
			t.Fatalf("unexpected beta before types.mk edit")
		}
		// Mutate the OTHER buffer (types.mk) without re-checking s.
		otherText = "export struct Item {\n    export alpha: int\n    export beta: int\n}\n"
		h2, ok := s.CompletionsAtWithText("main.mk", dotSrc, dotOff, ".")
		if !ok || !hasLabel(h2, "beta") {
			t.Fatalf("shadow completion did not pick up edit to other buffer types.mk: ok=%v hits=%+v", ok, h2)
		}
	})

	// [H7, M9] StdModuleListFor respects target and MaterializeAllStd replaces incomplete dir + prunes stale dirs.
	t.Run("StdModuleListFor targets and MaterializeAllStd cleanup", func(t *testing.T) {
		t.Parallel()
		linuxMods := StdModuleListFor(types.X86_64Linux)
		winMods := StdModuleListFor(types.X86_64Windows)
		freeMods := StdModuleListFor(types.X86_64Freestanding)
		if !slices.Contains(linuxMods, "std.linux") || slices.Contains(linuxMods, "std.free") {
			t.Errorf("X86_64Linux std mods wrong: has linux=%v free=%v", slices.Contains(linuxMods, "std.linux"), slices.Contains(linuxMods, "std.free"))
		}
		if slices.Contains(winMods, "std.linux") || !slices.Contains(winMods, "std.fs") {
			t.Errorf("X86_64Windows std mods wrong: has linux=%v fs=%v", slices.Contains(winMods, "std.linux"), slices.Contains(winMods, "std.fs"))
		}
		if !slices.Contains(freeMods, "std.free") || slices.Contains(freeMods, "std.fs") {
			t.Errorf("X86_64Freestanding std mods wrong: has free=%v fs=%v", slices.Contains(freeMods, "std.free"), slices.Contains(freeMods, "std.fs"))
		}

		parent := t.TempDir()
		staleDir := filepath.Join(parent, "std-0000000000000000")
		if err := os.MkdirAll(staleDir, 0o755); err != nil {
			t.Fatal(err)
		}
		dst := filepath.Join(parent, "std-current")
		// Pre-create an incomplete dst without sentinel.
		if err := os.MkdirAll(dst, 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(dst, "partial.mk"), []byte("x"), 0o444); err != nil {
			t.Fatal(err)
		}
		if err := MaterializeAllStd(dst); err != nil {
			t.Fatalf("MaterializeAllStd over incomplete dir: %v", err)
		}
		if _, err := os.Stat(filepath.Join(dst, stdMaterializeSentinel)); err != nil {
			t.Errorf("missing sentinel after MaterializeAllStd: %v", err)
		}
		if _, err := os.Stat(filepath.Join(dst, "partial.mk")); !os.IsNotExist(err) {
			t.Errorf("incomplete partial.mk survived replacement")
		}
		if _, err := os.Stat(staleDir); !os.IsNotExist(err) {
			t.Errorf("stale sibling std-* dir was not pruned")
		}
	})
}
