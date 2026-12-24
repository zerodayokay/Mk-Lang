// Why: a rename that misses a use, or lets a use fall to another declaration
// of the new name, can leave a program that checks and means something else.
// Fewer diagnostics do not show that the names still mean what they did.
//
// What: namesOf, what every name of the package files resolves to;
// brokenRenames, which asks a renameCheck with its rules sameBinding,
// movedTogether and newErrorAt; moveMap, where a set's edits move a place; and
// recordRenames, the names a chain has changed.
//
// How: the fix loop asks brokenRenames about each set it would keep. Every
// name is followed from its place before the edits to its place after them.
// When the package resolved before the rename, the names that shared a
// declaration with a renamed one must be those that share one with it after.
// A keyword was no name before, so there the renamed names and their
// declarations must be a group of their own. A keyword rename in a package
// that still has syntax errors resolves nothing: then no new one may stand at
// the old spelling. A round may rename thousands of names, so the names are
// followed and grouped by declaration once for the whole set, and a rename
// looks only at the groups of the names it edits.

package driver

import (
	"cmp"
	"slices"
	"sort"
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
	return newRenameCheck(set, before, after, res, nres).broken()
}

// renameCheck judges the renames of one set of fixes. What it needs of the
// whole package it works out once, when a rename first asks for it.
type renameCheck struct {
	set           []fixCand
	before, after refMap
	res, nres     Result
	moves         *moveMap

	// was and is group the names that resolve before the set, by what they
	// resolve to before it and after it (follow).
	was, is map[resolve.Ref][]followed
	// pairs are the answers of paired so far.
	pairs map[[2]resolve.Ref]bool
	// groups are the places of the names after the set, by what they resolve
	// to (group).
	groups map[resolve.Ref][]place
	// fresh are the answers of newErrorAt so far.
	fresh map[spelling]bool
	// steps counts the names, edits and diagnostics looked at.
	steps int
}

// followed is a name that no edit removed: where it stands before the set and
// what it resolves to before and after.
type followed struct {
	at      place
	was, is resolve.Ref
}

// spelling is a text in a file.
type spelling struct {
	text string
	file source.FileID
	path string
}

func newRenameCheck(set []fixCand, before, after refMap, res, nres Result) *renameCheck {
	return &renameCheck{set: set, before: before, after: after, res: res, nres: nres, moves: movesOf(set),
		pairs: map[[2]resolve.Ref]bool{}, fresh: map[spelling]bool{}}
}

