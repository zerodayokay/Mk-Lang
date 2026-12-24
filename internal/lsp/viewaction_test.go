// Why: the editor offers a suggested edit with one key press, so it must be
// one that compiles, and a choice between meanings must not look like one.
// What: TestLSPViewActions.
// How: asks code actions on an array passed as a slice, on one whose view
// would outlive it, alone and beside an unused local elsewhere, and on a
// narrowing conversion.

package lsp

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// TestLSPViewActions: an array where a slice is expected offers `[..]` after
// it; a returned local array and a lossy conversion offer no edit.
func TestLSPViewActions(t *testing.T) {
	t.Parallel()
	const read = "Read(xs: []u8): int {\n    return xs.Len()\n}\n\n"
	const unused = "\nOther(): int {\n    z := 3\n    return 1\n}\n"
	for _, c := range []struct{ name, text, code, want string }{
		{"view", read + "Use(p: [4]u8): int {\n    return Read(p)\n}\n", "E0301", "Read(p[..])"},
		{"returned local", "Use(p: [4]u8): []u8 {\n    return p\n}\n", "E0301", ""},
		{"view beside an unused local", read + "Use(p: [4]u8): int {\n    return Read(p)\n}\n" + unused, "E0301", "Read(p[..])"},
		{"returned view beside an unused local", "Keep(xs: []u8): []u8 from xs {\n    return xs\n}\n\nUse(p: [4]u8): []u8 {\n    return Keep(p)\n}\n" + unused, "E0301", ""},
		{"narrowing", "Use(n: int): u8 {\n    return u8(n)\n}\n", "E0303", ""},
	} {
		t.Run(c.name, func(t *testing.T) {
			path := filepath.Join(t.TempDir(), "main.mk")
			must(t, os.WriteFile(path, []byte(c.text), 0o644))
			uri := pathURI(path)
			cl := start(t)
			cl.init(true)
			cl.open(uri, c.text)
			p := cl.diagnostics(uri)
			if strings.HasSuffix(c.text, unused) && len(p.Diagnostics) == 2 {
				p.Diagnostics = p.Diagnostics[:1]
			}
			if len(p.Diagnostics) != 1 || p.Diagnostics[0].Code != c.code {
				t.Fatalf("diagnostics %+v, want one %s", p.Diagnostics, c.code)
			}
			var acts []codeAction
			cl.result(cl.call("textDocument/codeAction", map[string]any{"textDocument": map[string]any{"uri": uri},
				"range": p.Diagnostics[0].Range, "context": map[string]any{"diagnostics": p.Diagnostics}}), &acts)
			var fixes []codeAction
			for _, a := range acts {
				if a.Edit != nil && strings.HasPrefix(a.Title, compilesTitle) {
					fixes = append(fixes, a)
				}
			}
			if c.want == "" {
				if len(fixes) != 0 {
					t.Errorf("actions %+v, want none", fixes)
				}
				return
			}
			if len(fixes) != 1 {
				t.Fatalf("actions %+v, want one", acts)
			}
			if out := applyEdits(c.text, fixes[0].Edit.Changes[uri]); !strings.Contains(out, c.want) {
				t.Errorf("applied:\n%s\nwant %s", out, c.want)
			}
		})
	}
}
