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
	edits := c.d.Fixes[c.fix].Edits
	next, inBody := v.nextInItems(c, edits, after)
	if code := c.d.Code; next == nil && !inBody && code != diag.E0601 && code != diag.E0602 && code != diag.E0604 {
		// Only a clause may leave its error to the callers.
		next = v.nextAnywhere(after)
	}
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
	why, own := v.unchecked(c, edits, after)
	switch {
	case why == "":
	case own:
		v.note(c, why)
	default:
		return notCheckedPrefix + "recompiled, but " + why + ")"
	}
	return ""
}

// note adds to a compiles fix what its recheck could not look at because the
// function has a type error of its own beside the one the fix is for.
func (v *verifier) note(c vcand, why string) {
	c.d.Fixes[c.fix].Why += " (its types are checked, its borrows are not: " + why + ")"
}

// nextAnywhere is a diagnostic of after that the base check did not have, the
// ones hidden behind an earlier phase included, nil when there is none. An
// edit may have moved the lines, so a diagnostic is known by its message.
func (v *verifier) nextAnywhere(after Result) *diag.Diagnostic {
	had := map[string]int{}
	key := func(r Result, d *diag.Diagnostic) string {
		path := ""
		if f := r.Sources.File(d.At.File); f != nil {
			path = f.Path
		}
		return path + " " + d.Code.String() + " " + d.Message
	}
	all := v.base.found
	if len(all) == 0 { // the final report of mk fix, which hides nothing
		for _, e := range v.base.Report.Diags {
			all = append(all, e.Diag)
		}
	}
	for _, d := range all {
		had[key(v.base, d)]++
	}
	for _, d := range after.found {
		k := key(after, d)
		if had[k] == 0 {
			return d
		}
		had[k]--
	}
	return nil
}

// scope is where the items a fix edits stand after the edits applied.
type scope struct {
	path string
	// items are the spans before the edits, bodies how many functions, tests
	// and fn literals have a body in them.
	items  []source.Span
	bodies int
	inBody bool // every edit lies inside a function's body
	moves  moveMap
	text   string // the file's text after the edits
}

func (s *scope) in(at uint32) bool {
	return slices.ContainsFunc(s.items, func(it source.Span) bool {
		return at >= s.moves.at(s.path, it.Start).off && at <= s.moves.at(s.path, it.End).off
	})
}

func (s *scope) line(off uint32) uint32 {
	return uint32(strings.Count(s.text[:min(int(off), len(s.text))], "\n"))
}

// scope is the scope of c, nil when its file is not among the sources.
func (v *verifier) scope(c vcand, applied []diag.Edit) *scope {
	edits := c.d.Fixes[c.fix].Edits
	file := v.res.Sources.File(edits[0].Span.File)
	if file == nil {
		return nil
	}
	sc := &scope{path: file.Path}
	sc.items, sc.bodies, sc.inBody = editScope(file, edits, c.d.At)
	var here []diag.Edit // applied may have edits of other files
	for _, e := range applied {
		if e.Span.File == file.ID {
			here = append(here, e)
		}
	}
	set := []fixCand{{path: file.Path, edits: here}}
	sc.moves = movesOf(set)
	text := &overlay{files: map[string]string{file.Path: file.Text}}
	text.apply(set)
	sc.text = text.files[file.Path]
	return sc
}

// nextInItems is the first diagnostic after has in an item that c edits, or in
// the item of c's own diagnostic, beside those the base report had there other
// than c's; nil when there is none. applied are the edits after was checked
// with, c's and those of the other fixes of its group. inBody reports whether
// every edit of c lies inside a function's body.
func (v *verifier) nextInItems(c vcand, applied []diag.Edit, after Result) (next *diag.Diagnostic, inBody bool) {
	sc := v.scope(c, applied)
	if sc == nil {
		return nil, false
	}
	inBody = sc.inBody
	// The base's diagnostics are counted by code and line, the line as it is
	// after the edits.
	type key struct {
		code diag.Code
		line uint32
	}
	afterFile := func(r Result, d *diag.Diagnostic) *source.File {
		if f := r.Sources.File(d.At.File); f != nil && f.Path == sc.path {
			return f
		}
		return nil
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
		had[key{d.Code, sc.line(sc.moves.at(sc.path, d.At.Start).off)}]++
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
		if d.At.File == source.NoFile || afterFile(after, d) == nil || !sc.in(d.At.Start) {
			continue
		}
		at := diagKeyAt{d.Code, d.At, d.Message}
		if seen[at] {
			continue // the report drops a repeat too
		}
		seen[at] = true
		k := key{d.Code, sc.line(d.At.Start)}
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
// one that holds at, how many bodies of functions, tests and fn literals they
// have, and whether every edit lies inside a function's body.
func editScope(f *source.File, edits []diag.Edit, at source.Span) (items []source.Span, count int, inBody bool) {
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
			if _, lit := n.(*ast.FnLit); lit {
				count++
			}
			return true
		})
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
	count += len(bodies)
	for _, e := range edits {
		if !slices.ContainsFunc(bodies, func(b source.Span) bool { return e.Span.Start > b.Start && e.Span.End < b.End }) {
			return items, count, false
		}
	}
	return items, count, true
}

// firstClause is a message up to its first semicolon or line end.
func firstClause(msg string) string {
	if i := strings.IndexAny(msg, ";\n"); i > 0 {
		return msg[:i]
	}
	return msg
}
