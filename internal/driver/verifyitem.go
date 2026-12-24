// Why: "compiles" is a promise about the code the reader is looking at. A fix
// that trades a type error for a borrow error a few lines on breaks it, and a
// report that moved to a later phase does not show that: the error may be new
// and stand in the function just edited.
//
// What: recheck, one recompilation with some fixes applied, and its
// questions: whyNot, the rule of a compiles fix recompiled alone; sort, the
// same rule for each fix of a group; and nextInItems and scope, which they
// are made of.
//
// How: the items a fix edits and the one its diagnostic is in must have, after
// it, no diagnostic of any phase that the report did not have there before.
// Errors elsewhere do not matter to an edit inside a body. An edit of a
// signature or a type changes what its users see, so there the package must
// not get worse either, or a clause's error must have moved to the callers.
// A report may have a thousand fixes, so what a file's fixes share is worked
// out once per recompilation.

package driver

import (
	"slices"
	"strings"

	"mk/internal/ast"
	"mk/internal/diag"
	"mk/internal/source"
	"mk/internal/syntax"
)

// recheck is one recompilation: after, the result with the edits applied.
type recheck struct {
	v       *verifier
	after   Result
	applied []diag.Edit
	files   map[string]*editedFile
}

func (v *verifier) recheckOf(after Result, g []vcand) *recheck {
	rc := &recheck{v: v, after: after, files: map[string]*editedFile{}}
	for _, c := range g {
		rc.applied = append(rc.applied, c.d.Fixes[c.fix].Edits...)
	}
	return rc
}

// whyNot is the note of compiles fix c, applied alone, when the recheck
// refutes it, and "" when it holds.
func (rc *recheck) whyNot(c vcand) string {
	v, after := rc.v, rc.after
	next, inBody := rc.nextInItems(c)
	if code := c.d.Code; next == nil && !inBody && code != diag.E0601 && code != diag.E0602 && code != diag.E0604 {
		// Only a clause may leave its error to the callers.
		next = v.nextAnywhere(after)
	}
	if next != nil && !inBody && next.Code == c.d.Code && movedUp(after, v.base, c.d) {
		next = nil // a function that calls itself is its own caller
	}
	switch {
	case next != nil:
		return rc.refuted("recompiled", next)
	case internalCount(after.Report) > internalCount(v.base.Report):
		return whyNoProgress
	case after.Report.HasPhase && after.Report.Phase < diag.PhaseNames:
		return notCheckedPrefix + "syntax errors elsewhere keep it from being compiled)"
	case !inBody && !better(after.Report, v.base.Report) && !movedUp(after, v.base, c.d):
		return whyNoProgress
	}
	why, own := rc.unchecked(c)
	switch {
	case why == "":
	case own:
		v.note(c, why)
	default:
		return notCheckedPrefix + "recompiled, but " + why + ")"
	}
	return ""
}

// refuted is the note of a fix that leaves next, whose place is given as the
// line it has with the fix.
func (rc *recheck) refuted(how string, next *diag.Diagnostic) string {
	return notCheckedPrefix + how + ", then " + next.Code.String() + ": " + firstClause(next.Message) + ", at " + posText(rc.after, next.At) + ")"
}

// verdict is what a recheck with a group says of one fix: why it does not
// hold, "" when it does, and whether another fix of the group edits an item
// it edits, so that either may be the reason.
type verdict struct {
	c      vcand
	why    string
	shared bool
}

