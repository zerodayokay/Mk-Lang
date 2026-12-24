// Why: a rename that misses a use, or lets a use fall to another declaration
// of the new name, can leave a program that checks and means something else.
// Fewer diagnostics do not show that the names still mean what they did.
//
// What: namesOf, what every name of the package files resolves to;
// brokenRenames with its rules sameBinding and movedTogether; and
// recordRenames, the names a chain has changed.
//
// How: the fix loop asks brokenRenames about each set it would keep. Every
// name is followed from its place before the edits to its place after them.
// When the package resolved before the rename, the names that shared a
// declaration with a renamed one must be those that share one with it after.
// A keyword was no name before, so there the renamed names and their
// declarations must be a group of their own. A keyword rename in a package
// that still has syntax errors resolves nothing: then no new one may stand at
// the old spelling.

package driver

import (
	"slices"
	"strings"

	"mk/internal/ast"
	"mk/internal/diag"
	"mk/internal/resolve"
	"mk/internal/source"
)

// refMap is what each name resolves to, by file and offset.
type refMap map[string]map[uint32]resolve.Ref

// namesOf is the resolved names of the package files, empty when the check
// stopped before names were resolved.
func (s *Session) namesOf(res Result, ov *overlay) refMap {
	out := refMap{}
	if s == nil || s.w == nil || s.w.in == nil || res.Sources == nil {
		return out
	}
	for _, m := range s.subjectMods() {
		if m.info == nil {
			continue
		}
		for _, fi := range m.info.Files {
			path := ""
			if fi != nil {
				path = s.osPath(res.Sources, fi.FileID, ov)
			}
			if path == "" {
				continue
			}
			at := map[uint32]resolve.Ref{}
			for _, n := range m.info.Names(fi, s.w.in) {
				switch n.Ref.Kind {
				case resolve.RefNone, resolve.RefPoison, resolve.RefPending, resolve.RefDeferred:
				default:
					at[n.Span.Start] = n.Ref
				}
			}
			out[path] = at
		}
	}
	return out
}

// isRename reports whether the candidate renames a declaration: the fix of a
// reserved, duplicate or miscased name.
func (c *fixCand) isRename() bool {
	return c.d != nil && (c.d.Code == diag.E0102 || c.d.Code == diag.E0206 || c.d.Code == diag.E0207)
}

// place is a name's position.
type place struct {
	path string
	off  uint32
}

// brokenRenames are the renames of set, by index, that did not move a
// declaration and its uses together. before and after are the package's names
// without and with the set, res and nres the two reports.
func brokenRenames(set []fixCand, before, after refMap, res, nres Result) []int {
	var bad []int
	moves := movesOf(set)
	for i := range set {
		c := &set[i]
		if !c.isRename() {
			continue
		}
		edited := map[place]bool{} // the renamed names, where they stand after
		for k, e := range c.edits {
			if name, ok := newName(e); ok {
				p := moves.at(c.pathOf(k), e.Span.Start)
				p.off += uint32(name)
				edited[p] = true
			}
		}
		ok := true
		switch {
		case len(after[c.path]) == 0:
			ok = c.d.Code != diag.E0102 || !newErrorAt(c, moves, res, nres)
		case len(before[c.path]) == 0:
			ok = movedTogether(edited, after)
		default:
			ok = sameBinding(c, moves, before, after)
		}
		if !ok {
			bad = append(bad, i)
		}
	}
	return bad
}

// newName is the offset in an edit's text of the name it writes: `n2`, or the
// value in `n: n2`. ok is false for a label put before an operand.
func newName(e diag.Edit) (off int, ok bool) {
	if e.Span.Start == e.Span.End {
		return 0, false
	}
	return strings.LastIndexByte(e.Text, ' ') + 1, true
}

// movedTogether reports whether the names edited are all the names of the
// declarations they resolve to. One that resolves to nothing is an error of
// its own, reported as such.
func movedTogether(edited map[place]bool, after refMap) bool {
	groups := map[resolve.Ref]bool{}
	for p := range edited {
		if r := after[p.path][p.off]; r.Kind != resolve.RefNone {
			if r.Kind != resolve.RefLocal && r.Kind != resolve.RefParam {
				return false
			}
			groups[r] = true
		}
	}
	for path, names := range after {
		for off, r := range names {
			if groups[r] && !edited[place{path, off}] {
				return false
			}
		}
	}
	return true
}

