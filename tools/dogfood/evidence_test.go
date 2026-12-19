// Why: an incomplete run must not replace the full report, and a profile
// can contain entry counts even when the case's answer was wrong.
// What: coverage output selection and attribution of observed symbols.
// How: use small packages and the harness's real subprocess fixtures.

package main

import (
	"bytes"
	"encoding/json"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
)

func TestCoverProtectsFullReport(t *testing.T) {
	tmp := t.TempDir()
	dogs := filepath.Join(tmp, "Dogfoods")
	files := dogfoodFiles("p")
	files["src/main.mk"] = "export Main(sys: &System) {}\n"
	files["cases/a.out"] = "ok\n"
	write(t, filepath.Join(dogs, "p"), files)
	fakeEnv(t, "DFH_USES", `{"query":"uses","uses":[]}`)
	doc := filepath.Join(dogs, "COVERAGE.md")
	if err := os.WriteFile(doc, []byte("complete\n"), 0600); err != nil {
		t.Fatal(err)
	}
	for _, tc := range []struct {
		name string
		args []string
		code int
	}{
		{"default", nil, 1},
		{"explicit", []string{"-only", "p", "-coverage", doc}, 2},
		{"json", []string{"-json", doc}, 2},
	} {
		t.Run(tc.name, func(t *testing.T) {
			var out bytes.Buffer
			args := []string{"cover", "-dir", dogs, "-work", filepath.Join(tmp, tc.name), "-mk", selfExe(t), "-target", hostTarget()}
			code := run(append(args, tc.args...), &out, &out)
			b, err := os.ReadFile(doc)
			if err != nil || string(b) != "complete\n" || code != tc.code {
				t.Fatalf("status %d, wanted %d, old report intact %v, read %v", code, tc.code, string(b) == "complete\n", err)
			}
		})
	}
}

func TestCoverRejectsFailedExecution(t *testing.T) {
	tmp := t.TempDir()
	dogs := filepath.Join(tmp, "Dogfoods")
	files := dogfoodFiles("p")
	files["src/main.mk"] = "export Main(sys: &System) { _ = \"x\".Trim() }\n"
	files["cases/bad.out"] = "wrong answer\n"
	files["cases/good.out"] = "ok\n"
	write(t, filepath.Join(dogs, "p"), files)
	const uses = `{"query":"uses","uses":[{"item":"std.core.str:Trim","sites":["src/main.mk:1:33"]}]}`
	fakeEnv(t, "DFH_USES", uses, "DFH_CASEKEYS_bad", "mk.std.core.str:Trim")
	path := filepath.Join(tmp, "review.md")
	var out bytes.Buffer
	code := run([]string{"cover", "-dir", dogs, "-work", filepath.Join(tmp, "work"), "-mk", selfExe(t), "-target", hostTarget(), "-coverage", path}, &out, &out)
	b, err := os.ReadFile(path)
	if err != nil || code != 1 || !strings.Contains(out.String(), "fail bad") {
		t.Fatalf("status %d, read %v, log %s", code, err, out.String())
	}
	if got := coverRow(t, string(b), "str.Trim(self): str"); got != "gap: referenced, not executed by any case" {
		t.Fatalf("failed case counted as proof: %s", got)
	}
}

func TestCoverKitEvidence(t *testing.T) {
	tmp := t.TempDir()
	dogs := filepath.Join(tmp, "Dogfoods")
	files := dogfoodFiles("p")
	files["src/main.mk"] = "export Main(sys: &System) {}\n"
	files["cases/direct.out"] = "ok\n"
	files["cases/missing.out"] = "ok\n"
	write(t, filepath.Join(dogs, "p"), files)
	const key = "units_54b368ef.Point:Up"
	const uses = `{"query":"uses","uses":[],"kit_uses":[{"kit":"units","item":"` + key + `","sites":["src/main.mk:1:3","src/tests_unit.mk:2:4","gen/probe.mk:2:1"]}]}`
	fakeEnv(t, "DFH_USES", uses, "DFH_CASEKEYS_direct", "mk."+key+".1234567890abcdef", "DFH_PROFMODE_missing", "empty")
	md, report := filepath.Join(tmp, "sample.md"), filepath.Join(tmp, "report.json")
	var log bytes.Buffer
	code := run([]string{"cover", "-dir", dogs, "-work", filepath.Join(tmp, "work"), "-mk", selfExe(t), "-target", hostTarget(), "-coverage", md, "-json", report}, &log, &log)
	if code != 1 {
		t.Fatalf("want uncovered declarations, got %d: %s", code, log.String())
	}
	var rep Report
	b, err := os.ReadFile(report)
	if err != nil || json.Unmarshal(b, &rep) != nil || rep.Coverage == nil {
		t.Fatalf("missing report: %v, %s", err, log.String())
	}
	e := rep.Coverage.Evidence
	if len(e.Targets) != 1 || e.Targets[0].Selected != 2 || e.Targets[0].Passed != 2 || e.Targets[0].Profiled != 1 || len(e.Sources["p"]) != 1 || len(e.Operations) != rep.Coverage.Lines+1 {
		t.Fatalf("case evidence %+v, declarations %d, sources %v", e.Targets, len(e.Operations), e.Sources)
	}
	u := e.Operations[len(e.Operations)-1]
	p := []string{"p"}
	if u.ID != key || u.Lookup != "kit.units.Point:Up" || u.Kit != "units" || !slices.Equal(u.References, p) || !slices.Equal(u.Generated, p) || !slices.Equal(u.Tests, p) || !slices.Equal(u.Targets, []string{hostTarget()}) || !u.Instrumented || len(u.Cases) != 1 || !strings.HasPrefix(u.Cases[0], "p/direct ") {
		t.Fatalf("Kit evidence %+v", u)
	}
	b, err = os.ReadFile(md)
	if err != nil || !strings.Contains(string(b), "| units | p | 1 | 1 | 1 | 1 |") {
		t.Fatalf("Kit row missing: %v", err)
	}
}

func TestIncompleteCover(t *testing.T) {
	r := &RunReport{Status: "pass", Target: targetWindows, Pass: 2, Skip: 1}
	h := &harness{rep: &Report{Dogfoods: []*DogReport{{Name: "app", Runs: []*RunReport{r}}}}}
	if why := h.incompleteCoverage(&CoverSummary{Gaps: 4}); why != "" {
		t.Errorf("valid gaps rejected: %s", why)
	}
	if h.incompleteCoverage(&CoverSummary{RefErrors: []string{"missing"}}) == "" {
		t.Error("accepted a failed query")
	}
	for _, status := range []string{"fail", "skip"} {
		r.Status = status
		if h.incompleteCoverage(&CoverSummary{}) == "" {
			t.Errorf("accepted run status %s", status)
		}
	}
}

// TestCoverageExemptions checks the tracked exceptions against the same
// source declarations that identify rows in both reports.
func TestCoverageExemptions(t *testing.T) {
	t.Parallel()
	data, err := os.ReadFile(filepath.Join("..", "..", "Dogfoods", "EXEMPT.md"))
	if err != nil {
		t.Fatal(err)
	}
	ex, bad := readExempt(string(data), referenceItems(t))
	for _, msg := range bad {
		t.Error(msg)
	}
	t.Logf("%d resolved exemptions", len(ex))
}
