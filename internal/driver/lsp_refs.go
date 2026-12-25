// Why: mk lsp needs compiler-exact Find References, Document Highlights
// (Read vs Write), and safe semantic Rename across locals/captures, struct/
// enum/error fields (including shorthand Point(x) and destructuring), enum
// variants, interface/impl method families, and top-level items.
//
// What: RefAccess, RefHit, and Session.ReferencesAt.
//
// How: Resolves the target via SymbolAt, then scans the relevant checked
// modules' resolve.Refs, check.Body.Uses, patterns, and signature flow clauses,
// classifying each site as Read or Write and flagging field shorthand sites so
// Rename can expand `Point(x)` cleanly to `Point(new_name: x)` or `Point(x: new_name)`.

package driver

import (
	"cmp"
	"slices"

	"mk/internal/ast"
	checker "mk/internal/check"
	"mk/internal/resolve"
	"mk/internal/source"
	"mk/internal/types"
)

// RefAccess matches LSP DocumentHighlightKind (Text=1, Read=2, Write=3).
type RefAccess uint8

const (
	RefText  RefAccess = 1
	RefRead  RefAccess = 2
	RefWrite RefAccess = 3
)

// RefHit is one compiler-exact occurrence of a symbol.
type RefHit struct {
	Pos              source.Position
	End              source.Position
	IsDecl           bool
	Access           RefAccess
	IsFieldShorthand bool   // true at Point(x) or Point(x) := p where one ident names both field and local
	FieldName        string // field spelling for shorthand expansion
	LocalName        string // local spelling for shorthand expansion
	IsStd            bool
}

// ReferencesAt returns all compiler-exact occurrences of the symbol at
// (path, off). When includeDecl is true, declarations (including both the
// interface method and all impl methods for interface method families) are
// included. Results are deduplicated by span and sorted by file and offset.
func (s *Session) ReferencesAt(path string, off uint32, includeDecl bool) ([]RefHit, bool) {
	hit, ok := s.SymbolAt(path, off)
	if !ok {
		return nil, false
	}
	mm := s.memo()
	if mm == nil || s.w.sem5 == nil {
		return nil, false
	}
	col := &refCollector{s: s, seen: map[source.Span]int{}}
	switch hit.Kind {
	case SymLocal, SymParam:
		s.collectLocalRefs(mm, col, hit, includeDecl)
	case SymLabel:
		s.collectLabelRefs(mm, col, hit, includeDecl)
	case SymField:
		s.collectFieldRefs(mm, col, hit, includeDecl)
	case SymVariant:
		s.collectVariantRefs(mm, col, hit, includeDecl)
	case SymMethod, SymImplMethod:
		s.collectMethodRefs(mm, col, hit, includeDecl)
	case SymItem, SymError:
		s.collectItemRefs(mm, col, hit, includeDecl)
	case SymTypeParam:
		s.collectTypeParamRefs(mm, col, hit, includeDecl)
	case SymModule:
		s.collectModuleRefs(mm, col, path, hit, includeDecl)
	default:
		return nil, false
	}
	return col.finish(), true
}

type refCollector struct {
	s    *Session
	hits []RefHit
	seen map[source.Span]int
}

func (c *refCollector) add(sp source.Span, isDecl bool, access RefAccess, shorthand bool, fieldName, localName string) {
	if sp.File == source.NoFile || sp.End <= sp.Start {
		return
	}
	if idx, ok := c.seen[sp]; ok {
		h := &c.hits[idx]
		if isDecl {
			h.IsDecl = true
		}
		if access == RefWrite {
			h.Access = RefWrite
		}
		if shorthand {
			h.IsFieldShorthand = true
			if fieldName != "" {
				h.FieldName = fieldName
			}
			if localName != "" {
				h.LocalName = localName
			}
		}
		return
	}
	pos, end := c.s.spanPos(sp)
	if pos.Path == "" {
		return
	}
	isStd := false
	if m, _ := c.s.moduleOfFile(sp.File); m != nil && m.std {
		isStd = true
	}
	c.seen[sp] = len(c.hits)
	c.hits = append(c.hits, RefHit{
		Pos:              pos,
		End:              end,
		IsDecl:           isDecl,
		Access:           access,
		IsFieldShorthand: shorthand,
		FieldName:        fieldName,
		LocalName:        localName,
		IsStd:            isStd,
	})
}

func (c *refCollector) finish() []RefHit {
	slices.SortFunc(c.hits, func(a, b RefHit) int {
		if d := cmp.Compare(a.Pos.Path, b.Pos.Path); d != 0 {
			return d
		}
		if d := cmp.Compare(a.Pos.Line, b.Pos.Line); d != 0 {
			return d
		}
		if d := cmp.Compare(a.Pos.Col, b.Pos.Col); d != 0 {
			return d
		}
		if d := cmp.Compare(a.End.Line, b.End.Line); d != 0 {
			return d
		}
		return cmp.Compare(a.End.Col, b.End.Col)
	})
	return c.hits
}

