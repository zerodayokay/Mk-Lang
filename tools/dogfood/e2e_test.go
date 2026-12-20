// Why: the harness's parts can each pass alone while list, run and cover
// fail together against a real mk; this runs them all.
// What: end-to-end tests of list, run and cover on a throwaway dogfood in a
// temporary directory, never under Dogfoods/.
// How: mk is built from ./cmd/mk and the program for the host target in dev;
// its cases pass, fail and are skipped by -changed. Linux and QEMU runs are
// not started here (they need the WSL lock and QEMU).

package main

import (
	"bytes"
	"encoding/json"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"testing"
)

const e2ePkg = `const Package = pkg.Package(
    name: "hello",
    bins: [pkg.Bin(name: "hello", root: "src", link_script: "", cpu: "", subsystem: "console"), pkg.Bin(name: "client", root: "client", link_script: "", cpu: "", subsystem: "console")],
    deps: [],
    c_sources: [],
    c_imports: [],
    asm_sources: [],
    targets: [],
    unsafe_modules: [],
    links: [],
)
`

const e2eMain = `import std.hash
import std.math
import std.proc

export Main(sys: &System): (WriteError | OutOfMemory)!void {
    var out := sys.Stdout()
    if sys.args.Len() > 1 && sys.args[1] == "fail" {
        var e := sys.Stderr()
        try Print(mut e, "hello: failing on purpose\n", ())
        try e.Flush()
        proc.Exit(3)
    }
    for i in 1..sys.args.Len() {
        try Print(mut out, "arg {a}\n", (a: sys.args[i]))
    }
    var lengths := List[int].New(sys.arena)
    try lengths.Push(sys.args.Len())
    Assert(lengths.Len() == 1)
    s := "  hi there  ".Trim()
    c := hash.Crc32(s.AsBytes())
    try Print(mut out, "{s} {c}\n", (s: s, c: c))
}

test "min" {
    Assert(math.Min(1, 2) == 1)
}
`

// e2eClient is a second bin that no case runs: math.Max has a body
// only there.
const e2eClient = `import std.math

export Main(sys: &System): (WriteError | OutOfMemory)!void {
    var out := sys.Stdout()
    x := math.Max(sys.args.Len(), 3)
    try Print(mut out, "{x}\n", (x: x))
}
`

// e2ePad brings the dogfood to the minimum of 800 lines.
func e2ePad() string {
	var b strings.Builder
	for i := range 800 {
		fmt.Fprintf(&b, "const Pad%d: int = %d\n", i, i)
	}
	return b.String()
}

const e2eReadme = "# hello\n\n## Section 18 lines\n\n```text\nstr.Trim(self): str\n// std.hash\nhash.Crc32(data: []u8): u32\n```\n"

var (
	sharedMkOnce sync.Once
	sharedMkDir  string
	sharedMkExe  string
	sharedMkSkip string
	sharedMkErr  string
)

// buildMk builds ./cmd/mk once per test binary (or reuses MK_TEST_EXE) and
// skips when it has no LLVM toolchain.
func buildMk(t *testing.T, _ string) string {
	t.Helper()
	if testing.Short() {
		t.Skip("-short: builds mk and a program")
	}
	sharedMkOnce.Do(func() {
		mk := os.Getenv("MK_TEST_EXE")
		if mk == "" {
			d, err := os.MkdirTemp("", "mk-dogfood-mk-")
			if err != nil {
				sharedMkErr = err.Error()
				return
			}
			sharedMkDir = d
			mk = filepath.Join(d, "mk"+exeSuffix())
			cmd := exec.Command("go", "build", "-o", mk, "./cmd/mk")
			cmd.Dir = filepath.Join("..", "..")
			if out, err := cmd.CombinedOutput(); err != nil {
				sharedMkErr = fmt.Sprintf("go build ./cmd/mk: %v\n%s", err, out)
				return
			}
		}
		if out, err := exec.Command(mk, "version").CombinedOutput(); err != nil || !bytes.Contains(out, []byte("clang")) {
			sharedMkSkip = fmt.Sprintf("mk version finds no LLVM toolchain (clang): %v %s", err, out)
			return
		}
		sharedMkExe = mk
	})
	if sharedMkErr != "" {
		t.Fatal(sharedMkErr)
	}
	if sharedMkSkip != "" {
		t.Skip(sharedMkSkip)
	}
	return sharedMkExe
}

