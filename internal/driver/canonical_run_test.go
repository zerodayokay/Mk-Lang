// Why: the canonical stage writes only what the package's `mk` reads, must not
// break a target it was not run for, and must not let one wrong edit cost the
// others.
// What: rounds held back by an old `mk` and --mk, a package and a std module
// whose types differ per target, std as the subject with test blocks and
// per-target modules, the search over declarations, and the hint for a path
// into std.
// How: packages and a std copy in temporary directories.

package driver

import (
	"os"
	"path/filepath"
	"strings"
	"testing"

	"mk/internal/diag"
	"mk/internal/source"
	"mk/internal/types"
)

func fixDir(t *testing.T, cfg Config, opt FixOptions) (*FixResult, error) {
	t.Helper()
	s, err := NewSession(cfg)
	if err != nil {
		t.Fatal(err)
	}
	opt.Canonical = true
	return s.Fix(opt)
}

func TestCanonicalVersionGate(t *testing.T) {
	t.Parallel()
	const src = "export Get(o: ?int, xs: []int, i: u8): int {\n    n := o else { return 0 }\n    return n + xs[int(i)]\n}\n"
	dir := deadPkg(t, src, "0.8")
	read := func(name string) string {
		b, err := os.ReadFile(filepath.Join(dir, name))
		if err != nil {
			t.Fatal(err)
		}
		return string(b)
	}
	res, err := fixDir(t, Config{Root: dir}, FixOptions{})
	if err != nil || res.Stopped != "clean" {
		t.Fatalf("%v %+v", err, res)
	}
	wantLines(t, read("lib.mk"), "    n := o else { return 0 }\n    return n + xs[i]\n")
	if len(res.Held) != 1 || res.Held[0] != (HeldRound{Phase: layoutPhase, Needs: "0.14", Places: 1}) {
		t.Errorf("held: %+v", res.Held)
	}
	if got := HeldText(res.Held); !strings.Contains(got, "format (1 file); `mk fix --canonical --mk 0.14` raises") {
		t.Errorf("held text: %s", got)
	}
	for _, bad := range []struct{ to, want string }{
		{"0.7", "is older than 0.8"}, {"9.1", "releases up to"}, {"new", "not a version"},
	} {
		if _, err := fixDir(t, Config{Root: dir}, FixOptions{Mk: bad.to}); err == nil || !strings.Contains(err.Error(), bad.want) {
			t.Errorf("--mk %s: %v, want %q", bad.to, err, bad.want)
		}
	}
	dry, err := fixDir(t, Config{Root: dir}, FixOptions{Mk: "0.16", DryRun: true})
	if err != nil || len(dry.Files) != 2 || !strings.Contains(read("pkg.mk"), `mk: "0.8"`) {
		t.Errorf("--dry-run --mk 0.16: %v %+v\n%s", err, dry, read("pkg.mk"))
	}
	res, err = fixDir(t, Config{Root: dir}, FixOptions{Mk: "0.16"})
	if err != nil || len(res.Held) != 0 || len(res.Rounds) == 0 || res.Rounds[0].Phase != raisePhase {
		t.Fatalf("--mk 0.16: %v %+v", err, res)
	}
	wantLines(t, read("lib.mk"), "    n := o else return 0\n")
	wantLines(t, read("pkg.mk"), "// kept\n", "    mk: \"0.16\", // the oldest\n")
}