func (s *Session) refSearchMods(includeStd bool) []*modNode {
	mods := s.nonStdMods()
	if (includeStd || s.cfg.BrowseStd) && s.stdB != nil {
		mods = append(slices.Clone(mods), s.stdB.mods...)
	}
	return mods
}

// collectLocalRefs collects declaration and all reads/writes/captures of a local
// or parameter across its declaring unit and any nested fn literals.
func (s *Session) collectLocalRefs(mm *lspMemo, col *refCollector, hit SymbolHit, includeDecl bool) {
	if hit.unitItem == types.NoItem || hit.localID == 0 {
		return
	}
	it := s.w.items.Get(hit.unitItem)
	m := s.w.sem5.mods[it.Module]
	if m == nil || m.info == nil {
		return
	}
	var fi *resolve.FileInfo
	for _, f := range m.info.Files {
		if f.File != nil && f.File.Span().File == it.Span.File {
			fi = f
			break
		}
	}
	if fi == nil || fi.File == nil {
		return
	}
	nodes := mm.nodesOf(fi.File)
	parents := parentMapOf(fi.File)
	declBody := s.body(m, hit.unitItem)

	// Declaration site.
	if includeDecl {
		if dsp, ok := s.localDeclSpan(mm, m, fi, hit.unitItem, hit.localID); ok {
			shorthand := false
			if idNode := nodeAtSpan(fi.File, dsp); idNode != nil {
				if pf, ok := parents[idNode.ID()].(*ast.PatField); ok && pf.Name == idNode && pf.Pat == nil {
					if rp, isRec := parents[pf.ID()].(*ast.RecordPat); !isRec || !rp.Elems {
						shorthand = true
					}
				}
			}
			col.add(dsp, true, RefWrite, shorthand, hit.Name, hit.Name)
		}
	}

	// Collect bodies of unit and nested closures for write/shorthand inspection.
	bodies := map[types.ItemID]*checker.Body{}
	if declBody != nil {
		bodies[hit.unitItem] = declBody
	}
	for _, uid := range s.unitsOf(m) {
		if s.isDescendantUnit(uid, hit.unitItem) {
			if cb := s.body(m, uid); cb != nil {
				bodies[uid] = cb
			}
		}
	}

	// Walk resolve.Refs in the file for RefLocal, RefParam, and RefCapture.
	for nid, r := range s.refs(fi) {
		if nid >= len(nodes) || nodes[nid] == nil {
			continue
		}
		var matchedUnit types.ItemID
		switch r.Kind {
		case resolve.RefLocal, resolve.RefParam:
			if types.ItemID(r.B) == hit.unitItem && resolve.LocalID(r.A) == hit.localID {
				matchedUnit = hit.unitItem
			}
		case resolve.RefCapture:
			origUnit, origLoc, ok := s.chaseCapture(m, types.ItemID(r.B), r.A)
			if ok && origUnit == hit.unitItem && origLoc == hit.localID {
				matchedUnit = types.ItemID(r.B)
			}
		default:
			continue
		}
		if matchedUnit == types.NoItem {
			continue
		}
		n := nodes[nid]
		sp := n.Span()
		if id, ok := n.(*ast.Ident); ok {
			sp = id.Span()
		}
		b := bodies[matchedUnit]
		access := s.classifyExprAccess(b, parents, n)
		shorthand := false
		switch pn := parents[n.ID()].(type) {
		case *ast.Arg:
			if pn.Name == nil && pn.Value == n && b != nil {
				_, au, _ := s.bodyLookup(b, pn.ID())
				if au.Kind == checker.UseField {
					shorthand = true
				}
			}
		case *ast.RecField:
			if pn.Value == nil && pn.Name == n {
				if rl, ok := parents[pn.ID()].(*ast.RecordLit); !ok || b == nil {
					shorthand = true
				} else if rt, _, _ := s.bodyLookup(b, rl.ID()); rt != types.NoType && s.w.tab.Kind(rt) == types.KRecord {
					shorthand = true
				}
			}
		}
		col.add(sp, false, access, shorthand, hit.Name, hit.Name)
	}

	// For parameters, also scan signature flow clauses (from/into/ends/store).
	if hit.Kind == SymParam {
		s.collectParamFlowRefs(fi.File, hit, col)
	}
}

