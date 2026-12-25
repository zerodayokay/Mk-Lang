// Why: a failed Assert's report is what a person reads first; it must show
// the condition and both sides in dev, and leave nothing in a release binary.
//
// What: TestAssertReport, TestAssertReportRelease, TestAssertCompileTime,
// TestAssertOneDiagnostic, TestAssertPanicHook, TestAssertQueries,
// TestExpectPanicAssertText and TestFuzzSignatureAssert.
//
// How: one program with an Assert per argument count is built once per
// profile and run once per Assert; the rest judge the readers of a report
// (testing.ExpectPanic, the fuzzer's signature) on texts.

package driver

import (
	"bytes"
	"os"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"testing"

	"mk/internal/types"
)

const assertProgram = `struct P {
    name: str
}

enum Bare {
    A
    B
}

enum Loud {
    A
    B
}

impl Format for Loud {
    Format(&self, w: mut Writer): WriteError!void {
        Panic("a Format that panics")
    }
}

enum Named {
    A
    B
}

impl Format for Named {
    Format(&self, w: mut Writer): WriteError!void {
        try w.Str("two\nlines")
    }
}

Sum(xs: []int, n: int): int {
    var s := n
    for x in xs {
        s += x
    }
    return s
}

SameLen[T](xs: []T, n: int) {
    Assert(xs.Len() == n)
}

export Main(sys: &System) {
    a := [1, 2, 3]
    p := P(name: "ada \"x\"\n\t\x01\\")
    match sys.args.Len() {
        1 {
            Assert(Sum(&a, 0) == 5)
        }
        2 {
            Assert(p.name  ==  "bob") // twice the blanks
        }
        3 {
            var c := Bare.A
            Assert(c == Bare.B)
        }
        4 {
            var c := Loud.A
            Assert(c == Loud.B)
        }
        5 {
            var c := Named.A
            Assert(c == Named.B)
        }
        6 {
            Assert(a[1..].Len() > 3 && !(-a[0] == 3))
        }
        7 {
            Assert(match p.name.Len() {
                3 {
                    true
                }
                _ {
                    false
                }
            })
        }
        8 {
            Assert('\'' >= 'a')
        }
        9 {
            Assert((1.5 < Cast[f64](a[0])))
        }
        10 {
            SameLen(a[..], 4)
        }
        11 {
            Assert("0123456789012345678901234567890123456789".Len() + "0123456789012345678901234567890123456789".Len() + a[0] == Sum(&a, 90))
        }
        12 {
            Assert("h\u{e9}\u{85}\u{202e}\u{2028}\u{61c}\u{a0}\u{2070}" == "")
        }
        13 {
            Assert(sys.args.Get(99).IsSome())
        }
        _ {
            Assert(sys.args.Len() == 1)
        }
    }
}
`

func TestAssertReport(t *testing.T) {
	target := HostTarget()
	exe := mkh144Build(t, assertProgram, target, types.Dev, t.TempDir(), "assertdev")
	for i, want := range []string{
		"49:13: Sum(&a, 0) == 5\n  left:  6\n  right: 5\n",
		`52:13: p.name == "bob"` + "\n" + `  left:  "ada \"x\"\n\t\x01\\"` + "\n" + `  right: "bob"` + "\n",
		"56:13: c == Bare.B\n",
		"60:13: c == Loud.B\n",
		"64:13: c == Named.B\n  left:  two\\nlines\n  right: two\\nlines\n",
		"67:13: a[1..].Len() > 3 && !(-a[0] == 3)\n",
		"70:13: match p.name.Len() { ... }\n",
		"80:13: '\\'' >= 'a'\n  left:  '\\''\n  right: 'a'\n",
		"83:13: (1.5 < Cast[f64](a[0]))\n  left:  1.5\n  right: 1\n",
		"41:5: xs.Len() == n\n  left:  3\n  right: 4\n",
		"89:13: \"0123456789012345678901234567890123456789\".Len() + \"0123456789012345678901234567890123456789\".Len() + a[0] == Sum(&a, 90...\n  left:  81\n  right: 96\n",
		"92:13: \"h\\u{e9}\\u{85}\\u{202e}\\u{2028}\\u{61c}\\u{a0}\\u{2070}\" == \"\"\n  left:  \"h\u00e9\\u{85}\\u{202e}\\u{2028}\\u{61c}\u00a0\u2070\"\n  right: \"\"\n",
		"95:13: sys.args.Get(99).IsSome()\n",
	} {
		_, stderr, code := runExe(t, target, exe, "", strings.Split(strings.Repeat("x ", i), " ")[:i]...)
		got, _, _ := strings.Cut(stderr, "backtrace:")
		if want = "panic: assert at main.mk:" + want; code != 101 || got != want {
			t.Errorf("Assert %d: exit %d\n got %q\nwant %q", i+1, code, got, want)
		}
	}
}

