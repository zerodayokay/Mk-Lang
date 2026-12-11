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