func (s *Session) localDeclSpan(mm *lspMemo, m *modNode, fi *resolve.FileInfo, unitItem types.ItemID, lid resolve.LocalID) (source.Span, bool) {
	if ri := s.resolveItemInfo(m, unitItem); ri != nil && ri.Body != nil {
		if int(lid) > 0 && int(lid) < len(ri.Body.Locals) {
			loc := ri.Body.Locals[lid]
			if loc.Decl != ast.NoNode && fi != nil && fi.File != nil {
				nodes := mm.nodesOf(fi.File)
				if int(loc.Decl) < len(nodes) && nodes[loc.Decl] != nil {
					return nodes[loc.Decl].Span(), true
				}
			}
		}
	}
	it := s.w.items.Get(unitItem)
	if fd, ok := it.Decl.(*types.FuncDecl); ok {
		pidx := types.ParamIndex(lid)
		if int(pidx) >= 1 && int(pidx) <= len(fd.Sig.Params) {
			p := fd.Sig.Param(pidx)
			if p.Span.File != source.NoFile {
				return p.Span, true
			}
		}
	}
	return source.Span{}, false
}

func (s *Session) isDescendantUnit(uid, ancestor types.ItemID) bool {
	cur := uid
	for depth := 0; depth < 16 && cur != types.NoItem; depth++ {
		if cur == ancestor {
			return true
		}
		it := s.w.items.Get(cur)
		if it.Kind != types.KindLiteral {
			return false
		}
		cur = it.Owner
	}
	return false
}

func (s *Session) collectParamFlowRefs(f *ast.File, hit SymbolHit, col *refCollector) {
	it := s.w.items.Get(hit.unitItem)
	paramSym := s.w.in.Intern(hit.Name)
	ast.Inspect(f, func(n ast.Node) bool {
		sn, ok := n.(*ast.Signature)
		if !ok || sn.Name == nil || sn.Name.Name == nil || sn.Name.Name.Span() != it.Span {
			return true
		}
		ast.Inspect(sn, func(fn ast.Node) bool {
			switch fl := fn.(type) {
			case *ast.Source:
				if len(fl.Names) > 0 && fl.Names[0].Name == paramSym {
					col.add(fl.Names[0].Span(), false, RefRead, false, "", "")
				}
			case *ast.EndsFlow:
				if fl.Name != nil && fl.Name.Name == paramSym {
					col.add(fl.Name.Span(), false, RefRead, false, "", "")
				}
			case *ast.IntoTarget:
				if fl.Target != nil && fl.Target.Name == paramSym {
					col.add(fl.Target.Span(), false, RefRead, false, "", "")
				}
			case *ast.StoreFlow:
				if fl.From != nil && fl.From.Name == paramSym {
					col.add(fl.From.Span(), false, RefRead, false, "", "")
				}
				if fl.Into != nil && fl.Into.Name == paramSym {
					col.add(fl.Into.Span(), false, RefWrite, false, "", "")
				}
			}
			return true
		})
		return false
	})
}

func (s *Session) collectLabelRefs(mm *lspMemo, col *refCollector, hit SymbolHit, includeDecl bool) {
	if hit.labelNode == 0 || hit.DeclPos.Path == "" {
		return
	}
	f, ok := s.fileAt(hit.DeclPos.Path)
	if !ok {
		return
	}
	m, fiIdx := s.moduleOfFile(f.ID)
	if m == nil || m.info == nil || fiIdx < 0 || fiIdx >= len(m.info.Files) {
		return
	}
	fi := m.info.Files[fiIdx]
	if fi == nil || fi.File == nil {
		return
	}
	nodes := mm.nodesOf(fi.File)
	if includeDecl && int(hit.labelNode) < len(nodes) {
		if fs, ok := nodes[hit.labelNode].(*ast.ForStmt); ok && fs.Label != nil {
			col.add(fs.Label.Span(), true, RefWrite, false, "", "")
		}
	}
	for nid, r := range s.refs(fi) {
		if r.Kind != resolve.RefLabel || ast.NodeID(r.A) != hit.labelNode || nid >= len(nodes) {
			continue
		}
		switch st := nodes[nid].(type) {
		case *ast.BreakStmt:
			if st.Label != nil {
				col.add(st.Label.Span(), false, RefRead, false, "", "")
			}
		case *ast.ContinueStmt:
			if st.Label != nil {
				col.add(st.Label.Span(), false, RefRead, false, "", "")
			}
		}
	}
}