// sort judges each fix of the group by the items it edits. A fix of a
// signature is left to a recheck alone: what it changes for others is not
// told apart from what they change.
func (rc *recheck) sort(g []vcand) (good []vcand, bad []verdict) {
	type item struct {
		path  string
		start uint32
	}
	users := map[item]int{}
	notes := map[int]string{}
	var kept []int
	for i, c := range g {
		sc := rc.scope(c)
		if sc == nil {
			bad = append(bad, verdict{c: c, why: whyNoProgress})
			continue
		}
		for _, it := range sc.items {
			users[item{sc.f.path, it.Start}]++
		}
		next, inBody := rc.nextInItems(c)
		why, own := rc.unchecked(c)
		switch {
		case next != nil:
			bad = append(bad, verdict{c: c, why: rc.refuted("recompiled with other fixes", next)})
		case !inBody:
			bad = append(bad, verdict{c: c, why: notCheckedPrefix + "recompiled only with other fixes; over the bound of " + itoaQ(rc.v.budget) + " rechecks per report)"})
		case why != "" && !own:
			bad = append(bad, verdict{c: c, why: notCheckedPrefix + "recompiled, but " + why + ")"})
		default:
			good, kept = append(good, c), append(kept, i)
			if why != "" {
				notes[i] = why
			}
		}
	}
	for i := range bad {
		if sc := rc.scope(bad[i].c); sc != nil {
			bad[i].shared = slices.ContainsFunc(sc.items, func(it source.Span) bool { return users[item{sc.f.path, it.Start}] > 1 })
		}
	}
	if len(bad) == 0 {
		for _, i := range kept {
			if notes[i] != "" {
				rc.v.note(g[i], notes[i])
			}
		}
	}
	return good, bad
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

// codeLine is where a diagnostic stands, by line, in a file after the edits.
type codeLine struct {
	code diag.Code
	line uint32
}

// editedFile is one file of a recheck: its text and moves, and the
// diagnostics and body marks that lie in it.
type editedFile struct {
	path  string
	moves *moveMap
	text  string // after the edits
	// had counts the base report's diagnostics, their lines as after the
	// edits; found are the recheck's, of every phase, in phase order.
	had   map[codeLine]int
	found []*diag.Diagnostic
	marks []bodyMark
}

func (f *editedFile) line(off uint32) uint32 {
	return uint32(strings.Count(f.text[:min(int(off), len(f.text))], "\n"))
}

// file is the edited file of path, whose source before the edits is src.
func (rc *recheck) file(src *source.File) *editedFile {
	if f := rc.files[src.Path]; f != nil {
		return f
	}
	f := &editedFile{path: src.Path, had: map[codeLine]int{}}
	rc.files[src.Path] = f
	var here []diag.Edit // applied may have edits of other files
	for _, e := range rc.applied {
		if e.Span.File == src.ID {
			here = append(here, e)
		}
	}
	set := []fixCand{{path: src.Path, edits: here}}
	f.moves = movesOf(set)
	text := &overlay{files: map[string]string{src.Path: src.Text}}
	text.apply(set)
	f.text = text.files[src.Path]
	in := func(r Result, id source.FileID) bool {
		sf := r.Sources.File(id)
		return id != source.NoFile && sf != nil && sf.Path == src.Path
	}
	for _, e := range rc.v.base.Report.Diags {
		if in(rc.v.base, e.Diag.At.File) {
			f.had[codeLine{e.Diag.Code, f.line(f.moves.at(f.path, e.Diag.At.Start).off)}]++
		}
	}
	seen := map[diagKeyAt]bool{} // the report drops a repeat too
	add := func(d *diag.Diagnostic) {
		if at := (diagKeyAt{d.Code, d.At, d.Message}); in(rc.after, d.At.File) && !seen[at] {
			seen[at] = true
			f.found = append(f.found, d)
		}
	}
	for _, d := range rc.after.found {
		add(d)
	}
	for _, e := range rc.after.Report.Diags {
		add(e.Diag)
	}
	slices.SortStableFunc(f.found, func(a, b *diag.Diagnostic) int {
		if a.Phase != b.Phase {
			return int(a.Phase) - int(b.Phase)
		}
		return int(a.At.Start) - int(b.At.Start)
	})
	for _, k := range rc.after.marks {
		if in(rc.after, k.at.File) {
			f.marks = append(f.marks, k)
		}
	}
	return f
}

// scope is what a fix edits in a file: the spans, after the edits, of the
// items its edits touch and of the one that holds its diagnostic; how many
// bodies of functions, tests and fn literals they have; and whether every edit
// lies inside a function's body.
type scope struct {
	f      *editedFile
	items  []source.Span
	bodies int
	inBody bool
}

func (s *scope) in(at uint32) bool {
	return slices.ContainsFunc(s.items, func(it source.Span) bool { return at >= it.Start && at <= it.End })
}

// scope is the scope of c, nil when its file is not among the sources.
func (rc *recheck) scope(c vcand) *scope {
	edits := c.d.Fixes[c.fix].Edits
	src := rc.v.res.Sources.File(edits[0].Span.File)
	if src == nil {
		return nil
	}
	sc := &scope{f: rc.file(src)}
	inside := make([]bool, len(edits))
	for _, it := range rc.v.itemsOf(src) {
		touched := c.d.At.File == src.ID && c.d.At.Start >= it.at.Start && c.d.At.Start <= it.at.End
		for i, e := range edits {
			touched = touched || e.Span.Start <= it.at.End && e.Span.End >= it.at.Start
			for _, b := range it.bodies {
				inside[i] = inside[i] || e.Span.Start > b.Start && e.Span.End < b.End
			}
		}
		if touched {
			sc.items = append(sc.items, source.Span{Start: sc.f.moves.at(src.Path, it.at.Start).off, End: sc.f.moves.at(src.Path, it.at.End).off})
			sc.bodies += len(it.bodies) + it.literals
		}
	}
	sc.inBody = !slices.Contains(inside, false)
	return sc
}

// itemShape is one item of a file: its span, those of the bodies of the
// functions and tests in it, and how many fn literals it has.
type itemShape struct {
	at       source.Span
	bodies   []source.Span
	literals int
}

// itemsOf are the items of a file of the report, parsed once per report.
func (v *verifier) itemsOf(src *source.File) []itemShape {
	if its, ok := v.items[src.ID]; ok {
		return its
	}
	file, _ := syntax.ParseFile(src, source.NewInterner(), syntax.Options{AllowBodiless: true})
	var out []itemShape
	for _, it := range file.Items {
		sh := itemShape{at: it.Span()}
		ast.Inspect(it, func(n ast.Node) bool {
			var body *ast.Block
			switch n := n.(type) {
			case *ast.FuncDecl:
				body = n.Body
			case *ast.TestItem:
				body = n.Body
			case *ast.FnLit:
				sh.literals++
			}
			if body != nil {
				sh.bodies = append(sh.bodies, body.Span())
			}
			return true
		})
		out = append(out, sh)
	}
	if v.items == nil {
		v.items = map[source.FileID][]itemShape{}
	}
	v.items[src.ID] = out
	return out
}

// nextInItems is the first diagnostic of the recheck in an item that c edits,
// or in the item of c's own diagnostic, beside those the base report had there
// other than c's; nil when there is none.
func (rc *recheck) nextInItems(c vcand) (next *diag.Diagnostic, inBody bool) {
	sc := rc.scope(c)
	if sc == nil {
		return nil, false
	}
	had := map[codeLine]int{} // how many of a line's diagnostics are used up
	if c.d.At.File == c.d.Fixes[c.fix].Edits[0].Span.File {
		// The one the fix is for must be gone.
		had[codeLine{c.d.Code, sc.f.line(sc.f.moves.at(sc.f.path, c.d.At.Start).off)}] = 1
	}
	for _, d := range sc.f.found {
		if !sc.in(d.At.Start) {
			continue
		}
		k := codeLine{d.Code, sc.f.line(d.At.Start)}
		if had[k] < sc.f.had[k] {
			had[k]++
			continue
		}
		return d, sc.inBody
	}
	return nil, sc.inBody
}

// diagKeyAt is what makes two diagnostics repeats of each other (diag.Order).
type diagKeyAt struct {
	code diag.Code
	at   source.Span
	msg  string
}

// firstClause is a message up to its first semicolon or line end.
func firstClause(msg string) string {
	if i := strings.IndexAny(msg, ";\n"); i > 0 {
		return msg[:i]
	}
	return msg
}
