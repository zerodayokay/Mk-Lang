// Why: mk fix writes its renames without asking, so a wrong one silently
// changes what a program computes.
//
// What: TestFixRename_Programs, TestFixRename_Package,
// TestFixRename_BrokenGroupDropped, TestFixRename_Moves,
// TestFixRename_MovesEveryPlace and TestFixRename_Work.
//
// How: each program goes through a dry run, mk fix and a second mk fix, and a
// clean result is built and run; its Assert calls tell two bindings apart. The
// verification of the loop is tried on renames that miss a use or take one
// from another name; its work on many renames is counted, never timed.

package driver

import (
	"fmt"
	"math/rand"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"mk/internal/diag"
	"mk/internal/source"
)

// renamePrograms are programs with a reserved, duplicate or miscased name.
// want is the text after mk fix, "" when nothing may change; left are the
// codes that stay, and says is part of the text report of an unchanged one.
var renamePrograms = []struct {
	name, src, want, left, says string
}{
	{name: "names in a format that does not read", src: `import std.math

export Main(sys: &System): WriteError!void {
    count := 5
    total := 9
    try sys.Print("{count} items { total } {math.Pi * 2}\n")
}
`, left: "E0706"},
	{name: "a misspelled hole", src: `export Main(sys: &System): WriteError!void {
    unit := "kg"
    try sys.Print("{amount}\n")
}
`, left: "E0201"},
	{name: "keyword before a brace", src: `F(n: int): int {
    gen := 3
    if gen > 2 && n != gen {
        return gen
    }
    return n
}

G(n: int): int {
    gen := n
    for i in 0..gen {
        if i == gen { return 1 }
    }
    return gen
}

export Main(sys: &System) {
    Assert(F(1) == 3 && G(4) == 4)
}
`, want: `F(n: int): int {
    gen_ := 3
    if gen_ > 2 && n != gen_ {
        return gen_
    }
    return n
}

G(n: int): int {
    gen_ := n
    for i in 0..gen_ {
        if i == gen_ { return 1 }
    }
    return gen_
}

export Main(sys: &System) {
    Assert(F(1) == 3 && G(4) == 4)
}
`},
	{name: "keyword and holes", src: `export Main(sys: &System): WriteError!void {
    gen := 4
    bestSize := 7
    // gen and bestSize
    Assert(gen == 4 && bestSize == 7)
    try sys.Print("gen {gen} {bestSize} {{gen}}\n", (gen, bestSize))
}
`, want: `export Main(sys: &System): WriteError!void {
    gen_ := 4
    best_size := 7
    // gen and bestSize
    Assert(gen_ == 4 && best_size == 7)
    try sys.Print("gen {gen_} {bestSize} {{gen}}\n", (gen_, bestSize: best_size))
}
`},
	{name: "holes that read the scope", src: `export Main(sys: &System): WriteError!void {
    gen := 4
    bestSize := 7
    try sys.Print("{gen} {bestSize:03} {best_Size} {{gen}}\n")
}
`, want: `export Main(sys: &System): WriteError!void {
    gen_ := 4
    best_size := 7
    try sys.Print("{gen_} {best_size:03} {best_size} {{gen}}\n")
}
`},
	{name: "keyword with a syntax error", src: `export Main(sys: &System) {
    gen := 4
    x := )
    Assert(gen == 4)
}
`, left: "E0102 E0101", says: "a syntax error in this declaration may hide a use of it"},
	{name: "universe name taken", src: `export Main(sys: &System) {
    fields := 4
    fields_ := 7
    Assert(fields == 4 && fields_ == 7)
}
`, left: "E0102", says: "try: rename it to `fields_2`"},
	{name: "one spelling twice in a scope", src: `export Main(sys: &System) {
    a := 4
    Assert(a == 4)
    a := 7
    Assert(a == 7)
}
`, left: "E0206", says: "try: rename one of the two, this one to `a2`, and each use that means it: 5:12"},
	{name: "a parameter's spelling in its body", src: `F(a: int): int {
    a := a + 3
    return a
}

export Main(sys: &System) {
    Assert(F(4) == 7)
}
`, left: "E0206", says: "this one to `a2`"},
	{name: "a pattern over a local", src: `struct P {
    n: int
}

export Main(sys: &System) {
    n := 4
    Assert(n == 4)
    P(n) := P(n: 7)
    Assert(n == 7)
}
`, left: "E0206", says: "this one to `n2`"},
	{name: "a pattern in an inner scope", src: `struct P {
    n: int
}

export Main(sys: &System) {
    n := 4
    if n == 4 {
        P(n) := P(n: 7)
        Assert(n == 7)
    }
    Assert(n == 4)
}
`, want: `struct P {
    n: int
}

export Main(sys: &System) {
    n := 4
    if n == 4 {
        P(n: n2) := P(n: 7)
        Assert(n2 == 7)
    }
    Assert(n == 4)
}
`},
	{name: "inner scope, taken digit", src: `export Main(sys: &System) {
    a := 4
    a2 := 5
    if a == 4 {
        a := 7
        r := (a)
        Assert(a == 7 && r.a == 7)
    }
    Assert(a == 4 && a2 == 5)
}
`, want: `export Main(sys: &System) {
    a := 4
    a2 := 5
    if a == 4 {
        a3 := 7
        r := (a: a3)
        Assert(a3 == 7 && r.a == 7)
    }
    Assert(a == 4 && a2 == 5)
}
`},
	{name: "two spellings of one name", src: `export Main(sys: &System) {
    bestSize := 4
    best_size := 7
    Assert(bestSize == 4 && best_size == 7)
}
`, want: `export Main(sys: &System) {
    best_size := 4
    best_size2 := 7
    Assert(best_size == 4 && best_size2 == 7)
}
`},
	{name: "recase in a fn literal", src: `Apply(const f: fn(int): int, x: int): int {
    return f(x)
}

export Main(sys: &System) {
    bestSize := 4
    r := Apply(fn(x: int): int { return x + bestSize }, 3)
    Assert(r == 7 && bestSize == 4)
}
`, want: `Apply(const f: fn(int): int, x: int): int {
    return f(x)
}

export Main(sys: &System) {
    best_size := 4
    r := Apply(fn(x: int): int { return x + best_size }, 3)
    Assert(r == 7 && best_size == 4)
}
`},
	{name: "recase onto an import", src: `import std.fs

export Main(sys: &System): OutOfMemory!void {
    Fs := 1
    a := fs.ReadText(sys.arena, sys.io, "no such file") else { "" }
    Assert(Fs == 1 && a.Len() == 0)
}
`, left: "E0207", says: "try: rename `Fs` to a free snake_case name"},
	{name: "recase onto a keyword", src: `export Main(sys: &System) {
    Match := 4
    Assert(Match == 4)
}
`, left: "E0207", says: "try: rename `Match` to a free snake_case name"},
	{name: "a field of the same spelling", src: `struct S {
    best: int
}

export Main(sys: &System) {
    Best := 4
    s := S(best: Best + 3)
    Assert(s.best == 7 && Best == 4)
}
`, want: `struct S {
    best: int
}

export Main(sys: &System) {
    best := 4
    s := S(best: best + 3)
    Assert(s.best == 7 && best == 4)
}
`},
}