// collectFieldRefs finds the field declaration plus all reads, writes,
// constructors (named & shorthand), destructuring patterns, match PatFields,
// invariants, and signature flow path steps referencing the field.
func (s *Session) collectFieldRefs(mm *lspMemo, col *refCollector, hit SymbolHit, includeDecl bool) {
	if hit.itemID == types.NoItem {
		return
	}
	it := s.w.items.Get(hit.itemID)
	varIdx := int(hit.variantIdxPlus1) - 1
	fieldSym := s.w.in.Intern(hit.Name)
	qx := s.index()

	if includeDecl {
		if fd, ok := fieldDeclOf(it, varIdx, int(hit.memberIdx)); ok && fd.Span.File != source.NoFile {
			col.add(fd.Span, true, RefWrite, false, "", "")
		}
	}

	for _, m := range s.refSearchMods(s.isStdItem(it)) {
		if m.info == nil {
			continue
		}
		for _, fi := range m.info.Files {
			if fi.File == nil {
				continue
			}
			nodes := mm.nodesOf(fi.File)
			// Invariant bare field refs (resolve.RefField).
			for nid, r := range s.refs(fi) {
				if r.Kind == resolve.RefField && types.ItemID(r.B) == hit.itemID && r.A == hit.memberIdx && varIdx < 0 && nid < len(nodes) && nodes[nid] != nil {
					col.add(nodes[nid].Span(), false, RefRead, false, "", "")
				}
			}
			// Flow clause field paths (from p.x, from (x: a), into p.x).
			if qx != nil && varIdx < 0 {
				s.collectFlowFieldRefs(qx, m, fi.File, hit.itemID, hit.memberIdx, col)
			}
		}
		if m.cmod == nil {
			continue
		}
		parentCache := map[*ast.File]map[ast.NodeID]ast.Node{}
		parentsFor := func(f *ast.File) map[ast.NodeID]ast.Node {
			if pm, ok := parentCache[f]; ok {
				return pm
			}
			pm := parentMapOf(f)
			parentCache[f] = pm
			return pm
		}
		for _, uid := range s.unitsOf(m) {
			b := s.body(m, uid)
			if b == nil || b.File == nil || b.Node == nil {
				continue
			}
			nodes := mm.nodesOf(b.File)
			parents := parentsFor(b.File)
			// Uses table: FieldExpr and constructor Args (including shorthand Point(x)!).
			for i, u := range b.Uses {
				if u.Kind != checker.UseField || u.Item != hit.itemID || u.Index != hit.memberIdx {
					continue
				}
				nid := int(b.Base) + i
				if nid >= len(nodes) || nodes[nid] == nil {
					continue
				}
				switch n := nodes[nid].(type) {
				case *ast.FieldExpr:
					if varIdx >= 0 || n.Name == nil {
						continue
					}
					access := s.classifyExprAccess(b, parents, n)
					col.add(n.Name.Span(), false, access, false, "", "")
				case *ast.Arg:
					if varIdx >= 0 {
						ce, ok := parents[n.ID()].(*ast.CallExpr)
						if !ok {
							continue
						}
						_, cu, _ := s.bodyLookup(b, ce.ID())
						if cu.Kind != checker.UseConstruct || int(cu.Index) != varIdx {
							continue
						}
					}
					if n.Name != nil {
						col.add(n.Name.Span(), false, RefWrite, false, "", "")
					} else if n.Value != nil {
						col.add(n.Value.Span(), false, RefWrite, true, hit.Name, hit.Name)
					}
				}
			}
			// Also check unrolled copies of fields(...) loops.
			for k := range b.Unrolled {
				cp := &b.Unrolled[k]
				for i, u := range cp.Uses {
					if u.Kind != checker.UseField || u.Item != hit.itemID || u.Index != hit.memberIdx {
						continue
					}
					nid := int(cp.Base) + i
					if nid < 0 || nid >= len(nodes) || nodes[nid] == nil {
						continue
					}
					switch n := nodes[nid].(type) {
					case *ast.FieldExpr:
						if varIdx >= 0 || n.Name == nil {
							continue
						}
						col.add(n.Name.Span(), false, s.classifyExprAccess(b, parents, n), false, "", "")
					case *ast.Arg:
						if varIdx >= 0 {
							ce, ok := parents[n.ID()].(*ast.CallExpr)
							if !ok {
								continue
							}
							var cu checker.Use
							if ci := int(ce.ID()) - int(cp.Base); ci >= 0 && ci < len(cp.Uses) {
								cu = cp.Uses[ci]
							}
							if cu.Kind != checker.UseConstruct || int(cu.Index) != varIdx {
								continue
							}
						}
						if n.Name != nil {
							col.add(n.Name.Span(), false, RefWrite, false, "", "")
						} else if n.Value != nil {
							col.add(n.Value.Span(), false, RefWrite, true, hit.Name, hit.Name)
						}
					}
				}
			}
			// Destructuring and match PatField nodes.
			if qx != nil {
				ast.Inspect(b.Node, func(n ast.Node) bool {
					pf, ok := n.(*ast.PatField)
					if !ok || pf.Name == nil || pf.Name.Name != fieldSym {
						return true
					}
					parent := parents[pf.ID()]
					fh, ok := s.patFieldDecl(qx, b, parent, pf.Name)
					if !ok || fh.itemID != hit.itemID || fh.memberIdx != hit.memberIdx || fh.variantIdxPlus1 != hit.variantIdxPlus1 {
						return true
					}
					col.add(pf.Name.Span(), false, RefRead, pf.Pat == nil, hit.Name, hit.Name)
					return true
				})
			}
		}
	}
}

