// Why: the Mk fuzz scan and the apidiff step decide what the gate runs and
// fails on, from text and JSON.
// What: tests of mkFuzzTargets (on files and on the tree), fuzzArgv,
// apidiffBreaking, namesItem, apidiffVerdict and extractStd.
// How: writes small trees and a scratch git repository under t.TempDir().

package main

import (
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"
)

func writeGateFiles(t *testing.T, root string, files map[string]string) {
	t.Helper()
	for p, text := range files {
		full := filepath.Join(root, filepath.FromSlash(p))
		if err := os.MkdirAll(filepath.Dir(full), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(full, []byte(text), 0o644); err != nil {
			t.Fatal(err)
		}
	}
}

func TestGateMkFuzzTargets(t *testing.T) {
	t.Parallel()
	root := t.TempDir()
	writeGateFiles(t, root, map[string]string{
		"pkgs/parser/pkg.mk":                   "pkg.Package()\n",
		"pkgs/parser/src/lex.mk":               "import std.testing\n\ntest \"lex { }\" {\n    // }\n    testing.Fuzz(Lex)\n}\n\ntest \"plain\" {\n    Assert(true)\n}\n\ntest \"bench\" {\n    testing.Bench(B)\n}\n",
		"tools/one/main.mk":                    "test \"one\" { testing.Fuzz(F) }\n",
		"tools/one/testdata/x.mk":              "test \"hidden\" { testing.Fuzz(F) }\n",
		"tools/none/main.mk":                   "test \"none\" { Assert(true) }\n",
		"tools/cmt/main.mk":                    "test \"mention\" {\n    // testing.Fuzz(F) is only named here\n    x := \"testing.Fuzz(F)\"\n}\n// test \"ghost\" { testing.Fuzz(F) }\n",
		"tests/conformance/rules/D1_accept.mk": "test \"unit\" { testing.Fuzz(F) }\n",
		".hidden/main.mk":                      "test \"dot\" { testing.Fuzz(F) }\n",
	})
	got, err := mkFuzzTargets(root, func(string) bool { return true })
	if err != nil {
		t.Fatal(err)
	}
	want := []fuzzTarget{{pkg: "./pkgs/parser", name: "lex { }", mk: true}, {pkg: "./tools/one", name: "one", mk: true}}
	if !slices.Equal(got, want) {
		t.Errorf("targets %v, want %v", got, want)
	}
	g := &gate{root: root, goExe: "go", fuzzTime: 5 * time.Minute}
	if argv := strings.Join(g.mkFuzzArgv(want[0]), " "); argv != "go run ./cmd/mk test --strict --show-output --fuzz=lex { } --fuzztime 5m0s ./pkgs/parser" {
		t.Errorf("argv %s", argv)
	}
	aff := mkAffected([]string{"./pkgs/parser", "./tools/one"}, []string{"pkgs/parser/src/lex.mk", "internal/x.go"}, false)
	if !aff["./pkgs/parser"] || aff["./tools/one"] {
		t.Errorf("affected %v", aff)
	}
	if aff = mkAffected([]string{"./tools/one"}, nil, true); !aff["./tools/one"] {
		t.Error("a ./cmd/mk change affects every Mk target")
	}
	d1, err := mkDirDigest(filepath.Join(root, "pkgs", "parser"))
	if err != nil {
		t.Fatal(err)
	}
	writeGateFiles(t, root, map[string]string{"pkgs/parser/testdata/fuzz/lex { }/seed": "x"})
	if d2, _ := mkDirDigest(filepath.Join(root, "pkgs", "parser")); d2 == d1 {
		t.Error("a new corpus file leaves the digest unchanged")
	}
}

func TestGateMkFuzzEvidence(t *testing.T) {
	const good = "    fuzz: 24 calls in 1s, 0 failing runs, 0 inputs saved\n"
	for _, tc := range []struct {
		output string
		calls  int64
		saved  string
		status int
		pass   bool
	}{
		{good, 24, "", 0, true},
		{"    fuzz: 1 call in 1s, 0 failing runs, 0 inputs saved\n", 1, "", 0, true},
		{"    fuzz: 0 calls in 1s, 0 failing runs, 0 inputs saved\n", 0, "", 0, false},
		{"    fuzz: 9223372036854775808 calls in 1s, 0 failing runs, 0 inputs saved\n", 0, "", 0, false},
		{"1 passed, 0 failed\n", 0, "", 0, false},
		{"mk test: no tests selected\n", 0, "", 1, false},
		{good, 24, "", 1, false},
		{"seed 7: mismatch after 2 calls: saved testdata/fuzz/sample/x\n    fuzz: 2 calls in 1s, 1 failing run, 1 input saved\n", 2, filepath.Join("R", "std", "testdata", "fuzz", "sample", "x"), 1, false},
		{good + good, 48, "", 0, true},
		{good + "    fuzz: 0 calls in 1s, 0 failing runs, 0 inputs saved\n", 24, "", 0, false},
	} {
		g, _ := fakeGate(t, "quick", func([]string) (string, int) { return tc.output, tc.status })
		ok := g.fuzzOneMk(fuzzTarget{pkg: "./std/text", name: "sample", mk: true})
		s := g.rep.Steps[0]
		if ok != tc.pass || s.Fuzz.Execs != tc.calls || s.Fuzz.Crasher != tc.saved || !strings.Contains(s.Command, filepath.Join("R", "std")) {
			t.Errorf("output %q: ok %v, command %q, result %+v", tc.output, ok, s.Command, s.Fuzz)
		}
	}
	g, _ := fakeGate(t, "quick", func([]string) (string, int) {
		return "seed 1: panic after 1 call: saved testdata/fuzz/one target/abc\n", 1
	})
	if g.fuzzOneMk(fuzzTarget{pkg: "./kits/x", name: "one target", mk: true}) || g.rep.Steps[0].Fuzz.Crasher != filepath.Join("R", "kits", "x", "testdata", "fuzz", "one target", "abc") {
		t.Errorf("Kit failure: %+v", g.rep.Steps[0])
	}
}

func TestGateStdFuzzModule(t *testing.T) {
	t.Parallel()
	root := t.TempDir()
	writeGateFiles(t, root, map[string]string{
		"std/pkg.mk": "pkg.Package()",
		"std/a/b/tests.mk": `const history = """
test "fake"
"""
test "history" (sys: &System) { testing.FuzzSys(sys, F) }
test "comment" { // testing.FuzzSys(sys, F)
    Assert(true)
}
test "string" { _ = "testing.FuzzSys(sys, F)" }
test "longer" { testing.FuzzSystem(sys, F) }`,
		"kits/x/pkg.mk": `test "kit" { testing.Fuzz(F) }`,
	})
	g := &gate{root: root, goExe: "go", only: []string{"./std"}, fuzzTime: time.Minute}
	got, err := mkFuzzTargets(root, g.selected)
	if err != nil || !slices.Equal(got, []fuzzTarget{{pkg: "./std/a/b", name: "history", mk: true}}) {
		t.Fatalf("targets %v, err %v", got, err)
	}
	args := "test --strict --show-output --fuzz=history --fuzztime 1m0s --std std.a.b"
	if argv := strings.Join(g.mkFuzzArgv(got[0]), " "); argv != "go run ../cmd/mk "+args {
		t.Errorf("argv %s", argv)
	}
	g.mkExe = "mk"
	if argv := strings.Join(g.mkFuzzArgv(got[0]), " "); argv != "mk "+args {
		t.Errorf("argv %s", argv)
	}
	writeGateFiles(t, root, map[string]string{
		"std/testing/tests.mk": `test "fuzz_local" { Fuzz(F) }
test "fuzz_system" (sys: &System) { FuzzSys(sys, F) }
test "self" { Fuzz(Never) }
test "self_sys" (sys: &System) { FuzzSys(sys, Never) }`,
		"std/other/tests.mk": `test "fuzz_other" { Fuzz(F) }`,
	})
	g.only = []string{"./std/testing"}
	got, err = mkFuzzTargets(root, g.selected)
	want := []fuzzTarget{{pkg: "./std/testing", name: "fuzz_local", mk: true}, {pkg: "./std/testing", name: "fuzz_system", mk: true}}
	if err != nil || !slices.Equal(got, want) {
		t.Fatalf("module selection: got %v, want %v, error %v", got, want, err)
	}
}

func TestGateMkFuzzName(t *testing.T) {
	t.Parallel()
	root := t.TempDir()
	writeGateFiles(t, root, map[string]string{"kit/main.mk": `test "quote \" \\ \x41" { testing.FuzzSys(sys, F) }`})
	got, err := mkFuzzTargets(root, func(string) bool { return true })
	if err != nil || !slices.Equal(got, []fuzzTarget{{pkg: "./kit", name: `quote " \ A`, mk: true}}) {
		t.Fatalf("escaped name: got %v, error %v", got, err)
	}
	writeGateFiles(t, root, map[string]string{"kit/main.mk": `test "" { testing.FuzzSys(sys, F) }`})
	if _, err := mkFuzzTargets(root, func(string) bool { return true }); err == nil {
		t.Error("an empty --fuzz name selects plain mode")
	}
}

func TestGateMkFuzzSelection(t *testing.T) {
	g, _ := fakeGate(t, "quick", stepAnswer)
	g.root = t.TempDir()
	g.skip["test"], g.skip["linux"], g.skip["timing"] = true, true, true
	g.only = []string{"./std/a", "./std/missing"}
	writeGateFiles(t, g.root, map[string]string{
		"std/pkg.mk":     "pkg.Package()",
		"std/a/tests.mk": `test "one" { testing.FuzzSys(sys, F) }`,
	})
	g.fuzzSteps()
	if s := g.rep.Steps[0]; s.Status != "fail" || !strings.Contains(s.Reason, "./std/missing") {
		t.Errorf("a missing module must fail fuzz selection: %+v", s)
	}
}

func TestGateStdFuzzDigest(t *testing.T) {
	t.Parallel()
	root := t.TempDir()
	g := &gate{root: root, depsCache: map[string][]string{"./cmd/mk": {"./cmd/mk", "./std"}}}
	writeGateFiles(t, root, map[string]string{"std/testing/tests.mk": "test"})
	const seed = "std/testdata/fuzz/fuzz_textcase_bytes/seed"
	owner := g.owner(seed, map[string]string{filepath.Join(root, "std"): "./std"})
	if owner != "./std" {
		t.Fatalf("corpus owner = %q", owner)
	}
	digests := map[string]string{"./cmd/mk": "compiler", owner: "before"}
	before, err := g.mkInputDigest("./std/testing", digests)
	if err != nil {
		t.Fatal(err)
	}
	digests[owner] = "after"
	after, err := g.mkInputDigest("./std/testing", digests)
	if err != nil || before == after {
		t.Errorf("corpus change missed: %q to %q, error %v", before, after, err)
	}
}

// Check the actual child directory as well as the log's command.
func TestGateStdFuzzWorkingDir(t *testing.T) {
	g := realGate(t, t.TempDir(), t.TempDir())
	writeGateFiles(t, g.root, map[string]string{"std/go.mod": "module example.org/std\n"})
	dir := filepath.Join(g.root, "std")
	sp := spec{argv: []string{"go", "env", "GOMOD"}, dir: dir, set: []string{"GOWORK=off", "GO111MODULE=on"}}
	out, code := g.plain(g.newStep("working directory"), sp)
	if code != 0 || len(out) != 1 {
		t.Fatalf("go env GOMOD in %s: status %d, output %q", dir, code, out)
	}
	want, err := os.Stat(filepath.Join(dir, "go.mod"))
	if err != nil {
		t.Fatal(err)
	}
	got, err := os.Stat(out[0])
	if err != nil || !os.SameFile(want, got) {
		t.Fatalf("go env GOMOD in %s reported %q: %v", dir, out[0], err)
	}
}

// TestGateFuzzArgv: a go fuzz target's command, with -parallel when the
// pool sets it and -fuzzminimizetime for the targets of fuzzMinimizeTime,
// each of which is a listed untrusted-input target.
func TestGateFuzzArgv(t *testing.T) {
	t.Parallel()
	g := &gate{goExe: "go", fuzzTime: 5 * time.Minute}
	plain := strings.Join(g.fuzzArgv(fuzzTarget{pkg: "./internal/git", name: "FuzzPktLine"}, 0), " ")
	if plain != "go test -run=^$ -fuzz=^FuzzPktLine$ -fuzztime=5m0s -timeout=35m0s ./internal/git" {
		t.Errorf("argv %s", plain)
	}
	stdDefault := strings.Join(g.fuzzArgv(fuzzTarget{pkg: "./std", name: "FuzzStdUrl_Parse"}, 0), " ")
	if stdDefault != "go test -run=^$ -fuzz=^FuzzStdUrl_Parse$ -fuzzminimizetime=100x -fuzztime=5m0s -timeout=35m0s ./std" {
		t.Errorf("std argv %s", stdDefault)
	}
	capped := strings.Join(g.fuzzArgv(fuzzTarget{pkg: "./std", name: "FuzzStdHttpFields_Huffman"}, 4), " ")
	if capped != "go test -run=^$ -fuzz=^FuzzStdHttpFields_Huffman$ -parallel=4 -fuzzminimizetime=100x -fuzztime=5m0s -timeout=35m0s ./std" {
		t.Errorf("argv %s", capped)
	}
	listed := map[string]bool{}
	for _, e := range untrusted {
		for _, n := range e.targets {
			listed[untrustedPkgOf(n)+" "+n] = true
		}
	}
	for k := range fuzzMinimizeTime {
		if !listed[k] {
			t.Errorf("fuzzMinimizeTime names %q, which is no listed untrusted-input target", k)
		}
	}
}

func TestGateApidiffBreakingList(t *testing.T) {
	t.Parallel()
	// The first release has no earlier std, so nothing is announced as
	// breaking.
	if apidiffBase == "" && len(apidiffBreaking) != 0 {
		t.Errorf("no earlier release, yet the breaking list names %q", apidiffBreaking)
	}
	if !namesItem([]string{"Method.Flows"}, "std.core.Method.Flows") || namesItem([]string{"Method.Flows"}, "std.fs.Open") {
		t.Error("namesItem")
	}
	// Qualified names only: a trailing name must not list every item that
	// ends in it.
	if namesItem([]string{"Bytes"}, "std.mem.Buf.Bytes") || !namesItem([]string{"StackSize.Bytes"}, "std.core.StackSize.Bytes") ||
		!namesItem([]string{"std.net.ConnSlot.Fill"}, "std.net.ConnSlot.Fill") || namesItem([]string{"std.net.ConnSlot"}, "std.net.ConnSlot.Fill") {
		t.Error("namesItem matches by more than the qualified name")
	}
}

func TestGateApidiffVerdict(t *testing.T) {
	t.Parallel()
	listed := []string{"Method.Flows"}
	doc := []byte(`{"changes":[{"severity":"breaking","key":"std.core.Method.Flows","what":"signature","old":"a","new":"b"},` +
		`{"severity":"breaking","key":"std.fs.Open","what":"removed","old":"x","new":""},` +
		`{"severity":"compatible","key":"std.fs.New","what":"added","old":"","new":"y"}]}`)
	un, notes, err := apidiffVerdict(doc, 1, listed)
	if err != nil || len(un) != 1 || !strings.Contains(un[0], "std.fs.Open removed") || len(notes) != 3 {
		t.Errorf("verdict %q %q %v", un, notes, err)
	}
	if _, _, err := apidiffVerdict([]byte(`{"changes":[],"incomplete":true}`), 1, listed); err == nil || !strings.Contains(err.Error(), "incomplete") {
		t.Errorf("incomplete: %v", err)
	}
	if _, _, err := apidiffVerdict(nil, 2, listed); err == nil {
		t.Error("exit 2 without a document passes")
	}
	if un, _, err := apidiffVerdict([]byte(`{"changes":[]}`), 0, listed); err != nil || len(un) != 0 {
		t.Errorf("no change: %q %v", un, err)
	}
}

// TestGateApidiffExtract: extractStd writes a revision's std/ from git
// archive, in a scratch repository.
func TestGateApidiffExtract(t *testing.T) {
	t.Parallel()
	if _, err := exec.LookPath("git"); err != nil {
		t.Skip("no git")
	}
	root := t.TempDir()
	t.Cleanup(func() {
		// git marks object files read-only; make them writable before TempDir removes them on Windows.
		_ = filepath.Walk(root, func(p string, info os.FileInfo, err error) error {
			if err == nil && !info.IsDir() {
				_ = os.Chmod(p, 0o600)
			}
			return nil
		})
	})
	writeGateFiles(t, root, map[string]string{"std/core/a.mk": "export A() {}\n", "std/pkg.mk": "x\n", "other.txt": "o"})
	for _, a := range [][]string{{"init", "-q"}, {"add", "."}, {"-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", "x"}, {"tag", "v0"}} {
		cmd := exec.Command("git", a...)
		cmd.Dir = root
		if out, err := cmd.CombinedOutput(); err != nil {
			t.Fatalf("git %v: %v %s", a, err, out)
		}
	}
	g := &gate{root: root}
	dir := filepath.Join(t.TempDir(), "old")
	if err := g.extractStd("v0", dir); err != nil {
		t.Fatal(err)
	}
	if b, err := os.ReadFile(filepath.Join(dir, "std", "core", "a.mk")); err != nil || string(b) != "export A() {}\n" {
		t.Errorf("std/core/a.mk: %q %v", b, err)
	}
	if _, err := os.Stat(filepath.Join(dir, "other.txt")); err == nil {
		t.Error("a file outside std/ was extracted")
	}
}

// Each real registration must reach the gate, including the local call
// inside std.testing. Its empty-corpus self-tests must stay out.
func TestGateMkFuzzTargetsOfTheTree(t *testing.T) {
	t.Parallel()
	got, err := mkFuzzTargets(filepath.Join("..", ".."), func(string) bool { return true })
	if err != nil {
		t.Fatal(err)
	}
	want := []fuzzTarget{
		{pkg: "./kits/ecmaregex", name: "fuzz_ecmaregex_node", mk: true},
		{pkg: "./std/compress", name: "Brotli: Fuzz target", mk: true},
		{pkg: "./std/compress", name: "FuzzBrotliMem", mk: true},
		{pkg: "./std/gpu", name: "FuzzSpirvMem", mk: true},
		{pkg: "./std/testing", name: "fuzz_textcase_bytes", mk: true},
		{pkg: "./std/window", name: "fuzz_window_events", mk: true},
	}
	for _, target := range want {
		if !slices.Contains(got, target) {
			t.Errorf("missing target %+v in %v", target, got)
		}
	}
	for _, target := range got {
		if target.pkg == "./std/testing" && strings.Contains(target.name, "with no corpus") {
			t.Errorf("registered an empty-corpus self-test: %+v", target)
		}
	}
}

func TestGateLiteralFuzzName(t *testing.T) {
	t.Parallel()
	g := &gate{mkExe: "mk", fuzzTime: time.Second}
	argv := g.mkFuzzArgv(fuzzTarget{pkg: "./literal", name: "--", mk: true})
	if !slices.Contains(argv, "--fuzz=--") || slices.Contains(argv, "--") {
		t.Errorf("test name parsed as an option terminator: %q", argv)
	}
}

func TestGateSelectedStdModule(t *testing.T) {
	t.Parallel()
	g := &gate{root: t.TempDir(), mkExe: "mk", only: []string{"./std"}}
	const source = `test "sample" { testing.Fuzz(F) }`
	writeGateFiles(t, g.root, map[string]string{
		"std/pkg.mk": `const Package = pkg.Package(
    // pkg.Select(os: "never", modules: [pkg.Module(name: "decoy", dir: "pkg")])
    targets: [
        pkg.Select(os: "windows", modules: [pkg.Module(name: "sys.lc", dir: "lc/other")]),
        pkg.Select(os: "macos", modules: [pkg.Module(name: "sys.lc", dir: "lc/other")]),
        pkg.Select(os: "linux", modules: [pkg.Module(dir: "lc/other", name: "sys.lc")]),
        pkg.Select(os: "freestanding", modules: [pkg.Module(name: "sys.lc", dir: "lc/none")]),
    ],
)`,
		"std/pkg/pkg.mk":              "export struct Package {}",
		"std/pkg/tests.mk":            source,
		"std/pkg/inner/tests.mk":      source,
		"std/free/tests.mk":           source,
		"std/corpus/tests.mk":         source,
		"std/corpus/inner/tests.mk":   source,
		"std/lc/other/inner/tests.mk": source,
		"std/lc/none/inner/tests.mk":  source,
		"std/lc/other/a.mk":           source,
		"std/lc/none/b.mk":            source,
		"std/a/nested/z.mk":           source,
	})
	got, err := mkFuzzTargets(g.root, g.selected)
	want := map[string]string{"./std/a/nested": "std.a.nested", "./std/lc/other": "std.sys.lc"}
	if err != nil || len(got) != len(want) {
		t.Errorf("targets %v, error %v", got, err)
	}
	for _, target := range got {
		args := g.mkFuzzArgv(target)
		if mod := want[target.pkg]; mod == "" || !slices.Equal(args[len(args)-2:], []string{"--std", mod}) {
			t.Errorf("unexpected module for %s: %q", target.pkg, args)
		}
		delete(want, target.pkg)
	}
	if len(want) != 0 {
		t.Errorf("missing targets %v", want)
	}
	for _, pkg := range []string{"./std/lc/none", "./std/pkg", "./std/pkg/inner", "./std/corpus", "./std/corpus/inner", "./std/free", "./std/lc/other/inner", "./std/lc/none/inner"} {
		g.only = []string{pkg}
		if found, err := mkFuzzTargets(g.root, g.selected); err != nil || len(found) != 0 {
			t.Errorf("inactive target %s: %v %v", pkg, found, err)
		}
	}
}

func TestGateStdSelections(t *testing.T) {
	t.Parallel()
	data, err := os.ReadFile(filepath.Join("..", "..", "std", "pkg.mk"))
	if err != nil {
		t.Fatal(err)
	}
	for _, os := range []string{"linux", "macos", "windows"} {
		mods, err := stdFuzzSelections(string(data), os, "x86_64")
		if err != nil {
			t.Fatal(err)
		}
		if mods["./std/sys/"+os] != "std.sys" || mods["./std/free/sys"] != "" ||
			(mods["./std/linux/linux"] == "std.linux") != (os == "linux") ||
			(mods["./std/lc/macos"] == "std.sys.lc") != (os == "macos") {
			t.Errorf("%s: %v", os, mods)
		}
	}
	const manifest = `const Package = pkg.Package(targets: [
    pkg.Select(os: "linux", modules: [pkg.Module(name: "sys", dir: "x")], arch: "x86_64"),
    pkg.Select(arch: "aarch64", os: "linux", modules: [pkg.Module(name: "sys", dir: "a")]),
])`
	mods, err := stdFuzzSelections(manifest, "linux", "aarch64")
	if err != nil || len(mods) != 2 || mods["./std/x"] != "" || mods["./std/a"] != "std.sys" {
		t.Errorf("arch selection: %v %v", mods, err)
	}
	raw := strings.ReplaceAll(manifest, `arch: "aarch64"`, `arch: r"aarch64"`)
	mods, err = stdFuzzSelections(raw, "linux", "x86_64")
	if err != nil || len(mods) != 2 || mods["./std/x"] != "std.sys" || mods["./std/a"] != "" {
		t.Errorf("raw arch: %v %v", mods, err)
	}
	nonliteral := strings.ReplaceAll(manifest, `arch: "aarch64"`, `arch: HostArch`)
	for _, input := range []string{nonliteral, "targets: foo", "targets: [some]", "targets: [pkg.Select(os: host, modules: [])]", "targets: [pkg.Select(os: \"linux\", modules: [notLiteral])]"} {
		if _, err := stdFuzzSelections(input, "linux", "aarch64"); err == nil {
			t.Errorf("unrecognized selection passed: %s", input)
		}
	}
}