func TestFixRename_Programs(t *testing.T) {
	t.Parallel()
	cache := t.TempDir()
	for _, c := range renamePrograms {
		t.Run(c.name, func(t *testing.T) {
			dir := t.TempDir()
			path := filepath.Join(dir, "main.mk")
			if err := os.WriteFile(path, []byte(c.src), 0o644); err != nil {
				t.Fatal(err)
			}
			cfg := Config{Root: path, CacheDir: cache, LazyStd: true}
			if c.want != "" {
				cfg.Tools, cfg.Target = needTools(t), HostTarget()
			}
			session := func() *Session {
				s, err := NewSession(cfg)
				if err != nil {
					t.Fatal(err)
				}
				return s
			}
			fix := func(o FixOptions) (*FixResult, string) {
				res, err := session().Fix(o)
				if err != nil {
					t.Fatal(err)
				}
				b, err := os.ReadFile(path)
				if err != nil {
					t.Fatal(err)
				}
				return res, string(b)
			}
			want := c.want
			if want == "" {
				want = c.src
			}
			dry, after := fix(FixOptions{DryRun: true})
			if after != c.src {
				t.Fatalf("a dry run wrote:\n%s", after)
			}
			res, after := fix(FixOptions{})
			if after != want {
				t.Fatalf("mk fix (%s) wrote:\n%s\nleft:\n%s", res.Stopped, after, diagLines(res.Final))
			}
			if chain(dry) != chain(res) {
				t.Errorf("the dry run's chain is %q, the run's %q", chain(dry), chain(res))
			}
			if got := strings.Join(codes(res.Final), " "); got != c.left {
				t.Errorf("left %q, want %q", got, c.left)
			}
			if again, twice := fix(FixOptions{}); twice != after || len(again.Rounds) != 0 {
				t.Errorf("a second mk fix changed the program:\n%s", twice)
			}
			if c.want == "" {
				text := res.Final.Report.Text(res.Final.Sources)
				if !strings.Contains(text, c.says) || strings.Contains(text, "fix (proven)") {
					t.Errorf("the report lacks %q or offers a proven fix:\n%s", c.says, text)
				}
				// The same alternative in JSON, with no edit.
				js := string(res.Final.Report.WriteJSON(res.Final.Sources))
				if !strings.Contains(js, strings.TrimPrefix(c.says, "try: ")) || strings.Contains(js, `"proven"`) {
					t.Errorf("the JSON report lacks %q or offers a proven fix:\n%s", c.says, js)
				}
				return
			}
			built, paths, err := session().Build(filepath.Join(dir, "app"+exeSuffix(HostTarget())))
			if err != nil || len(built.Report.Diags) > 0 || len(paths) != 1 {
				t.Fatalf("build: %v\n%s", err, diagLines(built))
			}
			if _, errOut, code := runExe(t, HostTarget(), paths[0], ""); code != 0 {
				t.Errorf("exit %d: %s", code, errOut)
			}
		})
	}
}