// sameBinding reports whether the names that shared a declaration with one
// that c renames before the set are those that do after it.
func sameBinding(c *fixCand, moves moveMap, before, after refMap) bool {
	// was and is pair each declaration of a renamed name before the set with
	// the one after it.
	was, is := map[resolve.Ref]resolve.Ref{}, map[resolve.Ref]resolve.Ref{}
	// A later item of a taken name resolves as the first does until it is
	// renamed, so its own declaration proves nothing about the others.
	twin := func(p place) bool {
		return c.d.Code == diag.E0206 && p.off == c.d.At.Start && before[p.path][p.off].Kind == resolve.RefItem
	}
	for k, e := range c.edits {
		p := place{c.pathOf(k), e.Span.Start}
		rb := before[p.path][p.off]
		if _, name := newName(e); !name || rb.Kind == resolve.RefNone || twin(p) {
			continue
		}
		q, ok := moves.follow(p)
		if !ok {
			return false
		}
		ra := after[q.path][q.off]
		if ra.Kind == resolve.RefNone {
			return false
		}
		if old, seen := was[rb]; seen && old != ra {
			return false
		}
		if old, seen := is[ra]; seen && old != rb {
			return false
		}
		was[rb], is[ra] = ra, rb
	}
	for path, names := range before {
		for off, rb := range names {
			p := place{path, off}
			if rb.Kind == resolve.RefNone || twin(p) {
				continue // it had no meaning to keep
			}
			q, ok := moves.follow(p)
			if !ok {
				continue // another fix of the set removed it
			}
			ra := after[q.path][q.off]
			if want, renamed := was[rb]; renamed && ra != want {
				return false
			}
			if want, renamed := is[ra]; renamed && rb != want {
				return false
			}
		}
	}
	return true
}

// newErrorAt reports whether the set left a syntax error at the spelling c
// renames where there was none: a use it did not reach.
func newErrorAt(c *fixCand, moves moveMap, res, nres Result) bool {
	old := textAt(res, c.d.At)
	had := map[string]map[uint32]bool{}
	for _, e := range res.Report.Diags {
		if textAt(res, e.Diag.At) != old {
			continue
		}
		path := res.Sources.File(e.Diag.At.File).Path
		if had[path] == nil {
			had[path] = map[uint32]bool{}
		}
		// The display path stands for the file: the moves are by OS path, and
		// only c's own file has moved for it.
		off := e.Diag.At.Start
		if e.Diag.At.File == c.d.At.File {
			off = moves.at(c.path, off).off
		}
		had[path][off] = true
	}
	for _, e := range nres.Report.Diags {
		if e.Diag.Phase != diag.PhaseParse || textAt(nres, e.Diag.At) != old {
			continue
		}
		path := nres.Sources.File(e.Diag.At.File).Path
		if path == res.Sources.File(c.d.At.File).Path && !had[path][e.Diag.At.Start] {
			return true
		}
	}
	return false
}

// textAt is the source text of a span, "" when it has none.
func textAt(res Result, sp source.Span) string {
	sf := res.Sources.File(sp.File)
	if sf == nil || sp.Start > sp.End || int(sp.End) > len(sf.Text) {
		return ""
	}
	return sf.Text[sp.Start:sp.End]
}

// moveMap is a set's edits by file, in source order.
type moveMap map[string][]diag.Edit

func movesOf(set []fixCand) moveMap {
	m := moveMap{}
	for _, c := range set {
		for i, e := range c.edits {
			m[c.pathOf(i)] = append(m[c.pathOf(i)], e)
		}
	}
	for _, es := range m {
		slices.SortStableFunc(es, func(a, b diag.Edit) int { return int(a.Span.Start) - int(b.Span.Start) })
	}
	return m
}

// at is where offset off of path stands after the edits before it.
func (m moveMap) at(path string, off uint32) place {
	d := 0
	for _, e := range m[path] {
		if e.Span.End <= off && (e.Span.Start < off || e.Span.Start == e.Span.End) {
			d += len(e.Text) - int(e.Span.End-e.Span.Start)
		}
	}
	return place{path, uint32(int(off) + d)}
}

// follow is where the name at p stands after the edits, the renamed name
// when one renames it. ok is false when an edit removes it.
func (m moveMap) follow(p place) (place, bool) {
	q := m.at(p.path, p.off)
	for _, e := range m[p.path] {
		if e.Span.Start <= p.off && p.off < e.Span.End {
			off, _ := newName(e)
			if e.Span.Start != p.off || off == len(e.Text) {
				return q, false
			}
			q.off += uint32(off)
		}
	}
	return q, true
}

// demote turns the proven fix into an alternative: what it would write is
// right only once somebody has looked at it.
func (c *fixCand) demote() {
	why := " (not applied: the check does not come out better with it)"
	if c.isRename() {
		why = " (not applied: not every use would keep its meaning)"
	}
	var keep []diag.Fix
	for _, f := range c.d.Fixes {
		if f.Class == diag.Proven {
			c.d.Alt(f.Why + why)
			continue
		}
		keep = append(keep, f)
	}
	c.d.Fixes = keep
}

// recordRenames adds the names a kept rename changed to renamed, new names by
// old, for the holes that still have the old one.
func (c *fixCand) recordRenames(res Result, renamed map[string][]string) {
	if !c.isRename() {
		return
	}
	for _, e := range c.edits {
		off, ok := newName(e)
		old := textAt(res, e.Span)
		if !ok || !isName(old) || !isName(e.Text[off:]) || slices.Contains(renamed[old], e.Text[off:]) {
			continue
		}
		renamed[old] = append(renamed[old], e.Text[off:])
	}
}

func isName(s string) bool {
	if _, kw := ast.Keyword(s); kw {
		return true
	}
	for i := 0; i < len(s); i++ {
		if c := s[i]; c != '_' && (c < 'a' || c > 'z') && (c < 'A' || c > 'Z') && (i == 0 || c < '0' || c > '9') {
			return false
		}
	}
	return s != ""
}