func TestEndToEnd(t *testing.T) {
	t.Parallel()
	tmp := t.TempDir()
	mk := buildMk(t, tmp)
	dogs := filepath.Join(tmp, "Dogfoods")
	work := filepath.Join(tmp, "work")
	d := filepath.Join(dogs, "hello")
	write(t, d, map[string]string{
		"pkg.mk":          e2ePkg,
		"src/main.mk":     e2eMain,
		"src/pad.mk":      e2ePad(),
		"client/main.mk":  e2eClient,
		"README.md":       e2eReadme,
		"cases/args.args": "one\ntwo words\n$CASES/x.txt\n",
		"cases/args.out":  "arg one\narg two words\narg $CASES/x.txt\nhi there 3819140844\n",
		"cases/fail.args": "fail\n",
		"cases/fail.err":  "hello: failing on purpose\n",
		"cases/fail.code": "3\n",
		"cases/sim.sim":   "seeds 1..2\n",
		"cases/sim.out":   "arg --seed\narg $SEED\nhi there 3819140844\n",
		"cases/bench.out": "hi there 3819140844\n",
		"cases/wrong.out": "hello\n",
	})
	target := targetWindows
	if runtime.GOOS != "windows" {
		target = targetLinux
	}
	common := []string{"-dir", dogs, "-work", work, "-mk", mk}
	var out bytes.Buffer
	if code := run(append([]string{"list"}, common...), &out, &out); code != 0 || !strings.Contains(out.String(), "hello: 827 lines; bins hello client") ||
		!strings.Contains(out.String(), "std.hash | hash.Crc32(data: []u8): u32") {
		t.Fatalf("list: exit %d\n%s", code, out.String())
	}
	runArgs := append([]string{"run", "-target", target, "-profile", "dev"}, common...)
	out.Reset()
	if code := run(runArgs, &out, &out); code != 1 {
		t.Fatalf("run with a wrong case: exit %d, want 1\n%s", code, out.String())
	}
	rep := readReport(t, filepath.Join(work, "dogfood-last.json"))
	got := map[string]string{}
	for _, c := range rep.Dogfoods[0].Runs[0].Cases {
		got[c.Name] = c.Status
		if c.Name == "wrong" && (len(c.Diffs) == 0 || !strings.Contains(c.Diffs[0], "stdout differs")) {
			t.Errorf("wrong: diffs %q", c.Diffs)
		}
		if c.Name == "sim" && c.Seeds != 2 {
			t.Errorf("sim: %d seeds, want 2", c.Seeds)
		}
	}
	want := map[string]string{"args": "pass", "fail": "pass", "sim": "pass", "bench": "pass", "wrong": "fail"}
	for n, s := range want {
		if got[n] != s {
			t.Errorf("case %s: %s, want %s\n%s", n, got[n], s, out.String())
		}
	}
	if len(rep.Bench) != 1 || rep.Bench[0].Dogfood != "hello" {
		t.Errorf("bench %+v", rep.Bench)
	}
	if err := os.Remove(filepath.Join(d, "cases", "wrong.out")); err != nil {
		t.Fatal(err)
	}
	out.Reset()
	if code := run(runArgs, &out, &out); code != 0 {
		t.Fatalf("run: exit %d\n%s", code, out.String())
	}
	out.Reset()
	if code := run(append(runArgs, "-changed"), &out, &out); code != 0 || !strings.Contains(out.String(), "unchanged since its last pass") {
		t.Fatalf("run -changed after a pass: exit %d\n%s", code, out.String())
	}
	write(t, d, map[string]string{"cases/args.in": "touched\n"})
	out.Reset()
	if code := run(append(runArgs, "-changed"), &out, &out); code != 0 || strings.Contains(out.String(), "unchanged since") {
		t.Fatalf("run -changed after a change: exit %d\n%s", code, out.String())
	}
	cov := filepath.Join(tmp, "COVERAGE.md")
	out.Reset()
	if code := run(append([]string{"cover", "-target", target, "-coverage", cov}, common...), &out, &out); code != 1 {
		t.Fatalf("cover: exit %d, want 1 (most lines are gaps)\n%s", code, out.String())
	}
	b, err := os.ReadFile(cov)
	if err != nil {
		t.Fatal(err)
	}
	// The references come from mk query uses, so a line the
	// program only reaches through std is not referenced.
	if !strings.Contains(string(b), "- Static references: mk query uses --json.\n") {
		t.Errorf("COVERAGE.md does not take its references from mk query uses:\n%s", b[:min(len(b), 1200)])
	}
	if strings.Contains(string(b), "references are unknown") {
		t.Error("COVERAGE.md has lines whose references are unknown")
	}
	for _, row := range []string{"| `str.Trim(self): str` | hello | ", "| `hash.Crc32(data: []u8): u32` | hello | "} {
		i := strings.Index(string(b), row)
		if i < 0 {
			t.Errorf("COVERAGE.md has no row %q", row)
			continue
		}
		if l := string(b[i:]); !strings.Contains(l[:strings.IndexByte(l, '\n')], "covered (executed)") {
			t.Errorf("row %q is not executed: %s", row, l[:strings.IndexByte(l, '\n')])
		}
	}
	// Lowering can inline this leaf before codegen has inserted the
	// entry counter. An executed call must leave positive evidence.
	if got := coverRow(t, string(b), "List[T].Len(&self): int"); got != "covered (executed)" {
		t.Errorf("List.Len: %q, want an observed entry", got)
	}
	// No case starts client, and only a test calls math.Min.
	for line, verdict := range map[string]string{
		"math.Max[T: Ord + Plain](a: T, b: T): T": "gap: referenced, not executed by any case",
		"math.Min[T: Ord + Plain](a: T, b: T): T": "gap: referenced only by tests or generated code",
	} {
		if got := coverRow(t, string(b), line); got != verdict {
			t.Errorf("%s: %q, want %q", line, got, verdict)
		}
	}
}

