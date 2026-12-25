// Why: the editor shows a hole's name as a name, and a rename that missed one
// would break the program.
// What: TestLSPHoles, TestLSPHoleTyping, TestLSPHoleRenameText, TestHoleTokens.
// How: one checked file through the server; the scan on its own.

package lsp

import (
	"path/filepath"
	"strings"
	"testing"
)

const holeFixture = `struct Row {
    line: int
}

Parse(s: str): int {
    return s.Len()
}

export Main(sys: &System): WriteError!void {
    count := 3
    row := Row(line: 7)
    try sys.Print("{count} is {row.line:04}\n")
    try sys.Print("{taken}\n", (taken: Parse("{count}")))
}
`

func TestLSPHoles(t *testing.T) {
	t.Parallel()
	dir := t.TempDir()
	path := filepath.Join(dir, "main.mk")
	must(t, writeFile(path, holeFixture))
	uri := pathURI(path)
	c := start(t)
	c.init(true)
	c.open(uri, holeFixture)
	if d := c.diagnostics(uri); len(d.Diagnostics) != 0 {
		t.Fatalf("fixture does not check: %+v", d.Diagnostics)
	}
	line, col := lineOf(t, holeFixture, "{count} is")
	col++
	fline, fcol := lineOf(t, holeFixture, "line:04")
	for _, x := range []struct {
		line, col int
		hover     string
		def       Position
	}{{line, col + 1, "count: int", Position{9, 4}}, {fline, fcol, "line: int", Position{1, 4}}} {
		var h hover
		c.result(c.call("textDocument/hover", at(uri, x.line, x.col)), &h)
		if !strings.Contains(h.Contents.Value, x.hover) {
			t.Errorf("hover: %q, want %q", h.Contents.Value, x.hover)
		}
		m := c.call("textDocument/definition", at(uri, x.line, x.col))
		if !strings.Contains(string(m.Result), `"start":{"line":`+itoa(x.def.Line)+`,"character":`+itoa(x.def.Character)+`}`) {
			t.Errorf("definition: %s, want %+v", m.Result, x.def)
		}
	}
	rename := func(line, col int, name string) string {
		p := at(uri, line, col)
		p["newName"] = name
		m := c.call("textDocument/rename", p)
		if m.Error != nil {
			return m.Error.Message
		}
		var we workspaceEdit
		c.result(m, &we)
		text := strings.Split(holeFixture, "\n")
		for _, es := range we.Changes {
			for i := len(es) - 1; i >= 0; i-- {
				r := es[i].Range
				l := text[r.Start.Line]
				text[r.Start.Line] = l[:r.Start.Character] + es[i].NewText + l[r.End.Character:]
			}
		}
		return strings.Join(text, "\n")
	}
	want := strings.Replace(strings.Replace(holeFixture, "count :=", "n :=", 1), "{count} is", "{n} is", 1)
	if got := rename(line, col, "n"); got != want {
		t.Errorf("rename in the hole:\n%s", got)
	}
	if got := rename(9, 4, "n"); got != want {
		t.Errorf("rename at the declaration:\n%s", got)
	}
	want = strings.ReplaceAll(strings.ReplaceAll(holeFixture, "line:", "at:"), "row.at:04", "row.at:04")
	if got := rename(1, 4, "at"); got != want {
		t.Errorf("rename of the field:\n%s", got)
	}
	if got := rename(line, col, "taken"); !strings.Contains(got, "already used") {
		t.Errorf("rename to a hole's name: %s", got)
	}
	// Text is no name.
	tline, tcol := lineOf(t, holeFixture, "count}\")))")
	if m := c.call("textDocument/definition", at(uri, tline, tcol+1)); string(m.Result) != "null" && string(m.Result) != "[]" {
		t.Errorf("definition in text: %s", m.Result)
	}
	// The string's token is cut at the names.
	var st semanticTokens
	c.result(c.call("textDocument/semanticTokens/full", map[string]any{"textDocument": map[string]any{"uri": uri}}), &st)
	var classes []string
	l := 0
	for i := 0; i+4 < len(st.Data); i += 5 {
		l += int(st.Data[i])
		if l == line {
			classes = append(classes, tokenLegend[st.Data[i+3]])
		}
	}
	if got := strings.Join(classes, " "); !strings.HasSuffix(got, "string variable string variable string property string") {
		t.Errorf("tokens of the format's line: %s", got)
	}
	c.shutdown()
}

