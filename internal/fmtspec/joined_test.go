// Why: a hole that reads the scope makes a record field named by its whole
// path, which every pass must find the same way.
// What: TestMatchWholePath.
// How: matches texts against fields one of which has a dotted name.

package fmtspec

import "testing"

func TestMatchWholePath(t *testing.T) {
	t.Parallel()
	inner := []Field[string]{{Name: "x", Type: "int", Class: Int}, {Name: "y", Type: "raw"}}
	fields := []Field[string]{{Name: "r", Index: 0, Type: "R"}, {Name: "r.x", Index: 1, Type: "str"}}
	sub := func(string) ([]Field[string], bool, bool) { return inner, false, true }
	isFormat := func(t string) bool { return t != "raw" }
	hs, _, _ := Scan([]byte("{r.x} {r.y} {r} {r.x}"))
	if _, p := Match(hs, fields, sub, isFormat); p != "path ends at a field without Format: r.y" {
		t.Errorf("problem %q", p)
	}
	hs, _, _ = Scan([]byte("{r.x} {r} {r.x}"))
	rs, p := Match(hs, fields, nil, nil)
	if p != "" || rs[0].Top != 1 || len(rs[0].Path) != 1 || rs[0].Field.Type != "str" || rs[1].Top != 0 {
		t.Fatalf("%q %+v", p, rs)
	}
	targets, argOf := Args(hs, rs, len(fields))
	if len(targets) != 2 || argOf[0] != 1 || argOf[1] != 0 || argOf[2] != 1 {
		t.Errorf("targets %+v, args %v", targets, argOf)
	}
}
