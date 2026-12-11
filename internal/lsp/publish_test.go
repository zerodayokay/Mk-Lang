// Why: a proposed public API must still typecheck at each private caller.
// What: make public on an inferred private signature.
// How: request a code action from an open buffer and apply it in memory.
package lsp

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestLSPPublishInferred(t *testing.T) {
	file := filepath.Join(t.TempDir(), "api.mk")
	uri := pathURI(file)
	const source = `Pick(a: str, b: str): str {
    _ = b
    return a
}
`
	must(t, os.WriteFile(file, []byte(source), 0644))
	c := start(t)
	c.init(true)
	c.open(uri, source)
	if p := c.diagnostics(uri); len(p.Diagnostics) > 0 {
		t.Fatalf("diagnostics %v", p.Diagnostics)
	}
	actions := actionsAt(t, c, uri, Range{})
	action, ok := titled(actions, "Make public")
	if !ok || action.Edit == nil {
		t.Fatalf("expected export edit in %+v", actions)
	}
	got := applyEdits(source, action.Edit.Changes[uri])
	if !strings.HasPrefix(got, "export Pick(a: str, b: str): str from a {") {
		t.Fatal(got)
	}
}

func TestLSPPublishChoices(t *testing.T) {
	file := filepath.Join(t.TempDir(), "pairs.mk")
	uri := pathURI(file)
	const src = `export struct Pair {
    export first: &int
    export second: &int
}

Split(a: &int, b: &int): Pair {
    return Pair(first: a, second: b)
}
`
	must(t, os.WriteFile(file, []byte(src), 0644))
	c := start(t)
	c.init(true)
	c.open(uri, src)
	if p := c.diagnostics(uri); len(p.Diagnostics) > 0 {
		t.Fatal(p.Diagnostics)
	}
	pos := Position{Line: 5, Character: 1}
	acts := actionsAt(t, c, uri, Range{Start: pos, End: pos})
	a, ok := titled(acts, "Make public with wider loans")
	if !ok || a.Edit == nil || !strings.Contains(applyEdits(src, a.Edit.Changes[uri]), "from a, b") {
		t.Fatal(acts)
	}
}

func TestLSPPublishAffectedCallers(t *testing.T) {
	file := filepath.Join(t.TempDir(), "pairs.mk")
	uri := pathURI(file)
	const src = `export struct Pair {
    export first: &int
    export second: &int
}

Split(a: &int, b: &int): Pair {
    return Pair(first: a, second: b)
}

One(): int {
    a := 10
    var b := 20
    pair := Split(&a, &b)
    b = 30
    return *pair.first + b
}

Two(): int {
    a := 1
    var b := 2
    pair := Split(&a, &b)
    b = 3
    return *pair.first + b
}
`
	must(t, os.WriteFile(file, []byte(src), 0644))
	c := start(t)
	c.init(true)
	c.open(uri, src)
	if p := c.diagnostics(uri); len(p.Diagnostics) > 0 {
		t.Fatal(p.Diagnostics)
	}
	pos := Position{Line: 5, Character: 1}
	acts := actionsAt(t, c, uri, Range{Start: pos, End: pos})
	a, ok := titled(acts, "Make public with wider loans")
	if !ok || a.Edit != nil || a.Disabled == nil || !strings.Contains(a.Disabled.Reason, "(2)") || !strings.Contains(a.Disabled.Reason, "One") || !strings.Contains(a.Disabled.Reason, "Two") {
		t.Fatalf("wider edit must flag both callers: %+v, %+v", acts, a.Disabled)
	}
}

func TestEffectDeclarations(t *testing.T) {
	const src = `export nosuspend noalloc Table.Index(&self): int
    valid_until self.Compact
{
    return self.i
}

interface Reader {
    noalloc Read(&self): int
}

noalloc() {}
`
	toks := scan(src)
	ds := decls(src, toks)
	if len(ds) != 3 || ds[0].Name != "Index" || ds[0].Owner != "Table" || !ds[0].Exported || !strings.Contains(src[ds[0].Start:ds[0].End], "return self") || len(ds[1].Children) != 1 || ds[1].Children[0].Name != "Read" || ds[2].Name != "noalloc" || selfType(src, code(toks), 0) != "Table" {
		t.Fatalf("effect modifiers changed symbol boundaries: %+v", ds)
	}
}