// TestFixRename_Package: a type recased in one file is recased in each file
// of its module in the same round; a duplicate function that is called from
// another file is left, as the call may mean either.
func TestFixRename_Package(t *testing.T) {
	t.Parallel()
	run := func(files map[string]string) (*FixResult, map[string]string) {
		dir := writeTree(t, files)
		s, err := NewSession(Config{Root: dir, CacheDir: t.TempDir(), LazyStd: true})
		if err != nil {
			t.Fatal(err)
		}
		res, err := s.Fix(FixOptions{})
		if err != nil {
			t.Fatal(err)
		}
		out := map[string]string{}
		for p := range files {
			b, err := os.ReadFile(filepath.Join(dir, filepath.FromSlash(p)))
			if err != nil {
				t.Fatal(err)
			}
			out[p] = string(b)
		}
		return res, out
	}
	res, got := run(map[string]string{
		"pkg.mk":       fixBecomeManifest,
		"src/main.mk":  "export Main(sys: &System) {\n    p := point(x: 4)\n    Assert(p.x == 4 && Get(p) == 4)\n}\n",
		"src/point.mk": "struct point {\n    x: int\n}\n\nGet(p: point): int {\n    return p.x\n}\n",
	})
	if res.Stopped != "clean" || len(res.Files) != 2 || !strings.Contains(got["src/main.mk"], "p := Point(x: 4)") ||
		!strings.Contains(got["src/point.mk"], "struct Point {") || !strings.Contains(got["src/point.mk"], "Get(p: Point)") {
		t.Errorf("stopped %s, files %v:\n%s\n%s\n%s", res.Stopped, res.Files, got["src/main.mk"], got["src/point.mk"], diagLines(res.Final))
	}
	files := map[string]string{
		"pkg.mk":      fixBecomeManifest,
		"src/a.mk":    "Get(): int {\n    return 4\n}\n",
		"src/b.mk":    "Get(): int {\n    return 7\n}\n",
		"src/main.mk": "export Main(sys: &System) {\n    Assert(Get() == 7)\n}\n",
	}
	res, got = run(files)
	for p, text := range files {
		if got[p] != text {
			t.Errorf("%s was changed:\n%s", p, got[p])
		}
	}
	if left := strings.Join(codes(res.Final), " "); left != "E0206" {
		t.Errorf("left %s", left)
	}
}

// renameTry is a rename of src that writes text over old at the offsets, nil
// when brokenRenames finds nothing wrong with it.
func renameTry(t *testing.T, code diag.Code, src, old, text string, at ...int) *fixCand {
	t.Helper()
	const path = "main.mk"
	d := diag.New(code, source.Span{File: 1, Start: uint32(at[0]), End: uint32(at[0] + len(old))}, "a name")
	c := fixCand{path: path, d: d}
	for _, off := range at {
		if src[off:off+len(old)] != old {
			t.Fatalf("no %q at %d", old, off)
		}
		c.edits = append(c.edits, diag.Edit{Span: source.Span{File: 1, Start: uint32(off), End: uint32(off + len(old))}, Text: text})
	}
	d.Fix(diag.Fix{Class: diag.Proven, Edits: c.edits, Why: "rename it"})
	ov := &overlay{files: map[string]string{path: src}}
	ov.apply([]fixCand{c})
	before, after := bareCheck(path, src), bareCheck(path, ov.files[path])
	if len(brokenRenames([]fixCand{c}, before.names, after.names, before.res, after.res)) == 0 {
		return nil
	}
	return &c
}