// TestAssertReportRelease: the site alone, and neither a condition's text nor
// the hooks' own in the executable.
func TestAssertReportRelease(t *testing.T) {
	target := HostTarget()
	exe := mkh144Build(t, assertProgram, target, types.Release, t.TempDir(), "assertrel")
	_, stderr, code := runExe(t, target, exe, "")
	if got, _, _ := strings.Cut(stderr, "backtrace:"); code != 101 || got != "panic: assert at main.mk:49:13\n" {
		t.Errorf("exit %d, %q", code, stderr)
	}
	b, err := os.ReadFile(exe)
	if err != nil {
		t.Fatal(err)
	}
	for _, s := range []string{"Sum(&a", "xs.Len()", "  left:", "  right:", "AssertText", "AssertSides"} {
		if bytes.Contains(b, []byte(s)) {
			t.Errorf("the release executable holds %q", s)
		}
	}
}

// TestAssertCompileTime: a failed Assert in an evaluation is E0901 with the
// panic alone; the hooks do nothing there.
func TestAssertCompileTime(t *testing.T) {
	t.Parallel()
	res := checkText(t, "Half(n: int): int {\n    Assert(n % 2 == 0)\n    return n / 2\n}\nconst A: int = Half(4)\nconst B: int = Half(3)\n")
	r := res.Report.Text(res.Sources)
	if strings.Count(r, "E0901 const-failed") != 1 || !strings.Contains(r, "panic: assert\n") || strings.Contains(r, "left") {
		t.Errorf("diagnostics:\n%s", r)
	}
}

// TestAssertOneDiagnostic: the report reads both sides again, and a read the
// borrow checker refuses is still reported once.
func TestAssertOneDiagnostic(t *testing.T) {
	t.Parallel()
	res := checkText(t, `linear struct L {
    n: int
}

L.Close(self) {
    L(n: _) := self
}

Unset(c: bool) {
    var x: int
    if c {
        x = 1
    }
    Assert(x == 1)
}

Moved() {
    l := L(n: 1)
    l.Close()
    Assert(l.n == 1)
}
`)
	var got []string
	for _, e := range res.Report.Diags {
		got = append(got, e.Diag.Code.String())
	}
	slices.Sort(got)
	if strings.Join(got, " ") != "E0401 E0403" {
		t.Errorf("codes %v, want E0401 and E0403 once each:\n%s", got, res.Report.Text(res.Sources))
	}
}