func (s *Session) collectFlowFieldRefs(qx *queryIndex, m *modNode, f *ast.File, itemID types.ItemID, fieldIdx uint32, col *refCollector) {
	ast.Inspect(f, func(n ast.Node) bool {
		sn, ok := n.(*ast.Signature)
		if !ok || sn.Name == nil || sn.Name.Name == nil {
			return true
		}
		fnIt, ok := s.itemAtSpan(m, sn.Name.Name.Span())
		if !ok {
			return false
		}
		fd, ok := fnIt.Decl.(*types.FuncDecl)
		if !ok {
			return false
		}
		sig := &fd.Sig
		checkSteps := func(startType types.TypeID, steps []*ast.Ident) {
			for k, step := range steps {
				if h, ok := s.walkFieldPathHit(qx, startType, steps[:k+1], step.Span(), sig.Generics); ok {
					if h.itemID == itemID && h.memberIdx == fieldIdx && h.variantIdxPlus1 == 0 {
						col.add(step.Span(), false, RefRead, false, "", "")
					}
				}
			}
		}
		ast.Inspect(sn, func(fn ast.Node) bool {
			switch fl := fn.(type) {
			case *ast.Source:
				if len(fl.Names) > 1 {
					if pidx := sig.ParamByName(fl.Names[0].Name); pidx != types.NoParam {
						checkSteps(sig.Param(pidx).Type, fl.Names[1:])
					}
				}
			case *ast.IntoTarget:
				if fl.Target != nil && len(fl.Path) > 0 {
					if pidx := sig.ParamByName(fl.Target.Name); pidx != types.NoParam {
						checkSteps(sig.Param(pidx).Type, fl.Path)
					}
				}
			case *ast.StoreFlow:
				if fl.Into != nil && len(fl.IntoPath) > 0 {
					if pidx := sig.ParamByName(fl.Into.Name); pidx != types.NoParam {
						checkSteps(sig.Param(pidx).Type, fl.IntoPath)
					}
				}
			case *ast.FieldSrc:
				if fl.Name != nil {
					rt := sig.Result
					for s.w.tab.Kind(rt) == types.KOptional || s.w.tab.Kind(rt) == types.KErrorUnion {
						rt = s.w.tab.Get(rt).Elem
					}
					rt = s.derefType(rt)
					if s.w.tab.Kind(rt) == types.KNamed && s.w.tab.Get(rt).Item == itemID {
						if h, ok := s.hitFieldOfItem(qx, itemID, -1, fl.Name.Name, fl.Name.Span(), nil, sig.Generics); ok && h.memberIdx == fieldIdx {
							col.add(fl.Name.Span(), false, RefRead, false, "", "")
						}
					}
				}
			}
			return true
		})
		return false
	})
}

func (s *Session) collectVariantRefs(mm *lspMemo, col *refCollector, hit SymbolHit, includeDecl bool) {
	if hit.itemID == types.NoItem {
		return
	}
	it := s.w.items.Get(hit.itemID)
	ed, ok := it.Decl.(*types.EnumDecl)
	if !ok || int(hit.memberIdx) >= len(ed.Variants) {
		return
	}
	v := ed.Variants[hit.memberIdx]
	if includeDecl && v.Span.File != source.NoFile {
		col.add(v.Span, true, RefWrite, false, "", "")
	}
	for _, m := range s.refSearchMods(s.isStdItem(it)) {
		if m.cmod == nil {
			continue
		}
		for _, uid := range s.unitsOf(m) {
			b := s.body(m, uid)
			if b == nil || b.File == nil {
				continue
			}
			nodes := mm.nodesOf(b.File)
			eachBodyUse(b, func(nid int, u checker.Use) {
				if (u.Kind != checker.UseVariant && u.Kind != checker.UseConstruct) || u.Item != hit.itemID || u.Index != hit.memberIdx {
					return
				}
				if nid < 0 || nid >= len(nodes) || nodes[nid] == nil {
					return
				}
				if sp, ok := variantUseSpan(nodes[nid], v.Name); ok {
					col.add(sp, false, RefRead, false, "", "")
				}
			})
		}
	}
}

