// Why: an old workload or an unrelated profile gives misleading deltas.
// What: complete history, incompatible inputs and saved report integrity.
// How: store small real profiles next to independent readings and change
// one input, budget or symbol between runs.

package main

import (
	"encoding/json"
	"io"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
)

func runFixture(t *testing.T, entry uint64, edit func(*resourceReport)) string {
	t.Helper()
	dir := t.TempDir()
	f := fixture(t, record("mk.std.a", entry), record("mk.std.b", 9))
	profile := filepath.Join(dir, profileFile)
	raw, err := os.ReadFile(f)
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(profile, raw, 0600); err != nil {
		t.Fatal(err)
	}
	digest, err := fileHash(profile)
	if err != nil {
		t.Fatal(err)
	}
	limits, err := parseLimits("")
	if err != nil {
		t.Fatal(err)
	}
	rows, _ := parseLimits("")
	r := resourceReport{
		Version: resourceVersion,
		Build: buildInfo{
			Captured: "2026-11-01T11:12:13Z", Host: "linux/amd64", Machine: "processor | *test*\nline", Revision: "abc123", Compiler: "mk 0.14",
			HarnessSHA: strings.Repeat("1", 64), CompilerSHA: strings.Repeat("2", 64), ProfileSHA: digest,
			Flags: slices.Clone(releaseFlags), Instrumented: slices.Clone(countFlags), Carriers: 1, Binary: 50, CountBinary: 90,
			Inspection: inventory{Target: "x86_64-linux", CPU: "x86-64-v2", Instances: 7, Remarks: map[string]int{}},
		},
		Limits: limits, Rows: rows, Over: []excess{},
	}
	if edit != nil {
		edit(&r)
	}
	if err := dumpJSON(filepath.Join(dir, "report.json"), &r); err != nil {
		t.Fatal(err)
	}
	return dir
}

func TestResourceHistory(t *testing.T) {
	first := runFixture(t, 10, nil)
	mid := runFixture(t, 12, func(r *resourceReport) {
		r.Rows["hits"]["alloc"] = 1
		r.Over = []excess{{"hits", "alloc", 1, 0}}
		r.Build.Binary = 60
	})
	last := runFixture(t, 3, nil)
	text := invoke(t, 0, "history", first, mid, last)
	for _, part := range []string{"| hits | alloc | 0 | 1 | 0 |", "| 12 | 10 | 2 |", "| 3 | 12 | 0 |", "processor &#124; &#42;test&#42;"} {
		if !strings.Contains(text, part) {
			t.Fatalf("no %q in %s", part, text)
		}
	}
	var h history
	js := invoke(t, 0, "history", "-json", "-prefix", "mk.std.a", first, mid, last)
	if err := json.Unmarshal([]byte(js), &h); err != nil {
		t.Fatal(err)
	}
	if len(h.Runs) != 3 || len(h.Comparisons) != 2 || h.Comparisons[0].Matched != 1 || h.Comparisons[1].Rows[0].Base != 12 {
		t.Fatal("missed comparison")
	}
	md, err := h.Runs[1].markdown(&h.Comparisons[0])
	if err != nil || !strings.Contains(string(md), "hits alloc reached 1 with a limit of 0") ||
		!strings.Contains(string(md), "| ordered | 4096 | 22906490880 | - |") {
		t.Fatal(string(md), err)
	}
	if got := invoke(t, 0, "history", first, last); !strings.Contains(got, "All workload readings agree") {
		t.Fatal(got)
	}
	for _, mode := range [][]string{{"history"}, {"history", "-json"}} {
		code := run(append(mode, first, last), failedOutput{}, io.Discard)
		if code != 2 {
			t.Fatalf("write failure exited %d", code)
		}
	}
}

func TestIncompatibleHistory(t *testing.T) {
	a := runFixture(t, 1, nil)
	for _, edit := range []func(*resourceReport){
		func(r *resourceReport) { r.Version++ },
		func(r *resourceReport) { r.Build.Inspection.CPU = "other" },
		func(r *resourceReport) { r.Build.Inspection.Target = "other" },
		func(r *resourceReport) { r.Build.Flags[0] = "--dev" },
		func(r *resourceReport) { r.Build.Instrumented[0] = "--dev" },
		func(r *resourceReport) { r.Build.HarnessSHA = strings.Repeat("3", 64) },
		func(r *resourceReport) { r.Build.ProfileSHA = strings.Repeat("0", 64) },
		func(r *resourceReport) { r.Build.Carriers = 2 },
		func(r *resourceReport) { r.Build.Captured = "never" },
		func(r *resourceReport) { r.Rows["prices"]["kept"] = 0 },
		func(r *resourceReport) { delete(r.Rows["append"], "grow") },
		func(r *resourceReport) { delete(r.Limits, "append") },
		func(r *resourceReport) { r.Rows["hits"]["live"] = 1 },
	} {
		b := runFixture(t, 2, edit)
		invoke(t, 2, "history", a, b)
	}
	invoke(t, 2, "history", "-prefix", "absent", a, a)
	invoke(t, 2, "history", a)
	invoke(t, 2, "history", a, t.TempDir())
	invoke(t, 2, "history", "-unknown")
	invoke(t, 0, "history", "-h")
	if err := os.Remove(filepath.Join(a, profileFile)); err != nil {
		t.Fatal(err)
	}
	invoke(t, 2, "history", a, a)
}

func TestResourcesArguments(t *testing.T) {
	d := t.TempDir()
	path := filepath.Join(d, "limits")
	invoke(t, 0, "resources", "-h")
	invoke(t, 2, "resources")
	invoke(t, 2, "resources", "-unknown")
	invoke(t, 2, "resources", "-mk", "missing", "-out", d)
	invoke(t, 2, "resources", "-mk", "missing", "-out", d, "-limits", path)
	if err := os.WriteFile(path, nil, 0600); err != nil {
		t.Fatal(err)
	}
	invoke(t, 2, "resources", "-mk", "missing", "-out", d, "-limits", path)
	if err := os.WriteFile(path, []byte("junk"), 0600); err != nil {
		t.Fatal(err)
	}
	invoke(t, 2, "resources", "-mk", "missing", "-out", d, "-limits", path)
	if b, err := os.ReadFile(path); err != nil || string(b) != "junk" {
		t.Fatal("existing contents changed")
	}
	if _, err := freshDir(""); err == nil {
		t.Fatal("missing path accepted")
	}
	t.Chdir(d)
	mk := filepath.Join(d, "no-such-compiler")
	invoke(t, 2, "resources", "-mk", mk, "-out", filepath.Join(d, "missing"))
}

func TestWorkloadHash(t *testing.T) {
	dir := t.TempDir()
	write := func(name, text string) {
		t.Helper()
		if err := os.WriteFile(filepath.Join(dir, name), []byte(text), 0600); err != nil {
			t.Fatal(err)
		}
	}
	hash := func() string {
		t.Helper()
		v, err := workloadHash(dir)
		if err != nil {
			t.Fatal(err)
		}
		return v
	}
	write("pkg.mk", "one")
	first := hash()
	write("report.md", "history")
	if hash() != first {
		t.Error("unrelated evidence changed the workload")
	}
	write("pkg.mk", "two")
	second := hash()
	write("main.mk", "body")
	if first == second || second == hash() {
		t.Error("input change was missed")
	}
}
