// Why: hints, diagnostics and refactorings must agree on the open snapshot.
// What: TestLSPLifetimes.
// How: make the action edit an unsaved buffer, then verify warnings vanish.
package lsp

import (
	"path/filepath"
	"strings"
	"testing"
)

func TestLSPLifetimes(t *testing.T) {
	t.Parallel()
	text := `Take(sys: &System, stock: &Mutex[int]): Canceled|WriteError!void {
    var g := try stock.Lock(sys.io)
    defer g.Unlock()
    _ = *g.Ref()
    try sys.Print("one")
    try sys.Print("two")
    try sys.Print("three")
}
Move(sys: &System) {
    a := Arena.New(sys.heap).Must()
    b := a
    b.Free()
}
Same[T](x: T): T {
    return x
}
`
	dir := t.TempDir()
	must(t, writeFile(filepath.Join(dir, "pkg.mk"), "const Package = pkg.Package(name: \"lifetimes\")\n"))
	path := filepath.Join(dir, "main.mk")
	must(t, writeFile(path, "// disk\n"))
	uri := pathURI(path)
	c := start(t)
	c.init(false)
	defer c.shutdown()
	c.open(uri, text)
	diags := c.diagnostics(uri).Diagnostics
	if len(diags) != 4 {
		t.Fatalf("diagnostics %v", diags)
	}
	var hints []inlayHint
	c.result(c.call("textDocument/inlayHint", map[string]any{"textDocument": map[string]any{"uri": uri}, "range": map[string]any{"start": pos(0, 0), "end": pos(1000, 0)}}), &hints)
	labels := map[string]bool{}
	for _, h := range hints {
		labels[h.Label] = true
	}
	for _, label := range []string{"acquire g", "last use g", "cleanup g", "move a", "cleanup b"} {
		if !labels[label] {
			t.Errorf("missing %s: %v", label, labels)
		}
	}
	var changed string
	for _, a := range actionsAt(t, c, uri, Range{Position{1, 0}, Position{4, 0}}) {
		if a.Kind == "refactor.extract" {
			changed = applyEdits(text, a.Edit.Changes[uri])
		}
	}
	if !strings.Contains(changed, "    {\n        var g") || !strings.Contains(changed, "    }\n    try sys.Print") {
		t.Fatalf("edit %q", changed)
	}
	for _, a := range actionsAt(t, c, uri, Range{Position{1, 0}, Position{3, 0}}) {
		if a.Kind == "refactor.extract" {
			t.Fatal("g still used outside selection")
		}
	}
	c.change(uri, 2, changed)
	if ds := c.diagnostics(uri).Diagnostics; len(ds) != 0 {
		t.Fatalf("stale diagnostics %v", ds)
	}
}
