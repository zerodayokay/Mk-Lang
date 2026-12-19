// Why: a missing observation cannot be counted as within budget.
// What: failure and boundary cases for readings and inspection records.
// How: change one field at a time and preserve partial diagnostic evidence.

package main

import (
	"encoding/json"
	"math"
	"slices"
	"strings"
	"testing"
)

func TestReadingSyntax(t *testing.T) {
	valid := "hits items=2 checksum=0 hashes=18446744073709551615"
	rows, err := parseReadings("# comment\r\n" + valid + "\r\n")
	if err != nil || rows["hits"]["hashes"] != math.MaxUint64 {
		t.Fatal(rows, err)
	}
	for _, s := range []string{"", "# x", "name", "x items=1 checksum=0", "x items=1 n=1", "x items=0 checksum=2 n=1",
		valid + "\n" + valid, valid + " items=2", valid + " =0", valid + " foo", valid + " n=+2", valid + " n=-1", valid + " n=3.5", valid + " n=18446744073709551616"} {
		if _, err := parseReadings(s); err == nil {
			t.Errorf("accepted %q", s)
		}
	}
	var bad readings
	if err := json.Unmarshal([]byte(`{"hits":{"items":1,"checksum":0,"grow":null}}`), &bad); err == nil {
		t.Error("accepted null as a zero measurement")
	}
	if err := json.Unmarshal([]byte(`{"hits":{"items":1,"items":2}}`), &bad); err == nil {
		t.Error("accepted repeated measurements")
	}
}

func TestResourceLimits(t *testing.T) {
	base, err := parseLimits("")
	if err != nil {
		t.Fatal(err)
	}
	rows, err := parseReadings(defaultLimits)
	if err != nil {
		t.Fatal(err)
	}
	if over, err := checkReadings(rows, base); err != nil || len(over) != 0 {
		t.Fatal(over, err)
	}
	rows["churn"]["growth"] = 1
	rows["hits"]["hashes"]--
	rows["hits"]["live"] = 1
	rows["keys"]["bytes"] = 2
	rows["unique"]["copied"]++
	want := []excess{{"churn", "growth", 1, 0}, {"hits", "live", 1, 0}, {"keys", "bytes", 2, 0}, {"unique", "copied", 34, 33}}
	if got, err := checkReadings(rows, base); err != nil || !slices.Equal(got, want) {
		t.Fatal(got, err)
	}
	for _, change := range []func(readings){
		func(r readings) { delete(r, "hits") },
		func(r readings) { r["unknown"] = r["hits"] },
		func(r readings) { delete(r["records"], "alloc") },
		func(r readings) { r["records"]["extra"] = 0 },
		func(r readings) { r["append"]["items"]-- },
		func(r readings) { r["reserved"]["checksum"]++ },
		func(r readings) { r["records"]["input"]++ },
		func(r readings) { r["prices"]["kept"]-- },
		func(r readings) { r["keys"]["keys"]-- },
	} {
		r, _ := parseReadings(defaultLimits)
		change(r)
		if _, err := checkReadings(r, base); err == nil {
			t.Error("accepted incompatible readings")
		}
	}
	if _, err := parseLimits(strings.Replace(defaultLimits, "growth=11", "growth=10", 1)); err != nil {
		t.Fatal(err)
	}
	if _, err := parseLimits(strings.Replace(defaultLimits, "items=2049", "items=2048", 1)); err == nil {
		t.Error("accepted different assignment")
	}
	if _, err := parseLimits("broken"); err == nil {
		t.Error("accepted malformed budget")
	}
}

func TestInspectionSummary(t *testing.T) {
	const input = `{"version":1,"profile":"release","target":"x86_64-linux","cpu":"x86-64-v2","optimized":true,"lto":false,"instances":[
        {"symbol":"mk.x","mir_allocators":["a","b"],"remarks":[{"pass":"loop-vectorize","kind":"Missed","name":"MissedDetails"}]},
        {"symbol":"mk.y","remarks":[{"pass":"inline","kind":"Passed","name":"Inlined"}]}]}`
	got, err := summarizeInspection([]byte(input))
	if err != nil || got.Instances != 2 || got.AllocatorSites != 2 || got.Remarks["inline/Passed/Inlined"] != 1 ||
		got.Remarks["loop-vectorize/Missed/MissedDetails"] != 1 || got.Remarks["loop-vectorize/Passed/Vectorized"] != 0 {
		t.Fatal(got, err)
	}
	for _, pair := range [][2]string{{"1", "2"}, {"release", "dev"}, {"true", "false"}, {"false", "true"}, {"mk.x", ""}, {"inline", ""}, {"x86-64-v2", ""}, {"x86_64-linux", ""}, {"{", "["}} {
		if _, err := summarizeInspection([]byte(strings.Replace(input, pair[0], pair[1], 1))); err == nil {
			t.Errorf("accepted %q", pair)
		}
	}
}
