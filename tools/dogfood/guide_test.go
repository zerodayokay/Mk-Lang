// Why: readers need repeatable paths from a public name to evidence.
// What: check the operation guide against the reference and repository.
// How: resolve every file, check registrations and consumer call sites,
// and keep lookup labels distinct from resolved package identities.

package main

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestOperationLabels(t *testing.T) {
	c := newCoverage(referenceItems(t))
	for _, tc := range []struct{ sym, want string }{
		{"mk.std.core.Writer:Bytes", "std.core.Writer:Bytes"},
		{"mk.std.binary.Writer:Bytes", "std.binary.Writer:Bytes"},
		{"mk.std.core.ReadPortMut:Reader.0123456789abcdef", "std.text.Source:Reader"},
	} {
		got := c.linesOf(tc.sym)
		if len(got) != 1 || operationLookup("", got[0]) != tc.want {
			t.Errorf("%s did not find %s", tc.sym, tc.want)
		}
	}
	c.kits["demo_12345678.mod.Value:New"] = &LineCov{Kit: "demo"}
	c.kits["demo_76543210.mod.Value:New"] = &LineCov{Kit: "demo"}
	var e LibraryEvidence
	e.finish(c, &Report{})
	var ids []string
	for _, op := range e.Operations {
		if op.Lookup == "kit.demo.mod.Value:New" {
			ids = append(ids, op.ID)
		}
	}
	if len(ids) != 2 || ids[0] == ids[1] {
		t.Fatalf("different resolutions lost their identities: %q", ids)
	}
}

func TestOperationGuide(t *testing.T) {
	dir := filepath.Join("..", "..", "Dogfoods")
	data, err := os.ReadFile(filepath.Join(dir, "CHECKS.md"))
	if err != nil {
		t.Fatal(err)
	}
	std := map[string]bool{}
	for _, it := range referenceItems(t) {
		if f, ok := funcOfItem(&it); ok {
			std[f.String()] = true
		}
	}
	seen := map[string]bool{}
	for _, line := range strings.Split(string(data), "\n") {
		if !strings.HasPrefix(line, "| `") {
			continue
		}
		cells := strings.Split(strings.TrimSuffix(line, " |"), " | ")
		if len(cells) != 6 {
			t.Fatalf("want six columns in %q", line)
		}
		id := strings.Trim(strings.TrimPrefix(cells[0], "| "), "`")
		if seen[id] {
			t.Errorf("%s occurs twice", id)
		}
		seen[id] = true
		if rest, kit := strings.CutPrefix(id, "kit."); kit {
			name, _, _ := strings.Cut(rest, ".")
			if _, err := os.Stat(filepath.Join(dir, "..", "kits", name, "pkg.mk")); err != nil {
				t.Errorf("%s: %v", id, err)
			}
		} else if !std[id] {
			t.Errorf("%s is not in the reference", id)
		}
		for col := 1; col < len(cells); col++ {
			cell := cells[col]
			if col > 2 && cell == "—" {
				continue
			}
			label, path, ok := strings.Cut(cell, "](")
			if !ok || !strings.HasPrefix(label, "[") || !strings.HasSuffix(path, ")") {
				t.Errorf("%s: expected a link in %q", id, cell)
				continue
			}
			path = strings.TrimSuffix(path, ")")
			b, err := os.ReadFile(filepath.Join(dir, filepath.FromSlash(path)))
			if err != nil {
				t.Errorf("%s: %v", id, err)
				continue
			}
			text := string(b)
			switch col {
			case 3:
				target := strings.TrimPrefix(label, "[")
				if !strings.Contains(text, "test \""+target+"\"") && !strings.Contains(text, "func "+target+"(") {
					t.Errorf("%s: %s does not register %s", id, path, target)
				}
			case 5:
				op := id[strings.LastIndexAny(id, ".:")+1:]
				if !strings.Contains(text, "."+op+"(") {
					t.Errorf("%s: check the call in %s", id, path)
				}
			}
		}
	}
	if len(seen) == 0 {
		t.Fatal("guide lists no operations")
	}
}
