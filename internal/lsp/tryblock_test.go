// Why: the calls of a try block carry a `try` that stands nowhere in the
// text; an editor feature that looked for it would mark the wrong token.
//
// What: TestLSPTryBlock.
//
// How: one file with a try block: its semantic tokens, the hover on a call
// and on the block's keyword, and the references of a function called there.

package lsp

import (
	"path/filepath"
	"strings"
	"testing"
)

const tryBlockFixture = `// Source: a try block.
error Bad

Get(i: int): Bad!int {
    if i > 1 {
        fail Bad
    }
    return i
}

All(): Bad!int {
    var sum := 0
    try {
        sum = Get(1)
        _ = Get(0)
    }
    return sum
}
`

func TestLSPTryBlock(t *testing.T) {
	t.Parallel()
	path := filepath.Join(t.TempDir(), "try.mk")
	must(t, writeFile(path, tryBlockFixture))
	uri := pathURI(path)
	c := start(t)
	c.init(true)
	c.open(uri, tryBlockFixture)
	c.diagnostics(uri)
	at := func(sub string, off int) map[string]any {
		line, col := lineOf(t, tryBlockFixture, sub)
		return map[string]any{"textDocument": map[string]any{"uri": uri}, "position": map[string]any{"line": line, "character": col + off}}
	}
	var st semanticTokens
	c.result(c.call("textDocument/semanticTokens/full", doc(uri)), &st)
	toks := decodeTokens(st.Data)
	for _, w := range []struct {
		sub string
		off int
		cl  tokClass
	}{{"sum = Get(1)", 0, classVariable}, {"sum = Get(1)", 6, classFunction}, {"_ = Get(0)", 4, classFunction}} {
		line, col := lineOf(t, tryBlockFixture, w.sub)
		if got, ok := toks[[2]int{line, col + w.off}]; !ok || got[1] != int(w.cl) {
			t.Errorf("%q+%d: %v (ok %v), want class %s", w.sub, w.off, got, ok, tokenLegend[w.cl])
		}
	}
	var h struct {
		Contents struct {
			Value string `json:"value"`
		} `json:"contents"`
	}
	c.result(c.call("textDocument/hover", at("sum = Get(1)", 7)), &h)
	if !strings.Contains(h.Contents.Value, "Get(i: int): Bad!int") {
		t.Errorf("hover on a line's call: %q", h.Contents.Value)
	}
	c.result(c.call("textDocument/hover", at("try {", 1)), &h)
	if !strings.Contains(h.Contents.Value, "try") || strings.Contains(h.Contents.Value, "Here:") {
		t.Errorf("hover on the block's keyword: %q", h.Contents.Value)
	}
	refs := at("Get(i: int)", 0)
	refs["context"] = map[string]any{"includeDeclaration": false}
	var locs []Location
	c.result(c.call("textDocument/references", refs), &locs)
	if len(locs) != 2 {
		t.Errorf("references of Get: %v, want 2", locs)
	}
	c.shutdown()
}
