// Why: no error in the edited function shows only that none was looked for.
// A body is lowered and borrow-checked only in a module with no other
// diagnostic, so a fix could be called compiled when the borrow check had
// not run.
//
// What: bodyMark, the evidence that a unit went through every phase;
// markBodies, which records it; passErrors, which lets a recheck go past
// errors that cannot reach a body; and verifier.unchecked, which reads the
// evidence for the items a fix edits.
//
// How: a recheck (Config.everyPhase) marks each unit it checked. It also
// lowers the bodies of a module whose diagnostics are all unused names or lie
// in a function's body, and the bodies of its importers: what a function
// declares does not depend on its body. A function with such an error in it
// holds names of no type and is left out. Where nothing marks a body as
// checked, it was not.

package driver

import (
	"slices"

	"mk/internal/ast"
	"mk/internal/diag"
	"mk/internal/eval"
	"mk/internal/source"
	"mk/internal/types"
)

// bodyMark is one unit of a check: where it is, and whether it was checked,
// lowered and borrow-checked.
type bodyMark struct {
	at   source.Span
	done bool
	// cached: the module was read from the cache with a diagnostic. It holds
	// none of the borrow check's results but its errors, so a body it has no
	// other error in was checked.
	cached bool
}

// passErrors reports whether m's bodies can be lowered though m or a module it
// depends on has a diagnostic. It notes the items to leave out.
func (b *build) passErrors(m *modNode) bool {
	if !b.w.cfg.everyPhase || m.cmod == nil || len(m.cmod.Diags) > 0 || m.cmod.TypePoisonAt.IsValid() {
		return false
	}
	for _, d := range m.deps {
		if d.state.Load() != modDoneClean && !d.declared {
			return false
		}
	}
	for _, d := range m.diags {
		if d.Code == diag.E0208 {
			continue // the name has its type
		}
		it := bodyAround(m, d.At)
		if d.Phase != diag.PhaseNames || it == nil {
			return false
		}
		m.leftOut = append(m.leftOut, it.Span())
	}
	return true
}

// bodyAround is the function or test of m whose body holds at.
func bodyAround(m *modNode, at source.Span) ast.Item {
	for _, f := range m.files {
		if f.ast == nil || f.src == nil || f.src.ID != at.File {
			continue
		}
		for _, it := range f.ast.Items {
			var body *ast.Block
			switch it := it.(type) {
			case *ast.FuncDecl:
				body = it.Body
			case *ast.TestItem:
				body = it.Body
			}
			if body != nil && at.Start >= body.Span().Start && at.End <= body.Span().End {
				return it
			}
		}
	}
	return nil
}

// leavesOut reports whether the unit it is in an item passErrors left out.
func (m *modNode) leavesOut(it *types.Item) bool {
	return m != nil && slices.ContainsFunc(m.leftOut, func(sp source.Span) bool {
		return sp.File == it.Span.File && it.Span.Start >= sp.Start && it.Span.Start <= sp.End
	})
}

// markBodies records which of m's units went through every phase.
func (b *build) markBodies(m *modNode, units []types.ItemID, res []unitResult) {
	if !b.w.cfg.everyPhase {
		return
	}
	for i, id := range units {
		e := b.w.sem5.body(id)
		done := len(res[i].flow) > 0 || e != nil && e.state == eval.BodyReady && !b.w.noFlow
		m.marks = append(m.marks, bodyMark{at: b.w.items.Get(id).Span, done: done})
	}
}

// marksOf gives the marks of the builds' modules, and the files of the modules
// whose clean result was read from the cache.
func marksOf(builds []*build) (marks []bodyMark, clean map[source.FileID]bool) {
	clean = map[source.FileID]bool{}
	for _, b := range builds {
		for _, m := range b.mods {
			marks = append(marks, m.marks...)
			if m.hit == nil || m.std {
				continue
			}
			if m.state.Load() != modDoneClean || len(m.fdiags) > 0 {
				for id := range m.hit.bodies {
					e := b.w.sem5.body(id)
					marks = append(marks, bodyMark{at: b.w.items.Get(id).Span, done: e != nil && e.state == eval.BodyReady, cached: true})
				}
				continue
			}
			for _, f := range m.files {
				if f.src != nil {
					clean[f.src.ID] = true
				}
			}
		}
	}
	return marks, clean
}

// unchecked says what after did not check of the items c edits, "" for
// nothing. own is set when that is so for a type error of the item itself,
// which the report shows beside the fix.
func (v *verifier) unchecked(c vcand, applied []diag.Edit, after Result) (why string, own bool) {
	if len(after.Report.Diags) == 0 {
		return "", false
	}
	sc := v.scope(c, applied)
	if sc == nil {
		return "the edited file was not read", false
	}
	var file source.FileID
	flow := slices.ContainsFunc(after.found, func(d *diag.Diagnostic) bool {
		f := after.Sources.File(d.At.File)
		return d.Phase == diag.PhaseFlow && f != nil && f.Path == sc.path && sc.in(d.At.Start)
	})
	seen, missing := 0, false
	for _, k := range after.marks {
		if f := after.Sources.File(k.at.File); f != nil && f.Path == sc.path && sc.in(k.at.Start) {
			file = k.at.File
			seen++
			missing = missing || !k.done && !(k.cached && flow)
		}
	}
	if seen >= sc.bodies && !missing {
		return "", false
	}
	for id := range after.cleanFiles {
		if f := after.Sources.File(id); f != nil && f.Path == sc.path {
			return "", false
		}
	}
	// The error that stands before the borrow check: one in the item, else
	// the first one that is not of the borrow check itself.
	var first *diag.Diagnostic
	for _, d := range after.found {
		if d.Phase >= diag.PhaseFlow || d.Code == diag.E0208 {
			continue
		}
		if d.At.File == file && file != source.NoFile && sc.in(d.At.Start) {
			first, own = d, d.Phase == diag.PhaseTypes
			break
		}
		if first == nil {
			first = d
		}
	}
	why = "the borrow check did not reach the function"
	if first != nil {
		why += ", " + first.Code.String() + " at " + posText(after, first.At) + " comes first"
	}
	return why, own
}
