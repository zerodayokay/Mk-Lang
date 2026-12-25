// Why: wrapping partial statements or silently rebinding a name can break a
// program even when the resulting text parses.
// What: a preview-only, checked scope extraction for a sequence of siblings.
// How: select by syntax, preserve source trivia, check the proposed buffer
// in an isolated child session and never write to the caller's file.

package driver

import (
	"fmt"
	"path/filepath"
	"strconv"
	"strings"

	"mk/internal/ast"
	"mk/internal/lower"
	"mk/internal/source"
	"mk/internal/types"
)

type ScopeEdit struct {
	File           string       `json:"file"`
	Range          LifetimeSite `json:"range"`
	Replacement    string       `json:"replacement"`
	EarlierCleanup bool         `json:"earlier_cleanup"`
}

func (qx *queryIndex) extractAnswer(a *QueryAnswer, e qEntry, args []string) []string {
	first, err1 := strconv.Atoi(args[1])
	last, err2 := strconv.Atoi(args[2])
	if err1 != nil || err2 != nil || first < 1 || last < first {
		a.Found = false
		return []string{"expected positive first and last lines in source order"}
	}
	edit, why := qx.s.extractScope(e.module, e.id, first, last)
	if edit == nil {
		a.Found = false
		return []string{why}
	}
	a.ScopeEdit = edit
	text := fmt.Sprintf("checked edit for %s lines %d-%d", edit.File, first, last)
	if edit.EarlierCleanup {
		text += " (deferred cleanup will run earlier)"
	}
	return []string{text, edit.Replacement}
}

// ExtractScope uses one-based, inclusive source lines. Positions in the
// returned edit are offsets in normalized UTF-8, as in the session sources.
func (s *Session) ExtractScope(path string, first, last int) (*ScopeEdit, string) {
	f, ok := s.fileAt(path)
	if !ok || first < 1 || first > last || last > f.LineCount() {
		return nil, "selection is outside the file"
	}
	m, fi := s.moduleOfFile(f.ID)
	return s.extractScope(m, s.unitAt(m, fi, f.LineStart(first)), first, last)
}

func (s *Session) extractScope(m *modNode, id types.ItemID, first, last int) (*ScopeEdit, string) {
	const bad = "select complete consecutive statements in one checked function"
	if m == nil || m.cmod == nil || m.info == nil || id == types.NoItem || s.w.sem5 == nil {
		return nil, bad
	}
	it := s.w.items.Get(id)
	if it.Kind != types.KindFunc || m.std {
		return nil, bad
	}
	entry := s.w.sem5.body(id)
	if entry == nil || !entry.flowed || entry.mir == nil {
		return nil, bad
	}
	body := s.body(m, id)
	if body == nil || len(body.Diags) > 0 {
		return nil, bad
	}
	root, ok := lower.FromCheck(s.w.sem5.lcfg, s.w.sem5.chk, body).Root().(*ast.Block)
	if !ok {
		return nil, bad
	}
	f := s.w.sm.File(root.Span().File)
	if first < 1 || first > last || last > f.LineCount() {
		return nil, bad
	}
	start := f.LineStart(first)
	end := f.LineStart(last) + uint32(len(f.Line(last)))
	inTry := false
	var selected []ast.Stmt
	var rest []ast.Stmt
	ast.Inspect(root, func(n ast.Node) bool {
		if _, nested := n.(*ast.FnLit); nested {
			return false
		}
		block, ok := n.(*ast.Block)
		if !ok {
			return true
		}
		for i, stmt := range block.Stmts {
			sp := stmt.Span()
			if sp.Start < start || sp.End > end || int(f.LineCol(sp.Start).Line) != first {
				continue
			}
			if strings.TrimSpace(f.Text[start:sp.Start]) != "" {
				continue
			}
			for j := i; j < len(block.Stmts); j++ {
				finish := block.Stmts[j].Span().End
				if finish > end {
					break
				}
				if int(f.LineCol(finish).Line) != last {
					continue
				}
				tail := strings.TrimSpace(f.Text[finish:end])
				if tail != "" && !strings.HasPrefix(tail, "//") {
					continue
				}
				inTry = block.Try
				selected = block.Stmts[i : j+1]
				rest = block.Stmts[j+1:]
				return false
			}
		}
		return true
	})
	if len(selected) == 0 {
		return nil, bad
	}
	if inTry {
		return nil, "a `try` block holds only lines that can fail: select the whole block"
	}
	early := false
	names := map[source.Symbol]bool{}
	for _, stmt := range selected {
		switch n := stmt.(type) {
		case *ast.DeferStmt:
			if n.Onerr && len(rest) > 0 {
				return nil, "onerr must still cover failures in later statements"
			}
			early = len(rest) > 0
		case *ast.BindStmt:
			names[n.Name.Name] = true
		case *ast.DestructureStmt:
			if len(rest) > 0 {
				return nil, "cannot prove that all destructured bindings stay inside the selection"
			}
		}
	}
	// A successful recheck alone cannot rule out an unqualified use
	// silently resolving to an outer binding after extraction.
	for _, stmt := range rest {
		used := false
		ast.Inspect(stmt, func(n ast.Node) bool {
			if x, ok := n.(*ast.Ident); ok && names[x.Name] {
				used = true
			}
			return !used
		})
		if used {
			return nil, "a binding from the selection may be used later"
		}
	}
	indent := f.Text[start:selected[0].Span().Start]
	lines := strings.Split(f.Text[start:end], "\n")
	// Leave multiline literal contents intact. Reject edits whose rendering
	// would need to change the interior of such a token.
	multiline := false
	for _, stmt := range selected {
		ast.Inspect(stmt, func(n ast.Node) bool {
			switch n.(type) {
			case *ast.BasicLit, *ast.QuoteExpr:
				if strings.Contains(f.Slice(n.Span()), "\n") {
					multiline = true
				}
			}
			return !multiline
		})
	}
	if multiline {
		return nil, "selection contains a multiline literal or quote"
	}
	for i, line := range lines {
		if line != "" {
			lines[i] = "    " + line
		}
	}
	replacement := indent + "{\n" + strings.Join(lines, "\n") + "\n" + indent + "}"
	// SourceMap names are package-relative in directory builds and retain
	// the supplied prefix in single-file builds. The overlay reads OS paths.
	if m.tree == nil || m.tree.osRoot == "" {
		return nil, bad
	}
	rel, ok := strings.CutPrefix(f.Path, m.tree.prefix)
	if !ok || !filepath.IsLocal(filepath.FromSlash(rel)) {
		return nil, bad
	}
	path := filepath.Join(m.tree.osRoot, filepath.FromSlash(rel))
	if impact := s.ReplacementImpact(path, f.Text[:start]+replacement+f.Text[end:]); impact != "" {
		return nil, impact
	}
	return &ScopeEdit{s.w.sitePath(f.ID), site(f, source.Span{File: f.ID, Start: start, End: end}), replacement, early}, ""
}