func (x *renameCheck) broken() []int {
	var bad []int
	for i := range x.set {
		c := &x.set[i]
		if !c.isRename() {
			continue
		}
		ok := true
		switch {
		case len(x.after[c.path]) == 0:
			ok = c.d.Code != diag.E0102 || !x.newErrorAt(c)
		case len(x.before[c.path]) == 0:
			ok = x.movedTogether(c)
		default:
			ok = x.sameBinding(c)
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

// movedTogether reports whether the names c edits are all the names of the
// declarations they resolve to. One that resolves to nothing is an error of
// its own, reported as such.
func (x *renameCheck) movedTogether(c *fixCand) bool {
	edited := map[place]bool{} // the renamed names, where they stand after
	for k, e := range c.edits {
		if name, ok := newName(e); ok {
			p := x.moves.at(c.pathOf(k), e.Span.Start)
			p.off += uint32(name)
			edited[p] = true
		}
	}
	seen := map[resolve.Ref]bool{}
	for p := range edited {
		r := x.after[p.path][p.off]
		if r.Kind == resolve.RefNone || seen[r] {
			continue
		}
		if r.Kind != resolve.RefLocal && r.Kind != resolve.RefParam {
			return false
		}
		seen[r] = true
		for _, q := range x.group(r) {
			x.steps++
			if !edited[q] {
				return false
			}
		}
	}
	return true
}

// group are the places of the names that resolve to r after the set.
func (x *renameCheck) group(r resolve.Ref) []place {
	if x.groups == nil {
		x.groups = map[resolve.Ref][]place{}
		for path, names := range x.after {
			for off, r := range names {
				x.steps++
				x.groups[r] = append(x.groups[r], place{path, off})
			}
		}
	}
	return x.groups[r]
}

// sameBinding reports whether the names that shared a declaration with one
// that c renames before the set are those that do after it.
func (x *renameCheck) sameBinding(c *fixCand) bool {
	// was and is pair each declaration of a renamed name before the set with
	// the one after it.
	was, is := map[resolve.Ref]resolve.Ref{}, map[resolve.Ref]resolve.Ref{}
	// A later item of a taken name resolves as the first does until it is
	// renamed, so its own declaration proves nothing about the others.
	var twin func(p place) bool
	if c.d.Code == diag.E0206 {
		twin = func(p place) bool {
			return p.off == c.d.At.Start && x.before[p.path][p.off].Kind == resolve.RefItem
		}
	}
	for k, e := range c.edits {
		p := place{c.pathOf(k), e.Span.Start}
		rb := x.before[p.path][p.off]
		if _, name := newName(e); !name || rb.Kind == resolve.RefNone || twin != nil && twin(p) {
			continue
		}
		q, ok := x.moves.follow(p)
		if !ok {
			return false
		}
		ra := x.after[q.path][q.off]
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
	for rb, ra := range was {
		if !x.paired(rb, ra, twin) {
			return false
		}
	}
	return true
}

// paired reports whether the names that resolve to rb before the set are
// those that resolve to ra after it. The places skip holds of are left out.
func (x *renameCheck) paired(rb, ra resolve.Ref, skip func(place) bool) bool {
	key := [2]resolve.Ref{rb, ra}
	if ok, seen := x.pairs[key]; seen && skip == nil {
		return ok // many fixes of one use each may name one declaration
	}
	x.follow()
	same := func(fs []followed) bool {
		for _, f := range fs {
			x.steps++
			if (f.was != rb || f.is != ra) && (skip == nil || !skip(f.at)) {
				return false
			}
		}
		return true
	}
	ok := same(x.was[rb]) && same(x.is[ra])
	if skip == nil {
		x.pairs[key] = ok
	}
	return ok
}

// follow fills was and is. A name that resolves to nothing before the set had
// no meaning to keep, and one that is gone was removed by another fix.
func (x *renameCheck) follow() {
	if x.was != nil {
		return
	}
	x.was, x.is = map[resolve.Ref][]followed{}, map[resolve.Ref][]followed{}
	for path, names := range x.before {
		for off, rb := range names {
			x.steps++
			p := place{path, off}
			if rb.Kind == resolve.RefNone {
				continue
			}
			q, ok := x.moves.follow(p)
			if !ok {
				continue
			}
			f := followed{at: p, was: rb, is: x.after[q.path][q.off]}
			x.was[f.was] = append(x.was[f.was], f)
			if f.is.Kind != resolve.RefNone {
				x.is[f.is] = append(x.is[f.is], f)
			}
		}
	}
}

// newErrorAt reports whether the set left a syntax error at the spelling c
// renames where there was none: a use it did not reach. The answer is the
// same for every rename of that spelling in the file.
func (x *renameCheck) newErrorAt(c *fixCand) bool {
	key := spelling{textAt(x.res, c.d.At), c.d.At.File, c.path}
	found, seen := x.fresh[key]
	if !seen {
		found = x.findNewError(key)
		x.fresh[key] = found
	}
	return found
}

func (x *renameCheck) findNewError(at spelling) bool {
	had := map[string]map[uint32]bool{}
	for _, e := range x.res.Report.Diags {
		x.steps++
		if textAt(x.res, e.Diag.At) != at.text {
			continue
		}
		path := x.res.Sources.File(e.Diag.At.File).Path
		if had[path] == nil {
			had[path] = map[uint32]bool{}
		}
		// The display path stands for the file: the moves are by OS path, and
		// only the renamed name's own file has moved for it.
		off := e.Diag.At.Start
		if e.Diag.At.File == at.file {
			off = x.moves.at(at.path, off).off
		}
		had[path][off] = true
	}
	for _, e := range x.nres.Report.Diags {
		x.steps++
		if e.Diag.Phase != diag.PhaseParse || textAt(x.nres, e.Diag.At) != at.text {
			continue
		}
		path := x.nres.Sources.File(e.Diag.At.File).Path
		if path == x.res.Sources.File(at.file).Path && !had[path][e.Diag.At.Start] {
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

// moveMap tells where the edits of a set move a place.
type moveMap struct {
	files map[string]*fileMoves
	// steps counts the edits looked at.
	steps int
}

// fileMoves are one file's edits, which do not overlap, in source order: an
// insertion stands before the replacement that starts where it does. So their
// ends are in order too, and a place is found by halving.
type fileMoves struct {
	edits []diag.Edit
	// sum[i] is what the first i edits add to the length of the text.
	sum []int
}

func movesOf(set []fixCand) *moveMap {
	m := &moveMap{files: map[string]*fileMoves{}}
	for _, c := range set {
		for i, e := range c.edits {
			p := c.pathOf(i)
			if m.files[p] == nil {
				m.files[p] = &fileMoves{}
			}
			m.files[p].edits = append(m.files[p].edits, e)
		}
	}
	for _, f := range m.files {
		slices.SortStableFunc(f.edits, func(a, b diag.Edit) int {
			return cmp.Or(cmp.Compare(a.Span.Start, b.Span.Start), cmp.Compare(a.Span.End, b.Span.End))
		})
		f.sum = make([]int, len(f.edits)+1)
		for i, e := range f.edits {
			f.sum[i+1] = f.sum[i] + len(e.Text) - int(e.Span.End-e.Span.Start)
		}
	}
	return m
}

// past is how many edits of f end at off or before it.
func (m *moveMap) past(f *fileMoves, off uint32) int {
	return sort.Search(len(f.edits), func(i int) bool {
		m.steps++
		return f.edits[i].Span.End > off
	})
}

// at is where offset off of path stands after the edits before it.
func (m *moveMap) at(path string, off uint32) place {
	if f := m.files[path]; f != nil {
		off = uint32(int(off) + f.sum[m.past(f, off)])
	}
	return place{path, off}
}

// follow is where the name at p stands after the edits, the renamed name
// when one renames it. ok is false when an edit removes it.
func (m *moveMap) follow(p place) (place, bool) {
	f := m.files[p.path]
	if f == nil {
		return p, true
	}
	i := m.past(f, p.off)
	q := place{p.path, uint32(int(p.off) + f.sum[i])}
	if i < len(f.edits) && f.edits[i].Span.Start <= p.off {
		e := f.edits[i]
		off, _ := newName(e)
		if e.Span.Start != p.off || off == len(e.Text) {
			return q, false
		}
		q.off += uint32(off)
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
