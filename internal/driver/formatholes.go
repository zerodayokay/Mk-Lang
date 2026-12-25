// Why: whether a string's holes read names is known only once the call is
// checked, so an import that only such strings name is judged after the
// bodies, and the queries must learn which holes were read.
// What: lateNames, the diagnostics that wait for the module's bodies,
// and Session.holeRefs, the names of committed holes among a file's names.
// How: the units that mention the import are asked, each checked again only
// where such an import exists; a session merges check's refs into resolve's
// once per check.

package driver

import (
	"slices"

	"mk/internal/ast"
	checker "mk/internal/check"
	"mk/internal/diag"
	"mk/internal/resolve"
	"mk/internal/source"
	"mk/internal/types"
)

// lateNames are m's diagnostics on names in strings that wait for its bodies:
// the E0208 of an import that nothing but strings which are text mentions
// (a unit that did not get as far as its call keeps the import), and the
// E0217 of a test dependency's name in a format.
func (b *build) lateNames(m *modNode, cm *checker.Module, units []types.ItemID, early []*checker.Body) []*diag.Diagnostic {
	isTest := m.isTestImport()
	if len(m.info.HeldImports) == 0 && isTest == nil {
		return nil
	}
	b.w.acquire()
	defer b.w.release()
	bodies := map[types.ItemID]*checker.Body{}
	for _, eb := range early {
		bodies[eb.Item] = eb
	}
	bodyOf := func(id types.ItemID) *checker.Body {
		body, ok := bodies[id]
		if !ok && slices.Contains(units, id) {
			it := b.w.items.Get(id)
			// A fault was reported by the unit's own check.
			_ = source.Guard("check "+it.Key.String(), it.Span, func() { body = b.w.sem5.chk.Check(cm, id) })
		}
		bodies[id] = body
		return body
	}
	var out []*diag.Diagnostic
	for _, h := range m.info.HeldImports {
		if !slices.ContainsFunc(h.Holes, func(u resolve.HoleUse) bool {
			body := bodyOf(u.Item)
			return body == nil || !body.PlainHoles(h.Holes)
		}) {
			out = append(out, h.Diag)
		}
	}
	if isTest != nil {
		out = append(out, checker.TestDepHoles(m.info, b.w.items, isTest, bodyOf)...)
	}
	return out
}

// blocks reports whether a body with ds is not lowered. A recheck goes past
// an unused name, as passErrors does for a module's.
func (b *build) blocks(ds []*diag.Diagnostic) bool {
	return slices.ContainsFunc(ds, func(d *diag.Diagnostic) bool { return !b.w.cfg.everyPhase || d.Code != diag.E0208 })
}

// refs are fi's names: resolve's, and those in the holes that check found a
// call reads. Every unit of fi with such a string is checked once.
func (s *Session) refs(fi *resolve.FileInfo) []resolve.Ref {
	mm := s.memo()
	if rs, ok := mm.refs[fi]; ok {
		return rs
	}
	out := fi.Refs
	done := map[types.ItemID]bool{}
	for _, id := range s.holeItems(fi) {
		if done[id] {
			continue
		}
		done[id] = true
		for nid, r := range s.unitHoleRefs(id) {
			if int(nid) < len(fi.Refs) {
				if len(out) > 0 && &out[0] == &fi.Refs[0] {
					out = slices.Clone(fi.Refs)
				}
				out[nid] = r
			}
		}
	}
	if mm.refs == nil {
		mm.refs = map[*resolve.FileInfo][]resolve.Ref{}
	}
	mm.refs[fi] = out
	return out
}

// holeRef is the name at node id of a hole, checking only its own unit.
func (s *Session) holeRef(fi *resolve.FileInfo, id ast.NodeID) resolve.Ref {
	if s.memo() == nil {
		return resolve.Ref{}
	}
	item, ok := s.holeItems(fi)[id]
	if !ok {
		return resolve.Ref{}
	}
	return s.unitHoleRefs(item)[id]
}

// holeItems maps each named node in fi's holes to its unit.
func (s *Session) holeItems(fi *resolve.FileInfo) map[ast.NodeID]types.ItemID {
	mm := s.memo()
	if hs, ok := mm.holeItems[fi]; ok {
		return hs
	}
	hs := map[ast.NodeID]types.ItemID{}
	if fi.File != nil {
		if m, idx := s.moduleOfFile(fi.File.Span().File); m != nil && m.info != nil {
			for _, ii := range m.info.Items {
				if ii.File != idx {
					continue
				}
				for _, h := range ii.Holes {
					for _, r := range h.Refs {
						hs[r.Node] = ii.Item
					}
				}
			}
		}
	}
	if mm.holeItems == nil {
		mm.holeItems = map[*resolve.FileInfo]map[ast.NodeID]types.ItemID{}
	}
	mm.holeItems[fi] = hs
	return hs
}

func (s *Session) unitHoleRefs(id types.ItemID) map[ast.NodeID]resolve.Ref {
	m := s.w.sem5.module(s.w.items.Get(id).Module)
	if m == nil || m.cmod == nil {
		return nil
	}
	if b := s.body(m, id); b != nil {
		return b.HoleRefs
	}
	return nil
}

// walkHoles gives the names of the holes a call reads; the rest is text.
func (w *semTokWalker) walkHoles(lit *ast.BasicLit) {
	if lit == nil {
		return
	}
	for _, x := range lit.Holes {
		if root := resolve.HoleRoot(x); root != nil && w.s.refOf(w.fi, root.ID()).Kind != resolve.RefNone {
			w.walk(x)
		}
	}
}