// TestFixRename_BrokenGroupDropped: the loop refuses a rename that misses a
// use, one that takes a use from another declaration and a partial keyword
// rename, and turns the fix into an alternative.
func TestFixRename_BrokenGroupDropped(t *testing.T) {
	t.Parallel()
	src := "F(): int {\n    ab := 4\n    ba := 7\n    return ab + ba + ab\n}\n"
	var at []int
	for i := range src {
		if strings.HasPrefix(src[i:], "ab") {
			at = append(at, i)
		}
	}
	if bad := renameTry(t, diag.E0207, src, "ab", "cc", at...); bad != nil {
		t.Errorf("a whole rename is refused")
	}
	bad := renameTry(t, diag.E0207, src, "ab", "cc", at[0], at[1])
	if bad == nil {
		t.Fatalf("a rename that misses a use is kept")
	}
	bad.demote()
	if len(bad.d.Fixes) != 0 || len(bad.d.Alternatives) != 1 || !strings.Contains(bad.d.Alternatives[0], "rename it (not applied") {
		t.Errorf("the suggestion is lost: %v %q", bad.d.Fixes, bad.d.Alternatives)
	}
	if renameTry(t, diag.E0207, src, "ab", "ba", at...) == nil {
		t.Errorf("a rename that joins two names is kept")
	}
	inner := "F(c: bool): int {\n    a := 4\n    if c {\n        bb := 7\n        return a + bb\n    }\n    return a\n}\n"
	if renameTry(t, diag.E0207, inner, "bb", "a", strings.Index(inner, "bb :="), strings.LastIndex(inner, "bb")) == nil {
		t.Errorf("a rename that captures an outer use is kept")
	}
	kw := "F(): int {\n    gen := 3\n    return gen\n}\n"
	if renameTry(t, diag.E0102, kw, "gen", "gen_", strings.Index(kw, "gen")) == nil {
		t.Errorf("a keyword rename that leaves a use behind is kept")
	}
	// Here the names resolve after the rename, and one it did not write is
	// among those of the renamed local.
	taken := "F(gen_: int): int {\n    if gen_ > 0 {\n        gen := 3\n        return gen + gen_\n    }\n    return 0\n}\n"
	uses := []int{strings.Index(taken, "gen :="), strings.Index(taken, "gen + ")}
	if renameTry(t, diag.E0102, taken, "gen", "gen_", uses...) == nil {
		t.Errorf("a keyword rename that captures an outer use is kept")
	}
	if renameTry(t, diag.E0102, taken, "gen", "gen_2", uses...) != nil {
		t.Errorf("a whole keyword rename is refused")
	}
}

// TestFixRename_Moves: a name is followed over edits before it, on it and in
// the shorthand a rename writes out.
func TestFixRename_Moves(t *testing.T) {
	t.Parallel()
	ed := func(start, end uint32, text string) diag.Edit {
		return diag.Edit{Span: source.Span{File: 1, Start: start, End: end}, Text: text}
	}
	m := movesOf([]fixCand{{path: "a", edits: []diag.Edit{ed(10, 11, "n: n2"), ed(2, 5, "long")}}, {path: "a", edits: []diag.Edit{ed(20, 20, "in: "), ed(30, 34, "")}}})
	for _, c := range []struct {
		off, want uint32
		ok        bool
	}{{0, 0, true}, {2, 2, true}, {7, 8, true}, {10, 14, true}, {12, 17, true}, {20, 29, true}, {31, 0, false}, {40, 45, true}} {
		p, ok := m.follow(place{"a", c.off})
		if ok != c.ok || ok && p.off != c.want {
			t.Errorf("%d is at %d %v, want %d %v", c.off, p.off, ok, c.want, c.ok)
		}
	}
	if p, ok := m.follow(place{"b", 7}); !ok || p.off != 7 {
		t.Errorf("another file moved: %v", p)
	}
}