func variantUseSpan(n ast.Node, sym source.Symbol) (source.Span, bool) {
	switch n := n.(type) {
	case *ast.VariantPattern:
		if n.Name != nil {
			return n.Name.Span(), true
		}
	case *ast.PathPattern:
		if n.Path != nil && len(n.Path.Names) > 0 {
			return n.Path.Names[len(n.Path.Names)-1].Span(), true
		}
	case *ast.FieldExpr:
		if n.Name != nil {
			return n.Name.Span(), true
		}
	case *ast.VariantExpr:
		if n.Name != nil {
			return n.Name.Span(), true
		}
	case *ast.CallExpr:
		return variantUseSpan(n.Fun, sym)
	case *ast.IndexExpr:
		return variantUseSpan(n.X, sym)
	case *ast.Ident:
		return n.Span(), true
	}
	sp := lastIdent(n, sym, nil)
	return sp, sp.File != source.NoFile
}

// collectMethodRefs handles both inherent methods and interface+impl method
// families, linking interface method declaration, every impl method declaration,
// and all UseMethod / UseIfaceMethod call sites.
func (s *Session) collectMethodRefs(mm *lspMemo, col *refCollector, hit SymbolHit, includeDecl bool) {
	if hit.itemID == types.NoItem {
		return
	}
	it := s.w.items.Get(hit.itemID)
	ifaceID, ifaceMIdx, methodSym := s.resolveIfaceFamily(it, hit)
	if ifaceID != types.NoItem {
		ifaceIt := s.w.items.Get(ifaceID)
		id, ok := ifaceIt.Decl.(*types.InterfaceDecl)
		if !ok || int(ifaceMIdx) >= len(id.Methods) {
			return
		}
		if includeDecl && id.Methods[ifaceMIdx].Span.File != source.NoFile {
			col.add(id.Methods[ifaceMIdx].Span, true, RefWrite, false, "", "")
		}
		implSet := map[types.ItemID]bool{}
		for _, m := range s.allMods() {
			if m.mod == nil {
				continue
			}
			for _, id2 := range m.mod.Items {
				it2 := s.w.items.Get(id2)
				if it2.Kind != types.KindFunc || it2.Name != methodSym || it2.Owner == types.NoItem {
					continue
				}
				own := s.w.items.Get(it2.Owner)
				if own.Kind != types.KindImpl {
					continue
				}
				if imd, ok := own.Decl.(*types.ImplDecl); ok && imd.Bound.Kind == types.BoundInterface && imd.Bound.Item == ifaceID {
					implSet[id2] = true
					if includeDecl && it2.Span.File != source.NoFile {
						col.add(it2.Span, true, RefWrite, false, "", "")
					}
				}
			}
		}
		for _, m := range s.refSearchMods(s.isStdItem(ifaceIt)) {
			if m.info != nil {
				for _, fi := range m.info.Files {
					nodes := mm.nodesOf(fi.File)
					for nid, r := range s.refs(fi) {
						if r.Kind == resolve.RefItem && implSet[types.ItemID(r.A)] && nid < len(nodes) && nodes[nid] != nil {
							if sp, ok := useSpan(nodes[nid], methodSym, int(r.Segs)); ok {
								col.add(sp, false, RefRead, false, "", "")
							}
						}
					}
				}
			}
			if m.cmod == nil {
				continue
			}
			for _, uid := range s.unitsOf(m) {
				b := s.body(m, uid)
				if b == nil || b.File == nil {
					continue
				}
				nodes := mm.nodesOf(b.File)
				eachBodyUse(b, func(nid int, u checker.Use) {
					matched := (u.Kind == checker.UseIfaceMethod && u.Item == ifaceID && u.Index == ifaceMIdx) ||
						((u.Kind == checker.UseMethod || u.Kind == checker.UseItem) && implSet[u.Item])
					if !matched || nid < 0 || nid >= len(nodes) || nodes[nid] == nil {
						return
					}
					if sp, ok := useSpan(nodes[nid], methodSym, 0); ok {
						col.add(sp, false, RefRead, false, "", "")
					}
				})
			}
		}
		return
	}

	// Regular inherent method.
	s.collectItemRefs(mm, col, hit, includeDecl)
}

func (s *Session) resolveIfaceFamily(it *types.Item, hit SymbolHit) (types.ItemID, uint32, source.Symbol) {
	if it.Kind == types.KindInterface {
		id, ok := it.Decl.(*types.InterfaceDecl)
		if ok && int(hit.memberIdx) < len(id.Methods) {
			return it.ID, hit.memberIdx, id.Methods[hit.memberIdx].Name
		}
		return types.NoItem, 0, 0
	}
	if it.Kind == types.KindFunc && it.Owner != types.NoItem {
		own := s.w.items.Get(it.Owner)
		if own.Kind == types.KindImpl {
			if imd, ok := own.Decl.(*types.ImplDecl); ok && imd.Bound.Kind == types.BoundInterface && imd.Bound.Item != types.NoItem {
				ifaceIt := s.w.items.Get(imd.Bound.Item)
				if id, ok := ifaceIt.Decl.(*types.InterfaceDecl); ok {
					for i, md := range id.Methods {
						if md.Name == it.Name {
							return ifaceIt.ID, uint32(i), it.Name
						}
					}
				}
			}
		}
	}
	return types.NoItem, 0, 0
}