// TestCanonicalOtherTargets: a package with modules per target is checked under
// each of them after its rounds, and an index of a type that differs is
// rewritten, since both are integers.
func TestCanonicalOtherTargets(t *testing.T) {
	t.Parallel()
	dir := t.TempDir()
	files := map[string]string{
		"pkg.mk": `const Package = pkg.Package(
    name: "p",
    targets: [
        pkg.Select(os: "windows", modules: [pkg.Module(name: "plat", dir: "plat/w")]),
        pkg.Select(os: "linux", modules: [pkg.Module(name: "plat", dir: "plat/l")]),
    ],
)
`,
		"plat/w/plat.mk": "export type Idx = u8\n",
		"plat/l/plat.mk": "export type Idx = i64\n",
		"shared.mk":      "import plat\n\nexport Get(xs: []int, i: plat.Idx): int {\n    return xs[int(i)]\n}\n",
	}
	for name, text := range files {
		p := filepath.Join(dir, filepath.FromSlash(name))
		if err := os.MkdirAll(filepath.Dir(p), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(p, []byte(text), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	targets, err := FixTargets(Config{Root: dir, Target: types.X86_64Windows})
	if err != nil || len(targets) != 2 || targets[0].Name != "x86_64-windows" || targets[1].Name != "x86_64-linux" {
		t.Fatalf("targets: %v %v", targets, err)
	}
	var log strings.Builder
	res, err := fixDir(t, Config{Root: dir, Target: types.X86_64Windows}, FixOptions{Progress: &log})
	if err != nil || res.Stopped != "clean" {
		t.Fatalf("%v %+v", err, res)
	}
	if !strings.Contains(log.String(), "checking the result for x86_64-linux") {
		t.Errorf("the other target was not checked:\n%s", log.String())
	}
	b, _ := os.ReadFile(filepath.Join(dir, "shared.mk"))
	wantLines(t, string(b), "    return xs[i]\n")
}

// TestProveTargetsPutsBack: a file whose new text fails under another target
// gets its old text back, and the others keep theirs.
func TestProveTargetsPutsBack(t *testing.T) {
	t.Parallel()
	dir := t.TempDir()
	write := func(name, text string) string {
		p := filepath.Join(dir, filepath.FromSlash(name))
		if err := os.MkdirAll(filepath.Dir(p), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(p, []byte(text), 0o644); err != nil {
			t.Fatal(err)
		}
		return filepath.Clean(p)
	}
	write("pkg.mk", `const Package = pkg.Package(
    name: "p",
    targets: [
        pkg.Select(os: "windows", modules: [pkg.Module(name: "plat", dir: "plat/w")]),
        pkg.Select(os: "linux", modules: [pkg.Module(name: "plat", dir: "plat/l")]),
    ],
)
`)
	write("plat/w/plat.mk", "export type Idx = u8\n")
	write("plat/l/plat.mk", "export type Idx = i64\n")
	bad := write("bad.mk", "import plat\n\nexport Bad(i: plat.Idx): int {\n    return int(i)\n}\n")
	good := write("good.mk", "export Good(n: int): int {\n    return n\n}\n")
	s, err := NewSession(Config{Root: dir, Target: types.X86_64Windows})
	if err != nil {
		t.Fatal(err)
	}
	ov := &overlay{files: map[string]string{}, base: os.ReadFile}
	check := func() (Result, *Session, error) {
		cfg := s.cfg
		cfg.ReadFile, cfg.keepSubjectSyntax, cfg.ReleaseFront, cfg.LazyStd = ov.read, true, true, true
		ns, err := NewSession(cfg)
		if err != nil {
			return Result{}, nil, err
		}
		return ns.Check(), ns, nil
	}
	r := &canonicalRun{s: s, ov: ov, check: check, changed: map[string]bool{bad: true, good: true}, refused: map[string]bool{}}
	if err := r.clean(); err != nil || len(r.res.Report.Diags) > 0 {
		t.Fatalf("%v\n%s", err, diagLines(r.res))
	}
	before := ov.snapshot()
	// u16(i) takes a u8 and refuses an i64.
	ov.files[bad] = strings.Replace(before[bad], "return int(i)", "return int(u16(i))", 1)
	ov.files[good] = strings.Replace(before[good], "return n", "return n + 0", 1)
	r.cur = nil
	rounds := []FixRound{{Phase: "x", Applied: []AppliedFix{{At: "bad", path: bad}, {At: "good", path: good}}}}
	rounds, notes, err := r.proveTargets(rounds, before)
	if err != nil {
		t.Fatal(err)
	}
	if ov.files[bad] != before[bad] || ov.files[good] == before[good] || r.changed[bad] || !r.changed[good] {
		t.Errorf("files after: %q %q %v", ov.files[bad], ov.files[good], r.changed)
	}
	if len(rounds) != 1 || len(rounds[0].Applied) != 1 || rounds[0].Applied[0].At != "good" {
		t.Errorf("rounds %+v", rounds)
	}
	if len(notes) != 1 || !strings.Contains(notes[0], "its rewrite does not check for ") || !strings.Contains(notes[0], "-linux") {
		t.Errorf("notes %q", notes)
	}
}

// TestCanonicalStdTargets: --std rewrites the files of the module the target
// selects, by its name (std.sys is another directory on each), test blocks
// included.
func TestCanonicalStdTargets(t *testing.T) {
	t.Parallel()
	const text = "ZzPick(xs: []u8, i: u32): u8 {\n    return xs[int(i)]\n}\n"
	const testText = "test \"zz pick\" {\n    xs := [1, 2]\n    i: u8 = 1\n    Assert(xs[int(i)] == 2)\n}\n"
	dir := copyStd(t, map[string]string{"sys/windows/zz.mk": text, "free/sys/zz.mk": text, "sys/linux/tests_zz.mk": testText}, nil)
	cache := t.TempDir()
	for _, tc := range []struct {
		target types.Target
		file   string
		want   string
	}{
		{types.X86_64Windows, "sys/windows/zz.mk", "return xs[i]\n"},
		{types.X86_64Freestanding, "free/sys/zz.mk", "return xs[i]\n"},
		{types.X86_64Linux, "sys/linux/tests_zz.mk", "Assert(xs[i] == 2)\n"},
	} {
		res, err := fixDir(t, Config{StdTests: "std.sys", StdDir: dir, CacheDir: cache, Target: tc.target}, FixOptions{})
		if err != nil || res.Stopped != "clean" {
			t.Fatalf("%s: %v %+v", tc.target.Name, err, res)
		}
		b, _ := os.ReadFile(filepath.Join(dir, filepath.FromSlash(tc.file)))
		if !strings.Contains(string(b), tc.want) {
			t.Errorf("%s: %s:\n%s", tc.target.Name, tc.file, b)
		}
	}
}

// TestProveByDeclaration: of many edits the wrong ones are found by the
// declaration their error is in, with far fewer rechecks than edits, also when
// an early phase's error hides the others, and an error in a declaration
// without an edit is still traced to its cause.
func TestProveByDeclaration(t *testing.T) {
	t.Parallel()
	const n = 64
	text, starts := "", []uint32{}
	for range n {
		starts = append(starts, uint32(len(text)))
		text += "ok\n"
	}
	// An edit puts one letter over a line's first: g is good, t a type error,
	// p a parse error, x an error in the last declaration.
	letters := strings.Repeat("g", n)
	set := func(i int, c string) { letters = letters[:i] + c + letters[i+1:] }
	set(5, "t")
	set(20, "p")
	set(40, "x")
	set(n-1, " ")
	ov := &overlay{files: map[string]string{"a": text}, seen: map[string]bool{"a": true}}
	checks := 0
	r := &canonicalRun{ov: ov, refused: map[string]bool{}}
	var cands []fixCand
	for i := range n - 1 {
		cands = append(cands, fixCand{path: "a", edits: []diag.Edit{{Span: source.Span{Start: starts[i], End: starts[i] + 1}, Text: letters[i : i+1]}}})
	}
	pv := &prover{r: r, text: ov.snapshot(), items: itemIndex{"a": starts}, want: map[itemRef]bool{}, queue: map[itemRef][][]fixCand{}, at: -1}
	pv.recheck = func(set []fixCand) (map[itemRef]bool, bool, error) {
		checks++
		ov.restore(pv.text)
		ov.apply(set)
		bad := map[itemRef]bool{}
		for _, c := range "ptx" {
			for i, s := range starts {
				if ov.files["a"][s] == byte(c) {
					if c == 'x' {
						i = n - 1
					}
					bad[itemRef{"a", i}] = true
				}
			}
			if len(bad) > 0 {
				break
			}
		}
		return bad, false, nil
	}
	var refs []itemRef
	for i, c := range cands {
		ref := itemRef{"a", i}
		refs = append(refs, ref)
		pv.queue[ref] = [][]fixCand{{c}}
	}
	if err := pv.solve(refs); err != nil {
		t.Fatal(err)
	}
	ov.restore(pv.text)
	ov.apply(pv.kept)
	want := ""
	for i := range n {
		switch letters[i] {
		case 'g':
			want += "gk\n"
		default:
			want += "ok\n"
		}
	}
	if ov.files["a"] != want {
		t.Errorf("kept %d of %d", len(pv.kept), len(cands))
	}
	if checks > 20 {
		t.Errorf("%d rechecks", checks)
	}
}

// TestCanonicalLayout: the last round lays out every file of the package, the
// manifest included, and keeps the comments.
func TestCanonicalLayout(t *testing.T) {
	t.Parallel()
	dir := writeTree(t, map[string]string{
		"pkg.mk": "const Package = pkg.Package(\n  name: \"p\", // kept\n  mk: \"0.16\",\n)\n",
		"lib.mk": "export Get(n: int): int {\n  return n // kept too\n}\n",
	})
	res, err := fixDir(t, Config{Root: dir}, FixOptions{})
	if err != nil || len(res.Rounds) != 1 || res.Rounds[0].Phase != layoutPhase || len(res.Rounds[0].Applied) != 2 || len(res.Files) != 2 {
		t.Fatalf("%v %+v", err, res)
	}
	for name, want := range map[string]string{"pkg.mk": "    name: \"p\", // kept\n", "lib.mk": "    return n // kept too\n"} {
		b, err := os.ReadFile(filepath.Join(dir, name))
		if err != nil {
			t.Fatal(err)
		}
		wantLines(t, string(b), want)
		if again, err := Format(filepath.Join(dir, name), b); err != nil || string(again) != string(b) {
			t.Errorf("%s: mk fmt changes it again: %v", name, err)
		}
	}
}

// TestCanonicalNotCheckedFor: a target with errors of its own before the run
// proves nothing, which a note says; the rewrite stays.
func TestCanonicalNotCheckedFor(t *testing.T) {
	t.Parallel()
	sel := func(os, dir string) string {
		return "        pkg.Select(os: \"" + os + "\", modules: [pkg.Module(name: \"plat\", dir: \"" + dir + "\")]),\n"
	}
	dir := writeTree(t, map[string]string{
		"pkg.mk":         "const Package = pkg.Package(\n    name: \"p\",\n    targets: [\n" + sel("windows", "plat/w") + sel("linux", "plat/l") + "    ],\n)\n",
		"plat/w/plat.mk": "export const N = 1\n",
		"plat/l/plat.mk": "export const N: int = \"one\"\n",
		"lib.mk":         "import plat\n\nexport Get(xs: []int, i: u8): int {\n    return xs[int(i)] + plat.N\n}\n",
	})
	res, err := fixDir(t, Config{Root: dir, Target: types.X86_64Windows}, FixOptions{})
	if err != nil || res.Stopped != "clean" {
		t.Fatalf("%v %+v", err, res)
	}
	if n := strings.Join(res.Final.Notes, "\n"); !strings.Contains(n, "note: not checked for ") || !strings.Contains(n, "x86_64-linux") {
		t.Errorf("notes %q", n)
	}
	b, _ := os.ReadFile(filepath.Join(dir, "lib.mk"))
	wantLines(t, string(b), "    return xs[i] + plat.N\n")
}

// TestRaiseNeedsAVersion: --mk has nothing to raise without a manifest, or in
// one that names no `mk`.
func TestRaiseNeedsAVersion(t *testing.T) {
	t.Parallel()
	const src = "export Get(n: int): int {\n    return n\n}\n"
	dir := writeTree(t, map[string]string{"p/pkg.mk": "const Package = pkg.Package(name: \"p\")\n", "p/lib.mk": src, "one.mk": src})
	for _, tc := range []struct{ root, want string }{{"p", "names no `mk`"}, {"one.mk", "there is none here"}} {
		if _, err := fixDir(t, Config{Root: filepath.Join(dir, tc.root)}, FixOptions{Mk: "0.16"}); err == nil || !strings.Contains(err.Error(), tc.want) {
			t.Errorf("%s: %v, want %q", tc.root, err, tc.want)
		}
	}
}

func TestStdPathHint(t *testing.T) {
	t.Parallel()
	for _, tc := range []struct{ path, want string }{
		{"std.text", "mk fix --std std.text"},
		{"../../std", "mk fix --std std"},
		{"../../std/http", "mk fix --std std.http"},
		{"../../std/http/parse.mk", "mk fix --std std.http"},
		{"../../tests", ""},
		{"nosuch.mk", ""},
	} {
		err := StdPathHint(tc.path, nil)
		if tc.want == "" && err != nil || tc.want != "" && (err == nil || !strings.HasSuffix(err.Error(), tc.want)) {
			t.Errorf("%s: %v, want %q", tc.path, err, tc.want)
		}
	}
}

// TestCanonicalFormatsPerTarget: a function whose body may be another for
// another target, in a selected module, behind one or written by a gen line,
// is never taken for one that only formats, under whichever target the fix
// runs.
func TestCanonicalFormatsPerTarget(t *testing.T) {
	t.Parallel()
	const sig = "Put[A: Fields[Format] + Plain](sys: &System, const f: str, args: A): WriteError!void {\n"
	const formats, counts = "    try sys.Print(f, args)\n", "    try sys.Print(f, args)\n    try sys.Print(\"{n}\\n\", (n: SizeOf[A]()))\n"
	const main = `import plat
import src.near
import src.wrap
import src.gens

gen gens.Log()

struct R {
    line: int
}

export error Gone
export error Lost(at: int)

export Main(sys: &System): WriteError!void {
    r := R(line: 3)
    try plat.Put(sys, "{line} {b}\n", (line: r.line, b: r.line))
    try wrap.Put(sys, "{line} {b}\n", (line: r.line, b: r.line))
    try Made(sys, "{line} {b}\n", (line: r.line, b: r.line))
    try near.Put(sys, "{line} {b}\n", (line: r.line, b: r.line))
}

export Tell(sys: &System, e: Gone | Lost): WriteError!void {
    match e {
        Gone { try plat.Put(sys, "failed: Gone\n", ()) }
        Lost(at) { try plat.Put(sys, "failed: Lost(at: {at})\n", (at)) }
    }
}
`
	files := map[string]string{
		"pkg.mk": `const Package = pkg.Package(
    name: "p",
    mk: "0.16",
    bins: [pkg.Bin(name: "p", root: "src/main")],
    targets: [
        pkg.Select(os: "windows", modules: [pkg.Module(name: "plat", dir: "plat/w")]),
        pkg.Select(os: "linux", modules: [pkg.Module(name: "plat", dir: "plat/l")]),
    ],
)
`,
		"plat/w/plat.mk":   "export " + sig + counts + "}\n",
		"plat/l/plat.mk":   "export " + sig + formats + "}\n",
		"src/near/near.mk": "export " + sig + formats + "}\n",
		"src/wrap/wrap.mk": "import plat\n\nexport " + sig + "    try plat.Put(sys, f, args)\n}\n",
		"src/gens/gens.mk": "export Log(g: mut Gen) {\n    if Target.os == .Windows {\n        g.Emit(quote {\n" +
			strings.Replace(sig, "Put", "Made", 1) + counts + "}\n        })\n    } else {\n        g.Emit(quote {\n" +
			strings.Replace(sig, "Put", "Made", 1) + formats + "}\n        })\n    }\n}\n",
		"src/main/main.mk": main,
	}
	for _, tgt := range []types.Target{types.X86_64Windows, types.X86_64Linux} {
		dir := t.TempDir()
		for name, text := range files {
			p := filepath.Join(dir, filepath.FromSlash(name))
			if err := os.MkdirAll(filepath.Dir(p), 0o755); err != nil {
				t.Fatal(err)
			}
			if err := os.WriteFile(p, []byte(text), 0o644); err != nil {
				t.Fatal(err)
			}
		}
		res, err := fixDir(t, Config{Root: dir, Target: tgt}, FixOptions{})
		if err != nil || res.Stopped != "clean" {
			t.Fatalf("%s: %v %+v", tgt.Name, err, res)
		}
		b, _ := os.ReadFile(filepath.Join(dir, "src", "main", "main.mk"))
		wantLines(t, string(b),
			`        plat.Put(sys, "{line} {b}\n", (line: r.line, b: r.line))`+"\n",
			`        wrap.Put(sys, "{line} {b}\n", (line: r.line, b: r.line))`+"\n",
			`        Made(sys, "{line} {b}\n", (line: r.line, b: r.line))`+"\n",
			`        near.Put(sys, "{r.line} {r.line}\n")`+"\n",
			`        Gone { try plat.Put(`)
	}
}
