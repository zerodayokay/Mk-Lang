// Why: core.Writer and binary.Writer both have Bytes. Treating every
// like-named receiver as an alias credited binary with ordinary output.
// What: exact method attribution and aliases of standard library types.
// How: pass real symbol spellings through both reference and entry lookup,
// then check that the alias list agrees with the public type declarations.

package main

import (
	"maps"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"testing"
)

func TestCoverageMethodIdentity(t *testing.T) {
	c := newCoverage(referenceItems(t))
	for _, tc := range []struct{ sym, mod, start string }{
		{"std.core.Writer:Bytes", "std.core", "Writer.Bytes("},
		{"std.binary.Writer:Bytes", "std.binary", "Writer.Bytes("},
		{"std.binary.Writer:New", "std.binary", "Writer.New("},
		{"std.core.Duration:Nanos", "std.time", "Duration.Nanos("},
		{"std.core.Capped:New", "std.text", "Capped.New("},
		{"std.core.Sink:New.0123456789abcdef", "std.text", "Sink[S].New("},
		{"std.core.ReadPortMut:New.0123456789abcdef", "std.text", "Source[S].New("},
		{"std.core.ReadPortMut:Reader.0123456789abcdef", "std.text", "Source[S].Reader("},
	} {
		got := c.linesOf("mk." + tc.sym)
		if len(got) != 1 || got[0].Item.Mod != tc.mod || !strings.HasPrefix(got[0].Item.Text, tc.start) {
			var ids []string
			for _, lc := range got {
				ids = append(ids, lc.Item.ID())
			}
			t.Errorf("%s: got %q, want only %s %s", tc.sym, ids, tc.mod, tc.start)
		}
	}
	for _, absent := range []string{"mk.std.core.Writer:New", "mk.std.core.AtomicInt:New", "mk.std.core.Sink:Log"} {
		if got := c.linesOf(absent); len(got) != 0 {
			t.Errorf("%s matched %q", absent, got[0].Item.ID())
		}
	}
	c.addRefs("output", []Use{{Item: "std.core.Writer:Bytes", Sites: []string{"src/main.mk:1:1"}}}, nil)
	c.addRefs("pack", []Use{{Item: "std.binary.Writer:Bytes", Sites: []string{"src/pack.mk:1:1"}}}, nil)
	for _, lc := range c.lines {
		if !strings.HasPrefix(lc.Item.Text, "Writer.Bytes(") {
			continue
		}
		want := "output"
		if lc.Item.Mod == "std.binary" {
			want = "pack"
		}
		if !slices.Equal(lc.Refs, []string{want}) {
			t.Errorf("%s: %v, want %s", lc.Item.ID(), lc.Refs, want)
		}
	}
}

// Check aliases for the receivers that actually occur in the reference.
// This stays in the test so the report needs no directory scan at run time.
func TestCoverageCoreAliases(t *testing.T) {
	receivers := map[string]bool{}
	for _, it := range referenceItems(t) {
		if f, ok := funcOfItem(&it); ok && f.Recv != "" && f.Mod != "std.core" {
			receivers[f.Mod+"."+f.Recv] = true
		}
	}
	root := filepath.Join("..", "..", "std")
	aliases := map[string]string{}
	alias := regexp.MustCompile(`(?m)^export type (\w+)(?:\[[^\]]*\])? = core\.(\w+)(?:\[[^\]]*\])?\s*$`)
	err := filepath.WalkDir(root, func(path string, d os.DirEntry, err error) error {
		if err != nil {
			return err
		}
		if d.IsDir() || !strings.HasSuffix(path, ".mk") {
			return nil
		}
		dir, err := filepath.Rel(root, filepath.Dir(path))
		if err != nil {
			return err
		}
		mod := "std." + strings.ReplaceAll(filepath.ToSlash(dir), "/", ".")
		b, err := os.ReadFile(path)
		if err != nil {
			return err
		}
		for _, m := range alias.FindAllSubmatch(b, -1) {
			key := mod + "." + string(m[1])
			if receivers[key] {
				aliases[key] = string(m[2])
			}
		}
		return nil
	})
	if err != nil {
		t.Fatal(err)
	}
	if !maps.Equal(aliases, coreReceivers) {
		t.Fatalf("core aliases in reference: got %v, want %v", coreReceivers, aliases)
	}
}
