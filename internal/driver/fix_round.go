// Why: one round of mk fix has many fixes to try, and a few of them may be
// wrong. Those must neither be written nor hold the others back, and finding
// them must not cost a recompilation for each.
//
// What: fixTrial, which finds the fixes of one round that can be kept
// together; its bound maxTrials; and refuseFixes, which turns the ones a
// finished chain did not keep into alternatives.
//
// How: all fixes are tried at once. When that does not hold, the ones named as
// broken renames, or that have an error on what they wrote, are left out and
// the rest is tried again; when nothing is named the set is halved. Every
// trial is made from the round's own text with the fixes kept so far, so one
// round can keep several parts. What is left out comes back in the next round,
// where a fix is judged alone. The search is the same for the same text, so a
// chain that ended has nothing left for a second run.

package driver

import "mk/internal/diag"

// maxTrials bounds the recompilations of one round. A round that reaches it
// ends with what it has kept; the next one goes on, and a round that has kept
// nothing ends the chain.
const maxTrials = 40

// fixTrial is the search of one round.
type fixTrial struct {
	s     *Session
	ov    *overlay
	check func() (Result, *Session, error)
	// text and names are the package before the round, res its report.
	text  map[string]string
	names refMap
	res   Result
	left  int
	// kept is what holds so far, best and cur the check of it.
	kept []fixCand
	best Result
	cur  *Session
	// moved is set once a set was kept that is progress by a rule of its own,
	// not by fewer errors: the reports before and after are then of different
	// things, and no later set can be compared with them.
	moved bool
}

// run tries the fixes and leaves the overlay with the kept ones applied.
// Overlapping ones wait for the next round, unless nothing else is kept.
func (t *fixTrial) run(cands []fixCand) error {
	set := nonOverlapping(cands)
	if err := t.try(set); err != nil {
		return err
	}
	if len(t.kept) > 0 || len(set) == len(cands) {
		return nil
	}
	in := editsOf(set)
	for _, c := range cands {
		if !in[&c.edits[0]] && len(t.kept) == 0 {
			if err := t.try([]fixCand{c}); err != nil {
				return err
			}
		}
	}
	return nil
}

// inOrder are the kept ones among cands, in the order of the report.
func (t *fixTrial) inOrder(cands []fixCand) []fixCand {
	in := editsOf(t.kept)
	var out []fixCand
	for _, c := range cands {
		if in[&c.edits[0]] {
			out = append(out, c)
		}
	}
	return out
}

// editsOf tells the candidates of set from equal ones by their edits.
func editsOf(set []fixCand) map[*diag.Edit]bool {
	in := make(map[*diag.Edit]bool, len(set))
	for _, c := range set {
		in[&c.edits[0]] = true
	}
	return in
}

// try keeps as much of set, beside what is kept, as it can find.
func (t *fixTrial) try(set []fixCand) error {
	if len(set) == 0 || t.left == 0 || t.moved {
		return nil
	}
	t.left--
	all := append(append([]fixCand{}, t.kept...), set...)
	t.ov.restore(t.text)
	t.ov.apply(all)
	nres, ns, err := t.check()
	if err != nil {
		return err
	}
	fewer := better(nres.Report, t.best.Report)
	var bad []int
	if fewer || len(t.kept) == 0 && (clauseMovedUp(all, nres, t.res) || passedManifest(all, nres, t.res)) {
		if bad = brokenRenames(all, t.names, ns.namesOf(nres, t.ov), t.res, nres); len(bad) == 0 {
			t.kept, t.best, t.cur, t.moved = all, nres, ns, !fewer
			return nil
		}
	} else {
		bad = t.s.failedAt(all, nres, t.ov)
	}
	nres, ns = Result{}, nil // two sessions at once are enough
	t.ov.restore(t.text)
	t.ov.apply(t.kept)
	if len(set) == 1 {
		return nil
	}
	named := map[int]bool{}
	for _, i := range bad {
		if i >= len(t.kept) { // a kept fix held without this set
			named[i-len(t.kept)] = true
		}
	}
	if len(named) > 0 && len(named) < len(set) {
		var rest, out []fixCand
		for i, c := range set {
			if named[i] {
				out = append(out, c)
			} else {
				rest = append(rest, c)
			}
		}
		if err := t.try(rest); err != nil || len(t.kept) > 0 {
			return err // the named ones have their turn in the next round
		}
		return t.halves(out)
	}
	return t.halves(set)
}

func (t *fixTrial) halves(set []fixCand) error {
	if len(set) < 2 {
		return t.try(set)
	}
	if err := t.try(set[:len(set)/2]); err != nil {
		return err
	}
	return t.try(set[len(set)/2:])
}

// failedAt are the fixes of set that have an error on the text they wrote.
func (s *Session) failedAt(set []fixCand, nres Result, ov *overlay) []int {
	type span struct{ start, end uint32 }
	errs := map[string][]span{}
	for _, e := range nres.Report.Diags {
		if p := s.osPath(nres.Sources, e.Diag.At.File, ov); p != "" {
			errs[p] = append(errs[p], span{e.Diag.At.Start, e.Diag.At.End})
		}
	}
	var out []int
	moves := movesOf(set)
	for i, c := range set {
	edits:
		for k, e := range c.edits {
			start := moves.at(c.pathOf(k), e.Span.Start).off
			end := start + uint32(len(e.Text))
			for _, at := range errs[c.pathOf(k)] {
				if at.start <= end && start <= at.end {
					out = append(out, i)
					break edits
				}
			}
		}
	}
	return out
}

// refuseFixes turns the proven fixes of a chain that ended without them into
// alternatives.
func refuseFixes(cands []fixCand) {
	for i := range cands {
		if cands[i].d != nil {
			cands[i].demote()
		}
	}
}
