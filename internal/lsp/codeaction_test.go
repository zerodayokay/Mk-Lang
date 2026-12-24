// Why: a fix that does not compile must never be offered.
// What: TestLSPCodeActionsVerified and TestLSPCodeActionsRename.
// How: asks code actions on a diagnostic whose fix is recompiled first, and on
// reserved and duplicate names.

package lsp

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// TestLSPCodeActionsVerified: a compiles fix is
// recompiled before the editor offers it. The review's fixprobe: `try` in
// Main, whose set lacks fs.ReadText's errors, does not compile, so no
// "compiles:" action is offered for its E0802; a `try` that compiles keeps
// its action.
func TestLSPCodeActionsVerified(t *testing.T) {
	t.Parallel()
	for _, c := range []struct {
		name, text string
		want       bool // a compiles action stays
	}{
		{"downgraded", "import std.fs\n\nexport Main(sys: &System): WriteError!void {\n    s := fs.ReadText(sys.arena, sys.io, \"x.txt\")\n    var out := sys.Stdout()\n    try Print(mut out, \"{s}\", (s))\n}\n", false},
		{"a later error of its own", "error Bad\n\nMay(x: int): Bad!int {\n    if x < 0 {\n        fail Bad\n    }\n    return x\n}\n\nF(x: int): Bad!&int {\n    v := May(x)\n    n := v + 1\n    return &n\n}\n", false},
		{"kept", "Half(n: int): OutOfMemory!int {\n    return n / 2\n}\n\nUse(): OutOfMemory!void {\n    x := Half(3)\n    _ = x\n}\n", true},
	} {
		t.Run(c.name, func(t *testing.T) {
			path := filepath.Join(t.TempDir(), "main.mk")
			must(t, os.WriteFile(path, []byte(c.text), 0o644))
			uri := pathURI(path)
			cl := start(t)
			cl.init(true)
			cl.open(uri, c.text)
			p := cl.diagnostics(uri)
			var at []lspDiagnostic
			for _, d := range p.Diagnostics {
				if d.Code == "E0802" {
					at = append(at, d)
				}
			}
			if len(at) != 1 {
				t.Fatalf("diagnostics %+v, want one E0802", p.Diagnostics)
			}
			var acts []codeAction
			cl.result(cl.call("textDocument/codeAction", map[string]any{"textDocument": map[string]any{"uri": uri},
				"range": at[0].Range, "context": map[string]any{"diagnostics": at}}), &acts)
			kept := false
			for _, a := range acts {
				if strings.HasPrefix(a.Title, compilesTitle) {
					kept = true
				}
			}
			if kept != c.want {
				t.Errorf("compiles action offered %v, want %v: %+v", kept, c.want, acts)
			}
		})
	}
}

// TestLSPCodeActionsRename: the editor offers the edits of a rename that mk
// fix would write, every use included, and none where mk fix leaves the
// program: a name declared twice in one scope, or a taken one.
func TestLSPCodeActionsRename(t *testing.T) {
	t.Parallel()
	for _, c := range []struct {
		name, text, code string
		edits            int // in the one action; 0 when there is none
	}{
		{"keyword", "F(n: int): int {\n    gen := 3\n    if n != gen {\n        return gen\n    }\n    return n\n}\n", "E0102", 3},
		{"keyword beside a syntax error", "F(n: int): int {\n    gen := 3\n    x := )\n    return gen\n}\n", "E0102", 0},
		{"universe name", "F(): int {\n    fields := 4\n    fields_ := 7\n    return fields + fields_\n}\n", "E0102", 0},
		{"one spelling twice", "F(): int {\n    a := 4\n    a := a + 7\n    return a\n}\n", "E0206", 0},
		{"inner scope", "F(a: int): int {\n    if a > 0 {\n        a := 7\n        return a\n    }\n    return a\n}\n", "E0206", 2},
	} {
		t.Run(c.name, func(t *testing.T) {
			path := filepath.Join(t.TempDir(), "main.mk")
			must(t, os.WriteFile(path, []byte(c.text), 0o644))
			uri := pathURI(path)
			cl := start(t)
			cl.init(true)
			cl.open(uri, c.text)
			var at []lspDiagnostic
			for _, d := range cl.diagnostics(uri).Diagnostics {
				if d.Code == c.code {
					at = append(at, d)
				}
			}
			if len(at) != 1 {
				t.Fatalf("diagnostics %+v, want one %s", at, c.code)
			}
			var acts []codeAction
			cl.result(cl.call("textDocument/codeAction", map[string]any{"textDocument": map[string]any{"uri": uri},
				"range": at[0].Range, "context": map[string]any{"diagnostics": at}}), &acts)
			got := 0
			for _, a := range acts {
				if a.Edit != nil {
					got += len(a.Edit.Changes[uri])
				}
			}
			if got != c.edits {
				t.Errorf("%d edits offered, want %d: %+v", got, c.edits, acts)
			}
		})
	}
}
