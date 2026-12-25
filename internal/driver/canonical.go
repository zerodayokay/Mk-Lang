// Why: doc/style.md's mechanical rules are meant to be applied by a tool,
// and a rewrite is only safe when the compiler proves it keeps the
// program's meaning.
//
// What: the round table canonicalRounds and the loop runCanonical that
// `mk fix --canonical` runs after the checking rounds, on a package that
// checks clean, plus the helpers applyProven, disjointRanges, unitBodies
// and IsRewriteRound.
//
// How: canonicalRounds run in the table's order; short form and the layout of
// mk fmt run after them, and the whole is repeated until nothing changes
// (canonical_run.go), and the release round (canonical_release.go) runs on
// E0701 with the checking rounds. Each round proposes text edits; the whole
// round is applied and the package rechecked, and when the result is not
// clean the edits of the declarations at fault are tried in smaller sets
// (canonical_prove.go): one bad candidate never disables a round. A round
// with `same` set also keeps an edit only when the middle form of the bodies
// it touched stays the same (mirnormal.go). A round rewrites only what it can
// prove the same, so each round's matcher is narrow: what it cannot prove
// it leaves. A round whose form the package's `mk` is too old for is held
// back, and only counted. `Or` is E0207, so its rewrite is that diagnostic's
// fix, which the checking rounds apply.

package driver

import (
	"fmt"
	"io"
	"slices"
	"sort"

	"mk/internal/ast"
	checker "mk/internal/check"
	"mk/internal/format"
	"mk/internal/source"
)

// canonicalRound is one canonical round of doc/style.md: its name, the release
// whose mk first reads the form it writes, and the edits it proposes over the
// clean package of session s.
type canonicalRound struct {
	name string
	// since is the zero Version for a form every release reads.
	since format.Version
	// same: the short form lowers to the middle form of the long one, so an
	// edit that changes a body's is refused, however well it checks.
	same    bool
	propose func(s *Session, res Result, ov *overlay) []fixCand
}

// canonicalRounds are the built rounds, in the order they run (short form and
// formatting run after them). Expression-shortening rounds run before `else-jump`,
// which runs before `for-bind` (since collapsing an inner braced `else` can make
// a `for` loop's optional expression single-line), which runs before `for-in`,
// and `field-shorthand` runs before `error-format`, so one run reaches a fixed point.
//
// The rounds of 0.16 that write `.Variant`, names in format holes and `is`
// belong before `deref-field`, in this order and with format.V016.
var canonicalRounds = []canonicalRound{
	{"value-arm", format.Version{}, false, (*Session).valueArms},
	{"field-shorthand", format.V014, false, (*Session).fieldShorthands},
	{"reborrow", format.V014, false, (*Session).reborrowElisions},
	{"zero-init", format.V014, false, (*Session).zeroInits},
	{"deref-field", format.Version{}, true, (*Session).derefFields},
	{"index-cast", format.Version{}, true, (*Session).indexCasts},
	{"unused-param", format.Version{}, true, (*Session).paramDiscards},
	{"else-jump", format.V014, false, (*Session).elseJumps},
	{"for-bind", format.V014, false, (*Session).forBinds},
	{"for-in", format.Version{}, false, (*Session).forIns},
	{"error-format", format.Version{}, false, (*Session).errorFormats},
	// A std.pkg field holding its empty value leaves pkg.mk
	// (manifest_canonical.go).
	{"manifest-empty", format.Version{}, false, (*Session).manifestEmpties},
}

// canonicalRun is one run of the rounds: cur and res hold the active clean
// session and result (dropped before rechecks so at most one Session lives at
// a time, nil when the next user has to check again), and check rechecks with
// the subject's syntax kept.
type canonicalRun struct {
	s       *Session
	cur     *Session
	res     Result
	ov      *overlay
	check   func() (Result, *Session, error)
	version format.Version
	changed map[string]bool
	// progress gets a line per recheck, for a run of minutes; may be nil.
	progress io.Writer
	// refused are the edits that did not hold, so a later pass does not try
	// them again (candKey).
	refused map[string]bool
}

// say writes a progress line.
func (r *canonicalRun) say(form string, args ...any) {
	if r.progress != nil {
		fmt.Fprintf(r.progress, "mk fix: "+form+"\n", args...)
	}
}

