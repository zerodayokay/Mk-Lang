// Why: a profiler that accepts fewer iterations can hide a regression.
// What: independent answers for the checked-in Mk fixtures.
// How: use a Go map, full sort, encoding/csv and Unicode iteration instead
// of table entries, partial selection, streaming views or a regex VM.

package main

import (
	"cmp"
	"encoding/csv"
	"slices"
	"strings"
	"testing"
	"unicode/utf8"
)

func TestWorkloadIdentities(t *testing.T) {
	limits, err := parseLimits("")
	if err != nil {
		t.Fatal(err)
	}
	check := func(name string, n, sum int) {
		t.Helper()
		row, ok := limits[name]
		if !ok || row["items"] != uint64(n) || row["checksum"] != uint64(sum) {
			t.Fatalf("%s: fixture has %v, independent result %d items, checksum %d", name, row, n, sum)
		}
		delete(limits, name)
	}
	for _, name := range []string{"append", "reserved"} {
		check(name, 2049, 2049*2048/2)
	}
	sum := 0
	values := make(map[int]int)
	for id := range 128 {
		values[id] = id
	}
	for i := range 8192 {
		k := i % 128
		values[k]++
		sum += values[k]
	}
	check("hits", 8192, sum)
	// Every value in 0..4159 leaves the window or survives to iteration.
	check("churn", 4096, 4159*4160/2)
	lines := []string{"birch", "oak", "elm", "松", "maple", "beech", "aspen", "pear"}
	sum = 0
	for i := range 8192 {
		sum += len(lines[i%len(lines)])
	}
	check("unique", 8192, sum)
	levels := make([]int, 4097)
	for i := range levels {
		levels[i] = i
	}
	qty := func(i int) int { return i * 37 % 101 }
	slices.SortFunc(levels, func(a, b int) int { return cmp.Or(cmp.Compare(qty(b), qty(a)), cmp.Compare(a, b)) })
	sum = 0
	for i, k := range levels[:17] {
		sum += (i + 1) * (k + qty(k)*len(levels))
	}
	check("prices", len(levels), sum)
	sum = 0
	for id := range 4096 {
		sum += id * (id + 1)
	}
	check("ordered", 4096, sum)

	text := strings.Repeat("1,X\r\n2,\"Bristol, UK\"\r\n3,\"a\"\"b\n松\"\r\n4,International settlement adjustment\r\n", 512)
	rows, err := csv.NewReader(strings.NewReader(text)).ReadAll()
	if err != nil {
		t.Fatal(err)
	}
	sum = 0
	for i, row := range rows {
		for _, b := range []byte(row[1]) {
			sum += (i + 1) * int(b)
		}
	}
	if len(text) != int(limits["records"]["input"]) {
		t.Fatal("input length differs")
	}
	// Each non-empty fill takes one step. The 32-byte buffer can hold
	// even the largest step. Round up the last incomplete cycle.
	fills := 0
	for supplied := 0; supplied < len(text); fills++ {
		supplied += [...]int{1, 3, 17, 5}[fills%4]
	}
	if fills != int(limits["records"]["fills"]) {
		t.Fatal("fragment count differs")
	}
	check("records", len(rows), sum)

	dense := strings.Repeat("A😀é", 1024)
	sum = 0
	for offset, r := range dense {
		sum += 4*offset + utf8.RuneLen(r)
	}
	check("matches", utf8.RuneCountInString(dense), sum)
	// English numeric order: Ake, Åke, item 2 = item 02, item 10,
	// Zoe = Zoe, Zoë. These ranks specify the fixture, not a collator.
	ranks := []int{3, 2, 2, 1, 0, 5, 4, 4}
	sum = 0
	n := 0
	for range 32 {
		for _, x := range ranks {
			for _, y := range ranks {
				n++
				sum += n * (1 + cmp.Compare(x, y))
			}
		}
	}
	check("collation", n, sum)
	check("keys", n, sum)
	if len(limits) != 0 {
		t.Fatalf("unverified workloads: %v", limits)
	}
}