// TestFixRename_MovesEveryPlace: the place found by halving is the one that
// adding up the edits before it gives, wherever insertions, deletions and
// replacements stand side by side.
func TestFixRename_MovesEveryPlace(t *testing.T) {
	t.Parallel()
	texts := []string{"", "n2", "n: n2", "long_name"}
	for seed := range int64(200) {
		rnd := rand.New(rand.NewSource(seed))
		var edits []diag.Edit
		for at := uint32(rnd.Intn(3)); len(edits) < 12; {
			width := uint32(rnd.Intn(4))
			e := diag.Edit{Span: source.Span{File: 1, Start: at, End: at + width}, Text: texts[rnd.Intn(len(texts))]}
			if width == 0 {
				e.Text = "in: "
			}
			edits = append(edits, e)
			at += width + uint32(rnd.Intn(3)) // 0: the next edit starts where this one ends
			if width == 0 && rnd.Intn(2) == 0 {
				at++
			}
		}
		rnd.Shuffle(len(edits), func(i, j int) { edits[i], edits[j] = edits[j], edits[i] })
		m := movesOf([]fixCand{{path: "a", edits: edits[:5]}, {path: "a", edits: edits[5:]}})
		for off := range uint32(70) {
			want, gone, name := int(off), false, 0
			for _, e := range edits {
				switch {
				case e.Span.End <= off:
					want += len(e.Text) - int(e.Span.End-e.Span.Start)
				case e.Span.Start <= off:
					name = strings.LastIndexByte(e.Text, ' ') + 1
					gone = e.Span.Start != off || name == len(e.Text)
				}
			}
			if p := m.at("a", off); int(p.off) != want {
				t.Fatalf("seed %d: %d is at %d, want %d: %v", seed, off, p.off, want, edits)
			}
			if p, ok := m.follow(place{"a", off}); ok == gone || ok && int(p.off) != want+name {
				t.Fatalf("seed %d: the name at %d is at %d %v, want %d %v: %v", seed, off, p.off, ok, want+name, !gone, edits)
			}
		}
	}
}

// TestFixRename_Work: judging a set looks at each name a few times, however
// many renames the set has. Twice the renames cost about twice as much, a
// halving's few more steps aside.
func TestFixRename_Work(t *testing.T) {
	t.Parallel()
	repeat := func(n int, format string) string {
		var b strings.Builder
		for i := range n {
			b.WriteString(strings.ReplaceAll(format, "#", fmt.Sprint(i)))
		}
		return b.String()
	}
	for _, c := range []struct {
		name string
		src  func(n int) string
	}{
		{"one miscased local in each function", func(n int) string {
			return repeat(n, "F#(a: int): int {\n    maxSize := a\n    b := maxSize + a\n    return b + maxSize\n}\n")
		}},
		{"one shadowing local in each function", func(n int) string {
			return repeat(n, "F#(a: int): int {\n    if a > 0 {\n        a := 7\n        return a\n    }\n    return a\n}\n")
		}},
		{"many shadowing locals in one function", func(n int) string {
			return "F(a: int) {\n" + repeat(n, "    if a > # {\n        a := 7\n        _ = a\n    }\n") + "}\n"
		}},
		{"keyword names", func(n int) string {
			return repeat(n, "F#(a: int): int {\n    gen := a\n    return gen + gen\n}\n")
		}},
		{"keyword names beside a syntax error", func(n int) string {
			return repeat(n, "F#(a: int): int {\n    gen := a\n    return gen + gen\n}\n") + "Bad() {\n    x := )\n}\n"
		}},
	} {
		steps := func(n int) int {
			const path = "main.mk"
			src := c.src(n) + "export Main(sys: &System) {\n}\n"
			before := bareCheck(path, src)
			var set []fixCand
			for _, e := range before.res.Report.Diags {
				for _, f := range e.Diag.Fixes {
					set = append(set, fixCand{path: path, edits: f.Edits, d: e.Diag})
				}
			}
			if len(set) != n {
				t.Fatalf("%s: %d fixes for %d names:\n%s", c.name, len(set), n, diagLines(before.res))
			}
			ov := &overlay{files: map[string]string{path: src}}
			ov.apply(set)
			after := bareCheck(path, ov.files[path])
			x := newRenameCheck(set, before.names, after.names, before.res, after.res)
			if bad := x.broken(); len(bad) > 0 {
				t.Fatalf("%s: renames %v are refused", c.name, bad)
			}
			return x.steps + x.moves.steps
		}
		if one, two := steps(100), steps(200); one == 0 || two > one*5/2 {
			t.Errorf("%s: %d names and edits looked at for 100 renames, %d for 200", c.name, one, two)
		}
	}
}