func readReport(t *testing.T, path string) *Report {
	t.Helper()
	b, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	var r Report
	if err := json.Unmarshal(b, &r); err != nil {
		t.Fatal(err)
	}
	if len(r.Dogfoods) != 1 || len(r.Dogfoods[0].Runs) != 1 {
		t.Fatalf("report: %+v", r)
	}
	return &r
}

// Resolution can select different modules under one import. Query each
// requested target, including a cross-target-only run, with shared sites
// appearing once. No target program runs here.
func TestStaticRefsPerTarget(t *testing.T) {
	t.Parallel()
	tmp := t.TempDir()
	dir := filepath.Join(tmp, "consumer")
	write(t, dir, map[string]string{
		"pkg.mk": `const Package = pkg.Package(
    name: "consumer",
    bins: [pkg.Bin(name: "consumer", root: "src/main", subsystem: "console")],
    targets: [
        pkg.Select(os: "windows", modules: [pkg.Module(name: "plat", dir: "src/windows")]),
        pkg.Select(os: "linux", modules: [pkg.Module(name: "plat", dir: "src/linux")]),
    ],
)
`,
		"src/main/main.mk": `import plat
import std.hash

export Main(sys: &System) {
    _ = sys
    _ = hash.Xx("shared".AsBytes())
    _ = plat.Check()
}
`,
		"src/linux/check.mk":   "import std.hash\nexport Check(): u32 { return hash.Crc32(\"linux\".AsBytes()) }\n",
		"src/windows/check.mk": "import std.hash\nexport Check(): u32 { return hash.Crc32c(\"windows\".AsBytes()) }\n",
	})
	h := newHarness(&bytes.Buffer{})
	h.mk = buildMk(t, tmp)
	h.work = filepath.Join(tmp, "work")
	for _, tt := range []struct {
		targets        []string
		linux, windows int
	}{
		{[]string{targetLinux}, 1, 0},
		{[]string{targetWindows}, 0, 1},
		{[]string{targetWindows, targetLinux}, 1, 1},
	} {
		h.targets = tt.targets
		uses, err := h.staticRefs(&Dogfood{Dir: dir})
		if err != nil {
			t.Fatal(err)
		}
		counts := map[string]int{}
		for _, u := range uses {
			counts[u.Item] += len(u.Sites)
			if u.Item == "std.hash.Xx" && len(u.ByTarget) != len(tt.targets) {
				t.Errorf("shared sites %v for %v", u.ByTarget, tt.targets)
			}
			if u.Item == "std.hash.Crc32" && len(u.ByTarget[targetLinux]) != 1 {
				t.Errorf("Linux sites %v", u.ByTarget)
			}
			if u.Item == "std.hash.Crc32c" && len(u.ByTarget[targetWindows]) != 1 {
				t.Errorf("Windows sites %v", u.ByTarget)
			}
		}
		if counts["std.hash.Crc32"] != tt.linux || counts["std.hash.Crc32c"] != tt.windows || counts["std.hash.Xx"] != 1 {
			t.Errorf("targets %v resolved %v", tt.targets, counts)
		}
	}
}