// TestAssertPanicHook: a program's MkPanicHook hears of a failed comparison
// once, before the report, as "assert" with the site, in dev and release.
func TestAssertPanicHook(t *testing.T) {
	if runtime.GOOS != "windows" {
		t.Skip("SKIP: the hook writes through Win32")
	}
	tools := needTools(t)
	src := strings.Replace(hookProgram, "    _ = xs[i]\n", "    Assert(xs[0] == i)\n", 1)
	src = strings.Replace(src, "info.code == 2 && info.line == 30 && info.column == 9", "info.code == 7 && info.line == 30 && info.column == 5", 1)
	src = strings.Replace(src, "code 2 at 30:9", "code 7 at 30:5", 1)
	root := writeTree(t, map[string]string{
		"pkg.mk": manifest(map[string]string{"name": `"hook"`,
			"bins":           `[pkg.Bin(name: "hook", root: ".", link_script: "", cpu: "", subsystem: "", kind: "", abi: "")]`,
			"unsafe_modules": `["."]`}),
		"main.mk": src,
	})
	for prof, text := range map[types.Profile]string{types.Dev: ": xs[0] == i\n  left:  1\n  right: 6", types.Release: ""} {
		s, err := NewSession(Config{Root: root, Target: types.X86_64Windows, Profile: prof, Tools: tools})
		if err != nil {
			t.Fatal(err)
		}
		r, paths, err := s.Build(filepath.Join(t.TempDir(), "hook.exe"))
		if err != nil {
			t.Fatal(err)
		}
		if len(r.Report.Diags) > 0 || len(paths) != 1 {
			t.Fatalf("build: %d paths\n%s", len(paths), r.Report.Text(r.Sources))
		}
		_, errOut, code := runExe(t, types.X86_64Windows, paths[0], "")
		want := "hook assert main.mk code 7 at 30:5\npanic: assert at main.mk:30:5" + text + "\n"
		if got := dropBacktrace(errOut); code != 101 || got != want {
			t.Errorf("%v: exit %d\n got %q\nwant %q", prof, code, got, want)
		}
	}
}

// TestAssertQueries: the report a failing Assert makes is no code of the
// function: no query names its borrows, reads and calls.
func TestAssertQueries(t *testing.T) {
	t.Parallel()
	dir := testPkg(t, map[string]string{"q.mk": `struct S {
    n: int
}

Get(s: mut S): int {
    return s.n
}

Reset(s: mut S) {
    s.n = 0
}

Use(s: mut S) {
    h := Get(mut s)
    Reset(mut s)
    Assert(h == s.n)
}
`})
	answerHas(t, queryOne(t, dir, "why-live", "Use", "16"), "no loan of Use is live at line 16")
	a := queryOne(t, dir, "validity", "Use", "Get", "Reset")
	if s := a.Text(); strings.Count(s, "invalidated at") != 2 || strings.Contains(s, "unresolved") {
		t.Errorf("validity:\n%s", s)
	}
}

func TestExpectPanicAssertText(t *testing.T) {
	t.Parallel()
	tok := "TOKEN"
	head := "mkexpectpanic " + tok + " 6 assert\n"
	for _, tc := range []struct{ name, report, result string }{
		{"sides", "panic: assert at a.mk:4:5: n == 5\n  left:  6\n  right: 5\n", "pass"},
		{"panic in the text", "panic: assert at a.mk:4:5: s == \"panic: x\"\n  left:  \"\"\n  right: \"panic: x\"\nbacktrace:\n  F (a.mk)\n", "pass"},
		{"text alone", "panic: assert at a.mk:4:5: Has(s, \"panic: x\")\n", "pass"},
		{"printed before", "panic: assert at a.mk:4:5: a\nother\npanic: bounds at a.mk:9:5\n", "fail"},
	} {
		c := TestCase{Status: 101, Result: "panic", Output: head + tc.report}
		judgeExpectedPanic(&c, tok)
		if c.Result != tc.result {
			t.Errorf("%s: %s (%s), want %s", tc.name, c.Result, c.Detail, tc.result)
		}
	}
}

// TestFuzzSignatureAssert: the site names a failed Assert, whatever its text
// and its sides.
func TestFuzzSignatureAssert(t *testing.T) {
	t.Parallel()
	a := fuzzSignature(fuzzRun{reason: "panic", output: "panic: assert at main.mk:4:5: n == 5\n  left:  6\n  right: 5\n"})
	b := fuzzSignature(fuzzRun{reason: "panic", output: "panic: assert at main.mk:4:5\n"})
	c := fuzzSignature(fuzzRun{reason: "panic", output: "panic: assert at main.mk:9:5: n == 5\n"})
	if a != b || a == c {
		t.Errorf("signatures %q %q %q", a, b, c)
	}
}