func (s *Session) collectItemRefs(mm *lspMemo, col *refCollector, hit SymbolHit, includeDecl bool) {
	if hit.itemID == types.NoItem {
		return
	}
	it := s.w.items.Get(hit.itemID)
	if includeDecl && it.Span.File != source.NoFile {
		col.add(it.Span, true, RefWrite, false, "", "")
	}
	for _, m := range s.refSearchMods(s.isStdItem(it)) {
		if m.info != nil {
			for _, fi := range m.info.Files {
				if fi.File == nil {
					continue
				}
				nodes := mm.nodesOf(fi.File)
				var parents map[ast.NodeID]ast.Node
				for nid, r := range s.refs(fi) {
					if r.Kind != resolve.RefItem || types.ItemID(r.A) != hit.itemID || nid >= len(nodes) || nodes[nid] == nil {
						continue
					}
					n := nodes[nid]
					sp, ok := useSpan(n, it.Name, int(r.Segs))
					if !ok || sp == it.Span {
						continue
					}
					access := RefRead
					if it.Kind == types.KindGlobal {
						if parents == nil {
							parents = parentMapOf(fi.File)
						}
						access = s.classifyExprAccess(nil, parents, n)
					}
					col.add(sp, false, access, false, "", "")
				}
			}
		}
		if m.cmod == nil {
			continue
		}
		for _, uid := range s.unitsOf(m) {
			b := s.body(m, uid)
			if b == nil || b.File == nil {
				continue
			}
			nodes := mm.nodesOf(b.File)
			var parents map[ast.NodeID]ast.Node
			eachBodyUse(b, func(nid int, u checker.Use) {
				if u.Item != hit.itemID {
					return
				}
				switch u.Kind {
				case checker.UseMethod, checker.UseItem, checker.UseError, checker.UseConst, checker.UseGlobal:
				case checker.UseConstruct:
					if it.Kind == types.KindEnum {
						return
					}
				default:
					return
				}
				if nid < 0 || nid >= len(nodes) || nodes[nid] == nil {
					return
				}
				n := nodes[nid]
				sp, ok := useSpan(n, it.Name, 0)
				if !ok || sp == it.Span {
					return
				}
				access := RefRead
				if it.Kind == types.KindGlobal {
					if parents == nil {
						parents = parentMapOf(b.File)
					}
					access = s.classifyExprAccess(b, parents, n)
				}
				col.add(sp, false, access, false, "", "")
			})
		}
	}
}

// eachBodyUse visits every Use entry of b and its concretely unrolled
// fields(...) loop copies with each entry's resolved NodeID index.
func eachBodyUse(b *checker.Body, fn func(nid int, u checker.Use)) {
	for i, u := range b.Uses {
		fn(int(b.Base)+i, u)
	}
	for k := range b.Unrolled {
		cp := &b.Unrolled[k]
		for i, u := range cp.Uses {
			fn(int(cp.Base)+i, u)
		}
	}
}

func (s *Session) collectTypeParamRefs(mm *lspMemo, col *refCollector, hit SymbolHit, includeDecl bool) {
	if hit.typeParamO == types.NoItem {
		return
	}
	ownerIt := s.w.items.Get(hit.typeParamO)
	m := s.w.sem5.mods[ownerIt.Module]
	if m == nil || m.info == nil {
		return
	}
	if includeDecl {
		gens := itemGenerics(ownerIt)
		if int(hit.typeParamI) < len(gens) && gens[hit.typeParamI].Span.File != source.NoFile {
			col.add(gens[hit.typeParamI].Span, true, RefWrite, false, "", "")
		}
	}
	for _, fi := range m.info.Files {
		if fi.File == nil {
			continue
		}
		nodes := mm.nodesOf(fi.File)
		for nid, r := range s.refs(fi) {
			if r.Kind != resolve.RefTypeParam || r.A != hit.typeParamI || nid >= len(nodes) || nodes[nid] == nil {
				continue
			}
			bi := types.ItemID(r.B)
			if bi != hit.typeParamO && (bi == types.NoItem || s.w.items.Get(bi).Owner != hit.typeParamO) {
				continue
			}
			col.add(nodes[nid].Span(), false, RefRead, false, "", "")
		}
	}
}

