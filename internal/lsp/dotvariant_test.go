// Why: `.Red` carries no enum name, so the lexical fallbacks of the server
// must not answer for it instead of the compiler.
//
// What: TestDotVariantServer: hover, go-to-definition, rename and
// completion on `.Red`.
//
// How: one small package behind the client of the session tests.

package lsp

import (
	"path/filepath"
	"strings"
	"testing"
)

func TestDotVariantServer(t *testing.T) {
	t.Parallel()
	src := `enum Color {
    Red
    Green
}

enum Light {
    Red
    Amber
}

Is(c: Color): bool {
    return c == .Red
}

export Main(sys: &System) {
    _ = Is(.Green)
    _ = Is(Color.Red)
    l: Light = .Red
    _ = l
}
`
	dir := t.TempDir()
	must(t, writeFile(filepath.Join(dir, "pkg.mk"), "const Package = pkg.Package(name: \"dot\", bins: [pkg.Bin(name: \"dot\", root: \".\")])\n"))
	path := filepath.Join(dir, "main.mk")
	must(t, writeFile(path, src))
	uri := pathURI(path)
	c := start(t)
	c.init(true)
	c.open(uri, src)
	if d := c.diagnostics(uri); len(d.Diagnostics) != 0 {
		t.Fatalf("fixture failed to check: %+v", d.Diagnostics)
	}

	line, col := lineOf(t, src, "c == .Red")
	pos := at(uri, line, col+len("c == .R"))
	var hv hover
	c.result(c.call("textDocument/hover", pos), &hv)
	if !strings.Contains(hv.Contents.Value, "Color.Red") {
		t.Errorf("hover on .Red: %q", hv.Contents.Value)
	}
	var defs []Location
	c.result(c.call("textDocument/definition", pos), &defs)
	if len(defs) != 1 || defs[0].Range.Start.Line != 1 {
		t.Errorf("definition of .Red: %+v, want Color's line 1", defs)
	}

	// The dot stays, Light's Red stays, and the long form follows.
	pos["newName"] = "Crimson"
	var we workspaceEdit
	c.result(c.call("textDocument/rename", pos), &we)
	lines := strings.Split(src, "\n")
	var got []string
	for _, e := range we.Changes[uri] {
		if e.NewText != "Crimson" || e.Range.Start.Line != e.Range.End.Line {
			t.Errorf("edit %+v", e)
			continue
		}
		l := lines[e.Range.Start.Line]
		got = append(got, l[:e.Range.Start.Character]+e.NewText+l[e.Range.End.Character:])
	}
	text := strings.Join(got, "\n")
	for _, want := range []string{"    Crimson", "    return c == .Crimson", "    _ = Is(Color.Crimson)"} {
		if !strings.Contains(text, want) {
			t.Errorf("rename gives\n%s\nwithout %q", text, want)
		}
	}
	if len(got) != 3 {
		t.Errorf("%d edits:\n%s", len(got), text)
	}

	text2 := strings.Replace(src, "Is(.Green)", "Is(.)", 1)
	c.change(uri, 2, text2)
	items := completeAt(t, c, uri, text2, "Is(.)", len("Is(."))
	if _, ok := items["Green"]; !ok || len(items) != 2 {
		t.Errorf("completion after `Is(.`: %v, want Red and Green", items)
	}
	c.shutdown()
}
