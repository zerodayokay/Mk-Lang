// Why: one fix that cannot be kept must cost mk fix neither the other fixes
// of its round nor a recompilation for each, and a second mk fix must find
// nothing left to do.
//
// What: TestFixRound_RefusedFixLeavesTheRest.
//
// How: a program mixes recases that hold with recases of a local whose new
// name would free an error's name for a match. The rounds, the recompilations
// and the second run are counted.

package driver

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"mk/internal/diag"
)

// refusedRound is a program with good recases that hold and bad ones that do
// not: the pattern `Ei | Gone` of a match is the local Ei until that is recased, and the
// error Ei after.
func refusedRound(good, bad int) string {
	var b strings.Builder
	b.WriteString("error Gone\n\n")
	for i := range bad {
		fmt.Fprintf(&b, "error E%d\n\nB%d(n: int): int {\n    E%d := n + 1\n    return T%d(E%d) else e {\n        match e {\n            E%d | Gone { 40 }\n        }\n    }\n}\n\nT%d(n: int): E%d|Gone!int {\n    if n > 9 { fail E%d }\n    if n > 7 { fail Gone }\n    return n\n}\n\n",
			i, i, i, i, i, i, i, i, i)
	}
	for i := range good {
		fmt.Fprintf(&b, "G%d(xs: []int): int {\n    var totalSize := 0\n    for x in xs { totalSize += x }\n    return totalSize\n}\n\n", i)
	}
	b.WriteString("export Main(sys: &System) {\n    xs := [1, 2]\n    Assert(G0(xs) == 3)\n}\n")
	return b.String()
}

func TestFixRound_RefusedFixLeavesTheRest(t *testing.T) {
	t.Parallel()
	for _, c := range []struct{ good, bad, checks int }{
		{30, 1, 8},
		{100, 5, 24},
		{100, 100, 2*maxTrials + 2},
	} {
		src := refusedRound(c.good, c.bad)
		path := filepath.Join(t.TempDir(), "main.mk")
		if err := os.WriteFile(path, []byte(src), 0o644); err != nil {
			t.Fatal(err)
		}
		fix := func() (*FixResult, string) {
			s, err := NewSession(Config{Root: path, CacheDir: t.TempDir(), LazyStd: true})
			if err != nil {
				t.Fatal(err)
			}
			res, err := s.Fix(FixOptions{})
			if err != nil {
				t.Fatal(err)
			}
			b, err := os.ReadFile(path)
			if err != nil {
				t.Fatal(err)
			}
			return res, string(b)
		}
		res, got := fix()
		if want := strings.ReplaceAll(src, "totalSize", "total_size"); got != want {
			t.Errorf("%d and %d: %d rounds, %s; %d repairs are missing", c.good, c.bad, len(res.Rounds), res.Stopped, strings.Count(got, "var totalSize"))
		}
		if len(res.Rounds) != 1 || res.Stopped != "no progress" || res.checks > c.checks {
			t.Errorf("%d and %d: %d rounds, %s, %d recompilations, want at most %d", c.good, c.bad, len(res.Rounds), res.Stopped, res.checks, c.checks)
		}
		if n := len(res.Final.Report.Diags); n != c.bad {
			t.Errorf("%d and %d: %d errors left", c.good, c.bad, n)
		}
		for _, e := range res.Final.Report.Diags {
			for _, f := range e.Diag.Fixes {
				if f.Class == diag.Proven {
					t.Errorf("a refused fix is still offered as proven: %s", f.Why)
				}
			}
			if !strings.Contains(strings.Join(e.Diag.Alternatives, "|"), "recase the local and its uses (not applied: ") {
				t.Errorf("a refused fix does not say so: %q", e.Diag.Alternatives)
			}
		}
		if again, twice := fix(); twice != got || len(again.Rounds) != 0 {
			t.Errorf("%d and %d: a second mk fix ran %d rounds", c.good, c.bad, len(again.Rounds))
		}
		t.Logf("%d and %d: %d recompilations", c.good, c.bad, res.checks)
	}
}
