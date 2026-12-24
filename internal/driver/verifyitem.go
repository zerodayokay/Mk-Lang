// Why: "compiles" is a promise about the code the reader is looking at. A fix
// that trades a type error for a borrow error a few lines on breaks it, and a
// report that moved to a later phase does not show that: the error may be new
// and stand in the function just edited.
//
// What: whyNotCompiles, the rule of a compiles fix recompiled alone, with
// nextInItems and editScope.
//
// How: the items a fix edits and the one its diagnostic is in must have, after
// it, no diagnostic of any phase that the report did not have there before.
// Errors elsewhere do not matter to an edit inside a body. An edit of a
// signature or a type changes what its users see, so there the package must
// not get worse either, or a clause's error must have moved to the callers.

package driver

import (
	"slices"
	"strings"

	"mk/internal/ast"
	"mk/internal/diag"
	"mk/internal/source"
	"mk/internal/syntax"
)

// whyNotCompiles is the note of compiles fix c when after, the recheck with c
// alone, refutes it, and "" when it holds.
func (v *verifier) whyNotCompiles(c vcand, after Result) string {
	next, inBody := v.nextInItems(c, c.d.Fixes[c.fix].Edits, after)
	if next != nil && !inBody && next.Code == c.d.Code && movedUp(after, v.base, c.d) {
		next = nil // a function that calls itself is its own caller
	}
	switch {
	case next != nil:
		return notCheckedPrefix + "recompiled, then " + next.Code.String() + ": " + firstClause(next.Message) + ")"
	case internalCount(after.Report) > internalCount(v.base.Report):
		return whyNoProgress
	case after.Report.HasPhase && after.Report.Phase < diag.PhaseNames:
		return notCheckedPrefix + "syntax errors elsewhere keep it from being compiled)"
	case !inBody && !better(after.Report, v.base.Report) && !movedUp(after, v.base, c.d):
		return whyNoProgress
	}
	return ""
}

// nextInItems is the first diagnostic after has in an item that c edits, or in
// the item of c's own diagnostic, beside those the base report had there other
// than c's; nil when there is none. applied are the edits after was checked
// with, c's and those of the other fixes of its group. inBody reports whether
// every edit of c lies inside a function's body.
func (v *verifier) nextInItems(c vcand, applied []diag.Edit, after Result) (next *diag.Diagnostic, inBody bool) {
	edits := c.d.Fixes[c.fix].Edits
	file := v.res.Sources.File(edits[0].Span.File)
	if file == nil {
		return nil, false
	}
	items, inBody := editScope(file, edits, c.d.At)
	var here []diag.Edit // applied may have edits of other files
	for _, e := range applied {
		if e.Span.File == file.ID {
			here = append(here, e)
		}
	}
	set := []fixCand{{path: file.Path, edits: here}}
	moves := movesOf(set)
	in := func(at uint32) bool {
		return slices.ContainsFunc(items, func(it source.Span) bool {
			return at >= moves.at(file.Path, it.Start).off && at <= moves.at(file.Path, it.End).off
		})
	}
	// The base's diagnostics are counted by code and line, the line as it is
	// after the edits.
	type key struct {
		code diag.Code
		line uint32
	}
	afterFile := func(r Result, d *diag.Diagnostic) *source.File {
		if f := r.Sources.File(d.At.File); f != nil && f.Path == file.Path {
			return f
		}
		return nil
	}
	text := &overlay{files: map[string]string{file.Path: file.Text}}
	text.apply(set)
	lineAt := func(off uint32) uint32 {
		return uint32(strings.Count(text.files[file.Path][:min(int(off), len(text.files[file.Path]))], "\n"))
	}
	had := map[key]int{}
	own := false
	for _, e := range v.base.Report.Diags {
		d := e.Diag
		if afterFile(v.base, d) == nil {
			continue
		}
		if !own && d.Code == c.d.Code && d.At.Start == c.d.At.Start && d.At.End == c.d.At.End && d.Message == c.d.Message {
			own = true // the one the fix is for
			continue
		}
		had[key{d.Code, lineAt(moves.at(file.Path, d.At.Start).off)}]++
	}
	found := slices.Clone(after.found)
	for _, e := range after.Report.Diags {
		if !slices.Contains(found, e.Diag) {
			found = append(found, e.Diag)
		}
	}
	slices.SortStableFunc(found, func(a, b *diag.Diagnostic) int {
		if a.Phase != b.Phase {
			return int(a.Phase) - int(b.Phase)
		}
		return int(a.At.Start) - int(b.At.Start)
	})
	seen := map[diagKeyAt]bool{}
	for _, d := range found {
		if d.At.File == source.NoFile || afterFile(after, d) == nil || !in(d.At.Start) {
			continue
		}
		at := diagKeyAt{d.Code, d.At, d.Message}
		if seen[at] {
			continue // the report drops a repeat too
		}
		seen[at] = true
		k := key{d.Code, lineAt(d.At.Start)}
		if had[k] > 0 {
			had[k]--
			continue
		}
		return d, inBody
	}
	return nil, inBody
}

// diagKeyAt is what makes two diagnostics repeats of each other (diag.Order).
type diagKeyAt struct {
	code diag.Code
	at   source.Span
	msg  string
}

// editScope is the spans of the file's items that the edits touch and of the
// one that holds at, and whether every edit lies inside a function's body.
func editScope(f *source.File, edits []diag.Edit, at source.Span) (items []source.Span, inBody bool) {
	file, _ := syntax.ParseFile(f, source.NewInterner(), syntax.Options{AllowBodiless: true})
	touched := func(sp source.Span) bool {
		if at.File == f.ID && at.Start >= sp.Start && at.Start <= sp.End {
			return true
		}
		return slices.ContainsFunc(edits, func(e diag.Edit) bool { return e.Span.Start <= sp.End && e.Span.End >= sp.Start })
	}
	var bodies []source.Span
	for _, it := range file.Items {
		if !touched(it.Span()) {
			continue
		}
		items = append(items, it.Span())
		ast.Inspect(it, func(n ast.Node) bool {
			var body *ast.Block
			switch n := n.(type) {
			case *ast.FuncDecl:
				body = n.Body
			case *ast.TestItem:
				body = n.Body
			case ast.Expr, ast.Stmt:
				return false
			}
			if body != nil {
				bodies = append(bodies, body.Span())
			}
			return body == nil
		})
	}
	for _, e := range edits {
		if !slices.ContainsFunc(bodies, func(b source.Span) bool { return e.Span.Start > b.Start && e.Span.End < b.End }) {
			return items, false
		}
	}
	return items, true
}

// firstClause is a message up to its first semicolon or line end.
func firstClause(msg string) string {
	if i := strings.IndexAny(msg, ";\n"); i > 0 {
		return msg[:i]
	}
	return msg
}