// TestLSPHoleTyping: while a hole is typed, no name counts as unused.
func TestLSPHoleTyping(t *testing.T) {
	t.Parallel()
	path := filepath.Join(t.TempDir(), "main.mk")
	src := "import std.math\n\nexport Main(sys: &System): WriteError!void {\n    name := 3\n    try sys.Print(\"HOLE\")\n}\n"
	must(t, writeFile(path, src))
	uri := pathURI(path)
	c := start(t)
	c.init(true)
	c.open(uri, strings.Replace(src, "HOLE", "{name} {math.Pi}", 1))
	if d := c.diagnostics(uri); len(d.Diagnostics) != 0 {
		t.Fatalf("fixture does not check: %+v", d.Diagnostics)
	}
	for i, x := range []struct{ hole, want string }{
		{"{", "E0706"}, {"{na", "E0706"}, {"{name", "E0706"}, {"{name:", "E0706"}, {"{}", "E0706"}, {"{na}", "E0201"},
		{"{name.} {math.Pi + 1}", "E0706"}, {"{name} {", "E0706"}, {"{name} {math.", "E0706"}, {"text", "E0208 E0208"},
	} {
		c.notify("textDocument/didChange", map[string]any{
			"textDocument":   map[string]any{"uri": uri, "version": i + 2},
			"contentChanges": []any{map[string]any{"text": strings.Replace(src, "HOLE", x.hole, 1)}}})
		var got []string
		for _, d := range c.diagnostics(uri).Diagnostics {
			got = append(got, d.Code)
		}
		if g := strings.Join(got, " "); g != x.want {
			t.Errorf("%s: %q, want %q", x.hole, g, x.want)
		}
	}
	c.shutdown()
}

// TestLSPHoleRenameText: a rename that goes by the text says why it stops at
// a name in a string.
func TestLSPHoleRenameText(t *testing.T) {
	t.Parallel()
	path := filepath.Join(t.TempDir(), "main.mk")
	src := "export Main(sys: &System): WriteError!void {\n    r := (x: 5)\n    try sys.Print(\"{r.x}\")\n}\n"
	must(t, writeFile(path, src))
	uri := pathURI(path)
	c := start(t)
	c.init(true)
	c.open(uri, src)
	if d := c.diagnostics(uri); len(d.Diagnostics) != 0 {
		t.Fatalf("fixture does not check: %+v", d.Diagnostics)
	}
	p := at(uri, 1, 10)
	p["newName"] = "q"
	if m := c.call("textDocument/rename", p); m.Error == nil || !strings.Contains(m.Error.Message, "an import or a record field does not edit strings") {
		t.Errorf("rename: %s %+v", m.Result, m.Error)
	}
	c.shutdown()
}

func TestHoleTokens(t *testing.T) {
	t.Parallel()
	for _, c := range []struct{ text, want string }{
		{`"{a} {b.c:04x} {{d}} {e:.2}"`, "a b c e"},
		{`"\u{ab} {} {1} {a b} {a.} {x"`, ""},
		{"\"\"\"\n{a}\n{b}\"\"\"", "a b"},
	} {
		var got []string
		for _, tk := range scan(c.text) {
			for _, h := range holeTokens(c.text, tk) {
				got = append(got, c.text[h.Start:h.End])
			}
		}
		if g := strings.Join(got, " "); g != c.want {
			t.Errorf("%s: %q, want %q", c.text, g, c.want)
		}
	}
}
