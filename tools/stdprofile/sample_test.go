// Why: a working perf command may record only another object or the
// loader. It can also stop after a partial repetition.
// What: limit checks on every repetition and user-space self attribution.
// How: exercise an abbreviated perf table, including an unknown address,
// and corrupt the first and the last repetitions independently.

package main

import (
	"path/filepath"
	"slices"
	"strings"
	"testing"
)

func TestCheckedRepetitions(t *testing.T) {
	var text strings.Builder
	for _, s := range strings.Split(defaultLimits, "\n") {
		if s != "" && !strings.HasPrefix(s, "#") {
			text.WriteString(s + "\n")
		}
	}
	one := text.String()
	if err := checkRepetitions([]byte(one+one), 2); err != nil {
		t.Fatal(err)
	}
	over := strings.Replace(one, "grow=0", "grow=7", 1)
	changed := strings.Replace(one, "items=2049", "items=2048", 1)
	damaged := one + "partial\n"
	for _, data := range []string{"", one, one + over, changed + one, damaged + one, one + one + one, strings.Replace(one+one, "grow=0", "grow=no", 1)} {
		if err := checkRepetitions([]byte(data), 2); err == nil {
			t.Error("accepted incomplete, changed or over-budget runs")
		}
	}
}

func TestSelfSamples(t *testing.T) {
	const reportText = `
# Overhead|     Samples|Shared Object|Symbol
20% | 2 | workload |[.] mk.b |-
10% | 1 | workload |[.] 0x0012 |-
30% | 3 | other |[.] mk.other |-
10% | 1 | workload |[.] mk.a |-
10% | 1 | workload |[.] mk.a |-
20% | 2 | workload |[.] mk.<x> |-
`
	got, n, err := sampleRows(reportText, "workload")
	if err != nil || n != 7 || !slices.Equal(got, []selfSamples{{"mk.<x>", 2}, {"mk.a", 2}, {"mk.b", 2}, {"0x0012", 1}}) {
		t.Fatal(got, n, err)
	}
	md := string(sampling{Samples: n, Symbols: got}.markdown())
	if !strings.Contains(md, "mk.&lt;x&gt;") || strings.Contains(md, "mk.other") {
		t.Fatal(md)
	}
	for _, bad := range []string{"", "100%|1|other|[.] mk.a", "100%|9|workload|[.] 0x0001", "100%|zero|workload|mk.a", "100%|-7|workload|mk.a"} {
		if _, _, err := sampleRows(bad, "workload"); err == nil {
			t.Errorf("accepted %q", bad)
		}
	}
}

func TestSampleArguments(t *testing.T) {
	invoke(t, 0, "sample", "-h")
	invoke(t, 2, "sample")
	invoke(t, 2, "sample", "-unknown")
	dir := t.TempDir()
	invoke(t, 2, "sample", "-bin", "unavailable", "-out", dir)
	for _, runs := range []string{"0", "4097"} {
		invoke(t, 2, "sample", "-bin", "unavailable", "-out", filepath.Join(dir, "absent"), "-runs", runs)
	}
}
