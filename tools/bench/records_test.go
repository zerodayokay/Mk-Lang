// Why: matching executables could agree on the same generator or fold error.
// What: independent checksums for interning, CSV and top-k selection.
// How: sum the arithmetic progression of positions for each distinct key
// and work directly from decoded fields for CSV. Sort whole price tables.

package main

import (
	"cmp"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"testing"
)

func rowWord(state uint64, i uint64) uint64 {
	return rowMix(state + i*0x9e3779b97f4a7c15)
}

func rowMix(x uint64) uint64 {
	x = (x ^ x>>30) * 0xbf58476d1ce4e5b9
	x = (x ^ x>>27) * 0x94d049bb133111eb
	return x ^ x>>31
}

func entryChecksum(n, passes, rounds, seed uint64) uint64 {
	sum := n * rounds
	for i := uint64(1); i <= n; i++ {
		// First seen at i, then i + n, i + 2*n, ... in every round.
		weight := i*passes + n*(passes*(passes-1)/2)
		for r := range rounds {
			sum += weight * rowMix(rowWord(seed+r, i)^i)
		}
	}
	return sum
}

type rowCheck func(uint64, uint64, uint64, uint64) uint64

func checkSizes(t *testing.T, base string, count int, check rowCheck) {
	t.Helper()
	one, err := loadRow(filepath.Join(repoRootForTest(t), "tests", "bench", "idiomatic", base, "bench.json"), "")
	if err != nil {
		t.Fatal(err)
	}
	rows := expand(one)
	for _, r := range rows {
		for _, v := range []struct {
			args []string
			want string
		}{{r.Quick, r.QuickSum}, {r.Args, r.Checksum}} {
			var args [4]uint64
			if len(v.args) != len(args) {
				t.Fatalf("%s needs four arguments, got %v", r.id(), v.args)
			}
			for i, s := range v.args {
				n, err := strconv.ParseUint(s, 10, 64)
				if err != nil || n == 0 {
					t.Fatalf("%s needs a positive integer, got %q", r.id(), s)
				}
				args[i] = n
			}
			got := strconv.FormatUint(check(args[0], args[1], args[2], args[3]), 10)
			if got != v.want {
				t.Errorf("%s %v yields %s, manifest says %s", r.id(), v.args, got, v.want)
			}
		}
	}
	if len(rows) != count {
		t.Errorf("%s has %d variants, want %d", base, len(rows), count)
	}
}

func TestMapEntryChecksums(t *testing.T) {
	checkSizes(t, "mapentry", 3, entryChecksum)
}

// Fill sizes affect how the parsers receive bytes but not the output.
// Work from the fields before quoting, without parsing any CSV.
func csvChecksum(n, _, rounds, seed uint64) uint64 {
	rows := [4][3]string{
		{"invoice", strings.Repeat("0123456789abcdef", 512), "net"},
		{"refund", "a\"b\n松", "card"},
		{"fee", "", "cash"},
		{"sale", "Bristol, UK", "wire"},
	}
	var sum uint64
	for i := range n {
		kind := rowWord(seed, i+1) % 64
		which := 3
		switch {
		case kind == 0:
			which = 0
		case kind <= 15:
			which = 1
		case kind <= 31:
			which = 2
		}
		for j, field := range rows[which] {
			weight := 3*i + uint64(j) + 1
			sum += weight
			for k, b := range []byte(field) {
				sum += weight * uint64(k+1) * (uint64(b) + 1)
			}
		}
	}
	return sum * rounds
}

func TestCSVReadChecksums(t *testing.T) {
	checkSizes(t, "csvread", 3, csvChecksum)
}

// A full sort gives the expected order without either selection algorithm.
func priceChecksum(n, k, rounds, seed uint64) uint64 {
	type level struct{ volume, price uint64 }
	levels := make([]level, n)
	var sum uint64
	for pattern := range 5 {
		for i := range n {
			volume := [...]uint64{(rowWord(seed, i+1) >> 48) + 1, i%7 + 1, n - i, i + 1, 1}
			levels[i] = level{volume[pattern], i}
		}
		slices.SortFunc(levels, func(a, b level) int {
			return cmp.Or(cmp.Compare(b.volume, a.volume), cmp.Compare(a.price, b.price))
		})
		for i, x := range levels[:k] {
			sum += (x.price + (x.volume << 32)) * uint64(i+1)
		}
	}
	return sum * rounds
}

func TestTopKChecksums(t *testing.T) {
	checkSizes(t, "topk", 4, priceChecksum)
}
