// Why: range formatting must not touch text outside the range.
// What: TestLSPRangeFormatting, TestLSPRangeFormattingKeepsForms,
// TestLSPRangeFormattingSameCode.
// How: formats a range of a badly laid out file and checks the edits.

package lsp

import (
	"strings"
	"testing"

	"mk/internal/format"
)

// TestLSPRangeFormatting: only the changed lines inside the range are
// edited; a messy line outside it stays as it is.
func TestLSPRangeFormatting(t *testing.T) {
	t.Parallel()
	_, mainURI, _ := writeFixture(t)
	c := start(t)
	c.init(true)
	messy := strings.Replace(fixtureMain, "    var t := 0\n", "    var t   :=  0\n", 1)
	messy = strings.Replace(messy, "    return n * 2\n", "    return n * 2\n", 1)
	messy = strings.Replace(messy, "    _ = p.Width()\n", "    _ =   p.Width()\n", 1)
	c.open(mainURI, messy)
	line, _ := lineOf(t, messy, "var t   :=")
	var edits []textEdit
	c.result(c.call("textDocument/rangeFormatting", map[string]any{"textDocument": map[string]any{"uri": mainURI},
		"range": Range{Start: Position{line, 0}, End: Position{line + 1, 0}}, "options": map[string]any{"tabSize": 4, "insertSpaces": true}}), &edits)
	if len(edits) != 1 || edits[0].Range.Start.Line != line || edits[0].NewText != "    var t := 0\n" {
		t.Fatalf("range edits %+v, want the one line in the range", edits)
	}
	got := applyEdits(messy, edits)
	if !strings.Contains(got, "_ =   p.Width()") {
		t.Error("a line outside the range was formatted")
	}
	want, err := format.Source("main.mk", []byte(messy))
	must(t, err)
	if string(want) == got {
		t.Error("the whole file was formatted")
	}
	c.shutdown()
}

// TestLSPRangeFormattingKeepsForms: a range inside three `try` lines is laid
// out and not made half of a try block.
func TestLSPRangeFormattingKeepsForms(t *testing.T) {
	t.Parallel()
	_, mainURI, _ := writeFixture(t)
	c := start(t)
	c.init(true)
	src := "A(): E!void {\n    try B()\n\n    try   B()\n    try B()\n}\n"
	c.open(mainURI, src)
	var edits []textEdit
	c.result(c.call("textDocument/rangeFormatting", map[string]any{"textDocument": map[string]any{"uri": mainURI},
		"range": Range{Start: Position{2, 0}, End: Position{4, 0}}, "options": map[string]any{"tabSize": 4, "insertSpaces": true}}), &edits)
	if got, want := applyEdits(src, edits), strings.Replace(src, "try   B", "try B", 1); got != want {
		t.Errorf("got:\n%s\nwant:\n%s", got, want)
	}
	c.shutdown()
}

// TestLSPRangeFormattingSameCode: two guards that close up and a call that
// wraps leave as many lines as before; a line still gets its own code only.
func TestLSPRangeFormattingSameCode(t *testing.T) {
	t.Parallel()
	_, mainURI, _ := writeFixture(t)
	c := start(t)
	c.init(true)
	src := "A(a: bool, b: bool): int {\n    if a {\n        return 1\n    }\n    if b {\n        return 2\n    }\n" +
		"    x := SomeFunction(argument_number_one_is_long, argument_number_two_is_long, argument_number_three)\n    return x\n}\n"
	guard := strings.Replace(src, "if a {\n        return 1\n    }", "if a { return 1 }", 1)
	for v, text := range []string{src, strings.ReplaceAll(src, "\n", "\r\n")} {
		if v == 0 {
			c.open(mainURI, text)
		} else {
			c.change(mainURI, 2, text)
		}
		for _, r := range []struct {
			from, to int
			want     string
		}{{2, 2, src}, {1, 3, guard}, {1, 5, guard}} {
			var edits []textEdit
			c.result(c.call("textDocument/rangeFormatting", map[string]any{"textDocument": map[string]any{"uri": mainURI},
				"range": Range{Start: Position{r.from, 0}, End: Position{r.to, 1}}, "options": map[string]any{"tabSize": 4, "insertSpaces": true}}), &edits)
			want := r.want
			if v == 1 {
				want = strings.ReplaceAll(want, "\n", "\r\n")
			}
			if got := applyEdits(text, edits); got != want {
				t.Errorf("lines %d to %d: got %q, want %q", r.from, r.to, got, want)
			}
		}
	}
	c.shutdown()
}