// clean makes cur the session of the overlay's text.
func (r *canonicalRun) clean() error {
	if r.cur != nil {
		return nil
	}
	res, ns, err := r.check()
	if err == nil {
		r.res, r.cur = res, ns
	}
	return err
}

// rounds runs the table over the clean package and returns the rounds that
// changed something.
func (r *canonicalRun) rounds() ([]FixRound, error) {
	var rounds []FixRound
	for _, rd := range canonicalRounds {
		if !r.version.AtLeast(rd.since) {
			continue // counted by held
		}
		fr := FixRound{Phase: rd.name}
		// A pass takes candidates whose ranges are disjoint; one nested in
		// another (an Or inside an Or's receiver, an arm inside an arm) is
		// proposed again by the next pass over the rewritten text.
		for pass := 0; pass < maxCanonicalPasses; pass++ {
			if err := r.clean(); err != nil {
				return rounds, err
			}
			cands := disjointRanges(r.fresh(rd.propose(r.cur, r.res, r.ov)))
			if len(cands) == 0 {
				break
			}
			r.say("%s: %d places", rd.name, len(cands))
			kept, err := r.prove(cands, rd.same)
			if err != nil {
				return rounds, err
			}
			if len(kept) == 0 {
				break
			}
			r.keep(&fr, kept)
		}
		if len(fr.Applied) > 0 {
			rounds = append(rounds, fr)
		}
	}
	return rounds, r.clean()
}

// keep records the candidates a round kept.
func (r *canonicalRun) keep(fr *FixRound, kept []fixCand) {
	sortCands(kept)
	for _, c := range kept {
		c.applied.path = c.path
		fr.Applied = append(fr.Applied, c.applied)
		r.changed[c.path] = true
	}
}

// held counts what the rounds the package's `mk` is too old for would write.
func (r *canonicalRun) held() ([]HeldRound, error) {
	var out []HeldRound
	for _, rd := range canonicalRounds {
		if r.version.AtLeast(rd.since) {
			continue
		}
		if err := r.clean(); err != nil {
			return nil, err
		}
		if n := len(rd.propose(r.cur, r.res, r.ov)); n > 0 {
			out = append(out, HeldRound{Phase: rd.name, Needs: rd.since.String(), Places: n})
		}
	}
	return out, nil
}

// maxCanonicalPasses bounds a round's passes over nested candidates.
const maxCanonicalPasses = 8

// disjointRanges keeps, in source order, the candidates whose edit range
// (first edit start to last edit end) overlaps no candidate kept before it
// in the same file. cands are in sortCands order.
func disjointRanges(cands []fixCand) []fixCand {
	var out []fixCand
	end := map[string]uint32{}
	for _, c := range cands {
		lo, hi := c.edits[0].Span.Start, c.edits[0].Span.End
		for _, e := range c.edits {
			lo, hi = min(lo, e.Span.Start), max(hi, e.Span.End)
		}
		if e, ok := end[c.path]; ok && lo < e {
			continue
		}
		end[c.path] = max(hi, lo+1)
		out = append(out, c)
	}
	return out
}

// applyProven applies cands together and keeps them when the package still
// checks clean; otherwise bisects (higher offsets first, so kept edits never
// shift earlier spans in the same file) to isolate failing candidates in
// O(log N) syntax-free probe checks, keeping zero Sessions on the bisect stack,
// then runs one check with subject syntax on the kept set. It returns the kept
// candidates and the last clean result.
func applyProven(cands []fixCand, ov *overlay, check func() (Result, *Session, error), probe func() (Result, error)) ([]fixCand, Result, *Session, error) {
	if len(cands) == 0 {
		return nil, Result{}, nil, nil
	}
	saved := ov.snapshot()
	batch := nonOverlapping(cands)
	ov.apply(batch)
	nres, ns, err := check()
	if err != nil {
		ov.restore(saved)
		return nil, Result{}, nil, err
	}
	if len(nres.Report.Diags) == 0 && len(batch) == len(cands) {
		return slices.Clone(cands), nres, ns, nil
	}
	// Release the failed Session before recursing so bisect never pins O(depth)
	// Sessions in memory.
	nres, ns = Result{}, nil
	ov.restore(saved)
	if len(cands) == 1 {
		return nil, Result{}, nil, nil
	}
	kept, err := bisectProven(cands, ov, probe)
	if err != nil {
		ov.restore(saved)
		return nil, Result{}, nil, err
	}
	if len(kept) == 0 {
		ov.restore(saved)
		return nil, Result{}, nil, nil
	}
	nres, ns, err = check()
	if err != nil || len(nres.Report.Diags) != 0 {
		ov.restore(saved)
		return nil, Result{}, nil, err
	}
	return kept, nres, ns, nil
}