func (s *Session) collectModuleRefs(mm *lspMemo, col *refCollector, path string, hit SymbolHit, includeDecl bool) {
	f, ok := s.fileAt(path)
	if !ok {
		return
	}
	m, fiIdx := s.moduleOfFile(f.ID)
	if m == nil || m.info == nil || fiIdx < 0 || fiIdx >= len(m.info.Files) {
		return
	}
	fi := m.info.Files[fiIdx]
	if fi == nil || fi.File == nil {
		return
	}
	if includeDecl {
		for _, item := range fi.File.Items {
			imp, ok := item.(*ast.Import)
			if !ok {
				continue
			}
			if imp.Alias != nil {
				if pos, _ := s.spanPos(imp.Alias.Span()); pos == hit.DeclPos {
					col.add(imp.Alias.Span(), true, RefWrite, false, "", "")
					continue
				}
			}
			if imp.Path != nil && len(imp.Path.Names) > 0 {
				last := imp.Path.Names[len(imp.Path.Names)-1]
				if r := s.refOf(fi, imp.ID()); r.Kind == resolve.RefModule && types.ModuleID(r.A) == hit.modID {
					if imp.Alias != nil {
						col.add(imp.Alias.Span(), true, RefWrite, false, "", "")
					} else {
						col.add(last.Span(), true, RefWrite, false, "", "")
					}
				}
			}
		}
	}
	nodes := mm.nodesOf(fi.File)
	for nid, r := range s.refs(fi) {
		if r.Kind != resolve.RefModule || types.ModuleID(r.A) != hit.modID || nid >= len(nodes) || nodes[nid] == nil {
			continue
		}
		if _, isImp := nodes[nid].(*ast.Import); isImp {
			continue
		}
		if sp, ok := useSpan(nodes[nid], s.w.in.Intern(hit.Name), int(r.Segs)); ok {
			col.add(sp, false, RefRead, false, "", "")
		}
	}
}

// classifyExprAccess returns RefWrite if n is mutated (assignment target,
// `mut n`, or implicit mutable borrow via AdjRefMut), else RefRead.
func (s *Session) classifyExprAccess(b *checker.Body, parents map[ast.NodeID]ast.Node, n ast.Node) RefAccess {
	if b != nil && b.Adjust != nil {
		i := int(n.ID()) - int(b.Base)
		if i >= 0 && i < len(b.Adjust) && b.Adjust[i].Kind == checker.AdjRefMut {
			return RefWrite
		}
	}
	cur := n
	for depth := 0; depth < 8 && cur != nil; depth++ {
		p := parents[cur.ID()]
		switch pn := p.(type) {
		case *ast.AssignStmt:
			if pn.Target == cur {
				return RefWrite
			}
			return RefRead
		case *ast.UnaryExpr:
			if pn.Op == ast.TokMut && pn.X == cur {
				return RefWrite
			}
			return RefRead
		case *ast.FieldExpr:
			if pn.X == cur {
				cur = pn
				continue
			}
			return RefRead
		case *ast.IndexExpr:
			if pn.X == cur {
				cur = pn
				continue
			}
			return RefRead
		case *ast.ParenExpr:
			cur = pn
			continue
		default:
			return RefRead
		}
	}
	return RefRead
}

func parentMapOf(f *ast.File) map[ast.NodeID]ast.Node {
	pm := map[ast.NodeID]ast.Node{}
	if f == nil {
		return pm
	}
	var walk func(parent, cur ast.Node)
	walk = func(parent, cur ast.Node) {
		if cur == nil {
			return
		}
		if parent != nil {
			pm[cur.ID()] = parent
		}
		ast.EachChild(cur, func(c ast.Node) {
			walk(cur, c)
		})
	}
	walk(nil, f)
	return pm
}

func nodeAtSpan(f *ast.File, sp source.Span) ast.Node {
	var found ast.Node
	ast.Inspect(f, func(n ast.Node) bool {
		if n == nil {
			return false
		}
		nsp := n.Span()
		if nsp.Start > sp.Start || nsp.End < sp.End {
			return false
		}
		if id, ok := n.(*ast.Ident); ok && id.Span() == sp {
			found = id
			return false
		}
		return true
	})
	return found
}

func fieldDeclOf(it *types.Item, varIdx, fieldIdx int) (types.FieldDecl, bool) {
	switch d := it.Decl.(type) {
	case *types.StructDecl:
		if fieldIdx >= 0 && fieldIdx < len(d.Fields) {
			return d.Fields[fieldIdx], true
		}
	case *types.ErrorDecl:
		if fieldIdx >= 0 && fieldIdx < len(d.Fields) {
			return d.Fields[fieldIdx], true
		}
	case *types.EnumDecl:
		if varIdx >= 0 && varIdx < len(d.Variants) {
			vs := d.Variants[varIdx].Fields
			if fieldIdx >= 0 && fieldIdx < len(vs) {
				return vs[fieldIdx], true
			}
		}
	}
	return types.FieldDecl{}, false
}
