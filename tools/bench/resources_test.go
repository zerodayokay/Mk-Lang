// Why: a changed result, stale executable or run-order mistake could
// report a speedup for a different task.
// What: resource inputs, case pairing, repetitions and ABBA ordering.
// How: use tiny saved reports and an injected measurement function.
// These tests neither time programs nor take the machine lock.

package main

import (
	"encoding/json"
	"errors"
	"io"
	"os"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"testing"
)

func benchLibraryFixture(t *testing.T, output string, edit func(*libraryBuild)) string {
	t.Helper()
	dir := t.TempDir()
	bin := filepath.Join(dir, "release")
	if runtime.GOOS == "windows" {
		bin += ".exe"
	}
	text := filepath.Join(dir, "release.txt")
	for path, data := range map[string]string{bin: "test", text: output} {
		if err := os.WriteFile(path, []byte(data), 0600); err != nil {
			t.Fatal(err)
		}
	}
	b := libraryBuild{
		Revision: "rev", Compiler: "mk 0.14", CompilerSHA: strings.Repeat("a", 64),
		HarnessSHA: strings.Repeat("b", 64), BinarySHA: fileSHA(bin), OutputSHA: fileSHA(text),
		Flags: []string{"--release", "--pgo", "off", "-j", "2"}, Carriers: 1,
	}
	b.Inspection.Target = "x86_64-windows"
	b.Inspection.CPU = "x86-64-v2"
	if edit != nil {
		edit(&b)
	}
	data, err := json.Marshal(map[string]any{"version": 1, "build": b})
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, "report.json"), data, 0600); err != nil {
		t.Fatal(err)
	}
	return dir
}

func TestLibraryInputs(t *testing.T) {
	const line = "hits items=30 checksum=15 alloc=0"
	dir := benchLibraryFixture(t, line, nil)
	input, err := resourceInput(dir)
	if err != nil || input.Lines["hits"] != line {
		t.Fatal(input, err)
	}
	if err := os.WriteFile(input.Exe, []byte("different"), 0600); err != nil {
		t.Fatal(err)
	}
	if _, err := resourceInput(dir); err == nil {
		t.Error("accepted unrelated binary")
	}
	if _, err := resourceInput(t.TempDir()); err == nil {
		t.Error("accepted missing report")
	}
	for _, s := range []string{"", "truncated", line + "\n" + line, "hits items=1 checksum=no alloc=0", "hits items=0 checksum=10 alloc=0"} {
		if _, err := resourceInput(benchLibraryFixture(t, s, nil)); err == nil {
			t.Errorf("accepted %q", s)
		}
	}
	for _, edit := range []func(*libraryBuild){
		func(b *libraryBuild) { b.Carriers = 2 },
		func(b *libraryBuild) { b.Flags[0] = "--dev" },
		func(b *libraryBuild) { b.OutputSHA = "changed" },
		func(b *libraryBuild) { b.Inspection.Target = "" },
	} {
		if _, err := resourceInput(benchLibraryFixture(t, line, edit)); err == nil {
			t.Error("accepted incompatible report")
		}
	}
}

func TestLibraryPair(t *testing.T) {
	const outputs = "collation items=30 checksum=15 keys=0\nkeys items=30 checksum=15 keys=8\nother items=30 checksum=15 alloc=0\n"
	base, err := resourceInput(benchLibraryFixture(t, outputs, nil))
	if err != nil {
		t.Fatal(err)
	}
	head, err := resourceInput(benchLibraryFixture(t, outputs, nil))
	if err != nil {
		t.Fatal(err)
	}
	pair := func(s string) (libraryCase, error) { return libraryPair(s, [2]libraryInput{base, head}) }
	for _, s := range []string{"keys", "collation=keys"} {
		if c, err := pair(s); err != nil || c.Identity != "items=30 checksum=15" {
			t.Fatal(c, err)
		}
	}
	for _, s := range []string{"missing", "other=keys", "collation=keys=other"} {
		if _, err := pair(s); err == nil {
			t.Fatal("accepted", s)
		}
	}
	head.Build.Inspection.CPU = "another"
	if _, err := pair("keys"); err == nil {
		t.Error("accepted CPU change")
	}
	head.Build = base.Build
	head.Build.HarnessSHA = "another"
	if _, err := pair("keys"); err == nil {
		t.Error("accepted workload change")
	}
	head.Build = base.Build
	head.Lines["keys"] = "keys items=30 checksum=16 keys=8"
	if _, err := pair("collation=keys"); err == nil {
		t.Error("accepted checksum mismatch")
	}
	if err := checkLibraryOutput("x\r\nx", "x", 2); err != nil {
		t.Fatal(err)
	}
	for _, s := range []string{"", "x", "x\ny", "x\nx\nx"} {
		if err := checkLibraryOutput(s, "x", 2); err == nil {
			t.Errorf("accepted %q", s)
		}
	}
}

func TestLibraryRunOrder(t *testing.T) {
	var order []int
	var c libraryCase
	err := c.pairs(10, func(i int) (float64, error) {
		order = append(order, i)
		if len(order) <= 6 {
			return 100, nil
		}
		return float64(i + 1), nil
	})
	if err != nil || len(order) != 26 || !slices.Equal(order[:8], []int{0, 1, 1, 0, 0, 1, 1, 0}) {
		t.Fatal(err, order)
	}
	if len(c.Ratios) != 10 || c.Stats[0].Median != 1 || c.Stats[1].Median != 2 || c.CI.Lo != 2 || c.CI.Hi != 2 || c.Median != 2 {
		t.Fatal("warmup leaked into measured results", c)
	}
	for _, r := range []struct {
		value float64
		err   error
	}{{0, nil}, {1, errors.New("failed run")}} {
		var cc libraryCase
		if err := cc.pairs(10, func(int) (float64, error) { return r.value, r.err }); err == nil {
			t.Error("accepted invalid result")
		}
	}
}

func TestLibraryUsage(t *testing.T) {
	for _, args := range [][]string{{}, {"-pairs", "9"}, {"-repeat", "0"}, {"-repeat", "4097"}, {"-affinity", "3"}, {"-affinity", "0"}} {
		a := []string{"resources", "-base", "a", "-head", "b", "-out", "out"}
		if len(args) > 0 {
			a = append(append(a, args...), "hits")
		}
		if code := run(a, io.Discard, io.Discard); code != 2 {
			t.Fatalf("%v got %d", a, code)
		}
	}
	if code := run([]string{"resources", "-h"}, io.Discard, io.Discard); code != 0 {
		t.Fatal(code)
	}
}