// bisectProven splits cands (higher offsets first) using syntax-free probe
// checks so no Session or Result stays pinned across recursion frames. On
// success, ov holds the kept candidates applied.
func bisectProven(cands []fixCand, ov *overlay, probe func() (Result, error)) ([]fixCand, error) {
	if len(cands) == 0 {
		return nil, nil
	}
	mid := len(cands) / 2
	rightKept, err := bisectHalf(cands[mid:], ov, probe)
	if err != nil {
		return nil, err
	}
	leftKept, err := bisectHalf(cands[:mid], ov, probe)
	if err != nil {
		return nil, err
	}
	if len(leftKept) == 0 {
		return rightKept, nil
	}
	return append(slices.Clone(leftKept), rightKept...), nil
}

func bisectHalf(sub []fixCand, ov *overlay, probe func() (Result, error)) ([]fixCand, error) {
	if len(sub) == 0 {
		return nil, nil
	}
	saved := ov.snapshot()
	batch := nonOverlapping(sub)
	ov.apply(batch)
	nres, err := probe()
	clean := err == nil && len(nres.Report.Diags) == 0 && len(batch) == len(sub)
	nres = Result{}
	if err != nil {
		ov.restore(saved)
		return nil, err
	}
	if clean {
		return slices.Clone(sub), nil
	}
	ov.restore(saved)
	saved = nil
	if len(sub) == 1 {
		return nil, nil
	}
	return bisectProven(sub, ov, probe)
}

// unitBodies calls f with every typed body of the package's own modules
// (lspapi.go's re-check, memoized) and the file text of that body.
func (s *Session) unitBodies(ov *overlay, res Result, f func(b *checker.Body, path, text string)) {
	if s.memo() == nil {
		return
	}
	for _, m := range s.subjectMods() {
		if m.cmod == nil || m.info == nil {
			continue
		}
		for _, id := range s.unitsOf(m) {
			b := s.body(m, id)
			if b == nil || b.File == nil || b.Node == nil {
				continue
			}
			path := s.osPath(res.Sources, b.Node.Span().File, ov)
			if path == "" {
				continue
			}
			ov.mu.Lock()
			text := ov.files[path]
			ov.mu.Unlock()
			f(b, path, text)
		}
	}
}

// quietValue reports whether evaluating e early or late cannot be told
// apart: a literal, a name, a field path from one, or a negated literal.
func quietValue(e ast.Expr) bool {
	switch e := e.(type) {
	case *ast.BasicLit, *ast.Ident, *ast.VariantExpr:
		return true
	case *ast.FieldExpr:
		return e.X != nil && quietValue(e.X)
	case *ast.ParenExpr:
		return quietValue(e.X)
	case *ast.UnaryExpr:
		_, lit := e.X.(*ast.BasicLit)
		return lit && e.Op == ast.TokMinus
	}
	return false
}

// posText is a span's file:line:col for an AppliedFix.
func posText(res Result, sp source.Span) string {
	sf := res.Sources.File(sp.File)
	if sf == nil {
		return "?"
	}
	l, c := lineColOf(sf.Text, sp.Start)
	return sf.Path + ":" + itoaQ(l) + ":" + itoaQ(c)
}

// sortCands puts candidates in source order, file by file.
func sortCands(out []fixCand) {
	sort.SliceStable(out, func(i, j int) bool {
		if out[i].path != out[j].path {
			return out[i].path < out[j].path
		}
		return out[i].edits[0].Span.Start < out[j].edits[0].Span.Start
	})
}

// IsRewriteRound reports whether a FixRound phase is a rewrite of a clean
// package (short form or a canonical round): no diagnostic, no code.
func IsRewriteRound(phase string) bool {
	if phase == "short form" || phase == fsInfoPhase || phase == "pkg-sum" || phase == layoutPhase || phase == raisePhase {
		return true
	}
	for _, r := range canonicalRounds {
		if r.name == phase {
			return true
		}
	}
	return false
}
