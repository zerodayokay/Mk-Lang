// Why: the runtime's own test blocks (std/rt/tests_*.mk, std/task/tests_*.mk)
// only run through the driver, so this test is how a failing block shows up
// in go test.
// What: TestStdRuntimeTests, stdExpect, stdEnvTag and judgeStdTest.
// How: runs mk test --std on x86_64-windows and x86_64-linux, and on the
// host's own target when it is another (a Mac, an ARM machine); a block's name
// may ask for an exit status and output ("[exit <code>: <text>]") or an
// environment ("[env K=V ...]"), which runs it alone with that environment.

package driver

import (
	"regexp"
	"strconv"
	"strings"
	"testing"

	"mk/internal/types"
)

// stdExpect is a block's expected end, from a name ending in "[exit <code>:
// <text>]" (as std/rt-sched_harness_test.go reads it):
// that exit status and output containing the text. Other blocks pass.
var stdExpect = regexp.MustCompile(`\[exit ([0-9]+): ([^\]]*)\]$`)

// stdEnvTag is a block's environment, from "[env K=V ...]" in its name.
var stdEnvTag = regexp.MustCompile(`\[env ([^\]]*)\]`)

// TestStdRuntimeTests: every test block of std.rt and std.task under
// mk test --std, on x86_64-windows and x86_64-linux. A block that asks for
// an environment runs alone with it (through WSLENV for a WSL child).
func TestStdRuntimeTests(t *testing.T) {
	targets := []types.Target{types.X86_64Windows, types.X86_64Linux}
	if h := HostTarget(); h.Name != targets[0].Name && h.Name != targets[1].Name {
		targets = append(targets, h) // the host's own target, run natively
	}
	envFor := func(_, name string) []string {
		if m := stdEnvTag.FindStringSubmatch(name); m != nil {
			return strings.Fields(m[1])
		}
		return nil
	}
	for _, target := range targets {
		t.Run(target.Name, func(t *testing.T) {
			prefix := runner(t, target)
			viaRunner := len(prefix) > 0
			for _, mod := range []string{"std.rt", "std.task"} {
				t.Run(mod, func(t *testing.T) {
					if !viaRunner {
						t.Parallel()
					}
					rep := mkTest(t, Config{StdTests: mod, Target: target}, TestOptions{EnvForTest: envFor})
					if len(rep.Tests) == 0 {
						t.Errorf("%s: no test blocks", mod)
					}
					for _, tc := range rep.Tests {
						if tc.Module != mod {
							t.Errorf("--std=%s ran %s %q", mod, tc.Module, tc.Name)
						}
						timed := stdTimingBlock(tc.Name) && !timingRun()
						if timed {
							t.Logf("%s %q: %s, status %d (not judged, %s: its verdict depends on wall-clock time)", tc.Module, tc.Name, tc.Result, tc.Status, timingOff)
							continue
						}
						judgeStdTest(t, tc, viaRunner)
					}
				})
			}
		})
	}
}

// judgeStdTest fails t unless tc ended as its name asks. A name asks for a
// death by signal n as the shell reports it, 128+n (143 for
// SIGTERM); a Linux child run through the runner (viaRunner: wsl.exe -e)
// is reported with the bare n instead (measured: `wsl.exe -e sh -c 'kill
// -TERM $$'` exits 15), so n stands for 128+n there.
// Native runs stay exact; std/rt_term_test.go reads the shell's 128+n.
func judgeStdTest(t *testing.T, tc TestCase, viaRunner bool) {
	t.Helper()
	if tc.MatchesExit(0) {
		// A block that prints "skip: <reason>" first and ends with status 0
		// skips by design on this target (as internal/stdtest's stdSkipped).
		first, _, _ := strings.Cut(strings.TrimLeft(tc.Output, "\r\n"), "\n")
		if reason, ok := strings.CutPrefix(strings.TrimRight(first, "\r"), "skip: "); ok && strings.TrimSpace(reason) != "" {
			t.Logf("%s %q: skipped: %s", tc.Module, tc.Name, reason)
			return
		}
	}
	m := stdExpect.FindStringSubmatch(tc.Name)
	if m == nil {
		if tc.Result != "pass" {
			t.Errorf("%s %q: %s, status %d, want pass: %s\n%s", tc.Module, tc.Name, tc.Result, tc.Status, tc.Detail, tc.Output)
		}
		return
	}
	code, err := strconv.Atoi(m[1])
	if viaRunner && code > 128 && code < 128+65 && tc.Status == code-128 {
		code = tc.Status
	}
	if err != nil || !tc.MatchesExit(code) || !strings.Contains(tc.Output, m[2]) {
		t.Errorf("%s %q: %s, status %d, want %s with %q in the output: %s\n%s", tc.Module, tc.Name, tc.Result, tc.Status, m[1], m[2], tc.Detail, tc.Output)
	}
}

func TestStdRuntimeExitTags(t *testing.T) {
	for _, tc := range []TestCase{
		{Name: "expected panic", Result: "pass", Status: 101},
		{Name: "explicit exit [exit 7: end]", Result: "fail", Status: 7, Output: "end"},
		{Name: "signal [exit 143: ]", Result: "fail", Status: 143},
	} {
		judgeStdTest(t, tc, false)
	}
	tc := TestCase{Name: "signal [exit 143: ]", Result: "fail", Status: 15}
	judgeStdTest(t, tc, true)
	if tc.MatchesExit(143) {
		t.Error("a native status 15 matched 143")
	}
}
