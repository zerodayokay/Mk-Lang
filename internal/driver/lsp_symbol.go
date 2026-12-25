// Why: mk lsp needs compiler-exact symbol resolution, hover details, definition,
// type-definition, and implementation lookup for both user code and stdlib
// without exposing internal AST, resolve, or check types to internal/lsp.
//
// What: SymbolKind, SymbolHit, Session.SymbolAt, Session.ImplementationsAt,
// and the shared type-substitution, doc-extraction, and zero-validity helpers
// used by the other lsp_*.go files.
//
// How: SymbolAt locates the innermost AST node covering a byte offset in the
// last Check's syntax, consults resolve.Refs, check.Uses, check.Types,
// check.Locals, Body.Generic, types.Table, and Checker.FactsIn, and returns
// an AST-free DTO with substituted generic types and clean untruncated docs.

package driver

import (
	"slices"
	"strings"

	"mk/internal/ast"
	checker "mk/internal/check"
	"mk/internal/resolve"
	"mk/internal/source"
	"mk/internal/types"
)

// SymbolKind classifies the resolved symbol at a source position.
type SymbolKind uint8

const (
	SymNone SymbolKind = iota
	SymLocal
	SymParam
	SymItem
	SymField
	SymVariant
	SymMethod
	SymImplMethod
	SymBuiltin
	SymModule
	SymLabel
	SymTypeParam
	SymError
)

// SymbolHit is the compiler-exact resolution of a source offset.
type SymbolHit struct {
	Kind             SymbolKind
	ItemKind         string // struct, enum, error, interface, alias, const, global, func, test, field, variant, method, local, param, builtin, module, label, typeparam
	Name             string
	Owner            string // owning type display name ("Point", "List", "str")
	OwnerType        string // instantiated owner type ("List[Point]", "Box[Point]")
	ImplIface        string // interface name for SymImplMethod or provided Format
	Span             source.Span
	DeclPos          source.Position
	DeclEnd          source.Position
	TypeDeclPos      source.Position
	TypeDeclEnd      source.Position
	TypeText         string   // checked type with substituted generic args
	SigText          string   // clean signature or declaration head (no /// comments)
	DocLines         []string // untruncated doc lines with /// (or //) stripped
	Contracts        []string // requires / ensures clauses
	Module           string   // module path ("std.json", "main")
	KindFact         string   // "plain", "unique", "linear"
	KindWhy          []string // why a type has its kind
	Facts            string   // e.g. "plain, Zero, Send, Share, Freeze"
	ZeroValid        bool
	Send             bool
	Share            bool
	Freeze           bool
	IsVar            bool
	IsConst          bool
	IsExported       bool
	IsLocal          bool
	IsProvided       bool
	IsFieldShorthand bool
	FieldDeclPos     source.Position
	FieldDeclEnd     source.Position
	LocalDeclPos     source.Position
	LocalDeclEnd     source.Position
	FieldType        string
	Flows            []string
	Errors           []string
	Layout           string
	Members          []string
	LifetimeNote     string
	// Internal identity for driver-internal callers (ImplementationsAt, ReferencesAt).
	itemID          types.ItemID
	memberIdx       uint32
	variantIdxPlus1 uint32 // >0 for enum variant field (varIdx+1); 0 for struct/error field
	localID         resolve.LocalID
	unitItem        types.ItemID
	modID           types.ModuleID
	labelNode       ast.NodeID
	typeParamI      uint32
	typeParamO      types.ItemID
}

// SymbolAt returns compiler-exact symbol information at byte offset off in
// path (as Result.Sources spells it, normalized UTF-8). False before Check,
// when the file has no retained syntax, or when off is not on a symbol.
func (s *Session) SymbolAt(path string, off uint32) (SymbolHit, bool) {
	if s.memo() == nil || s.w.sem5 == nil {
		return SymbolHit{}, false
	}
	f, ok := s.fileAt(path)
	if !ok {
		return SymbolHit{}, false
	}
	m, fi := s.moduleOfFile(f.ID)
	if m == nil || m.info == nil || fi >= len(m.info.Files) {
		return SymbolHit{}, false
	}
	fileInfo := m.info.Files[fi]
	if fileInfo == nil || fileInfo.File == nil {
		return SymbolHit{}, false
	}
	chain := s.nodePathAt(fileInfo.File, off)
	if len(chain) == 0 {
		return SymbolHit{}, false
	}
	var b *checker.Body
	unitID := s.unitAt(m, fi, off)
	if unitID != types.NoItem {
		b = s.body(m, unitID)
	}
	return s.resolveSymbolChain(m, fileInfo, b, unitID, chain, off)
}

// nodePathAt returns the ancestor chain from root (*ast.File) to the innermost
// node covering off. It prefers strict containment (Start <= off < End) on a
// leaf token before accepting boundary hits (off == End).
func (s *Session) nodePathAt(f *ast.File, off uint32) []ast.Node {
	var bestStrict, bestBound []ast.Node
	var cur []ast.Node
	var walk func(ast.Node)
	walk = func(n ast.Node) {
		if n == nil {
			return
		}
		sp := n.Span()
		if sp.File != source.NoFile && (off < sp.Start || off > sp.End) {
			return
		}
		cur = append(cur, n)
		if sp.File != source.NoFile {
			if sp.Start <= off && off < sp.End {
				if bestStrict == nil || isBetterNode(n, bestStrict[len(bestStrict)-1]) {
					bestStrict = slices.Clone(cur)
				}
			} else if sp.Start <= off && off <= sp.End {
				if bestBound == nil || isBetterNode(n, bestBound[len(bestBound)-1]) {
					bestBound = slices.Clone(cur)
				}
			}
		}
		ast.EachChild(n, walk)
		cur = cur[:len(cur)-1]
	}
	walk(f)
	if len(bestStrict) > 0 {
		return bestStrict
	}
	return bestBound
}

func isBetterNode(cand, prev ast.Node) bool {
	cs, ps := cand.Span(), prev.Span()
	clen := cs.End - cs.Start
	plen := ps.End - ps.Start
	if clen != plen {
		return clen < plen
	}
	_, cIdent := cand.(*ast.Ident)
	_, pIdent := prev.(*ast.Ident)
	if cIdent != pIdent {
		return cIdent
	}
	return true
}

// bodyLookup looks up node id's type, use, and bind in b, falling back to any
// unrolled fields-loop Copy covering id.
func (s *Session) bodyLookup(b *checker.Body, id ast.NodeID) (types.TypeID, checker.Use, checker.LocalID) {
	if b == nil || id == 0 {
		return types.NoType, checker.Use{}, 0
	}
	i := int(id) - int(b.Base)
	var t types.TypeID
	var u checker.Use
	var lid checker.LocalID
	if i >= 0 && i < len(b.Types) {
		t = b.Types[i]
		if i < len(b.Uses) {
			u = b.Uses[i]
		}
		if i < len(b.Bind) {
			lid = b.Bind[i]
		}
	}
	if (t == types.NoType || t == types.Poison) && u.Kind == checker.UseNone && lid == 0 {
		for k := range b.Unrolled {
			cp := &b.Unrolled[k]
			j := int(id) - int(cp.Base)
			if j < 0 || j >= len(cp.Types) {
				continue
			}
			if cp.Types[j] != types.NoType && cp.Types[j] != types.Poison {
				t = cp.Types[j]
			}
			if j < len(cp.Uses) && cp.Uses[j].Kind != checker.UseNone {
				u = cp.Uses[j]
			}
			if j < len(cp.Bind) && cp.Bind[j] != 0 {
				lid = cp.Bind[j]
			}
			if t != types.NoType || u.Kind != checker.UseNone || lid != 0 {
				break
			}
		}
	}
	return t, u, lid
}

func (s *Session) refOf(fi *resolve.FileInfo, id ast.NodeID) resolve.Ref {
	if fi == nil || int(id) >= len(fi.Refs) {
		return resolve.Ref{}
	}
	if r := fi.Refs[id]; r.Kind != resolve.RefNone {
		return r
	}
	return s.holeRef(fi, id)
}

func (s *Session) spanPos(sp source.Span) (source.Position, source.Position) {
	if sp.File == source.NoFile {
		return source.Position{}, source.Position{}
	}
	return s.pos(sp.Start, sp.File), s.pos(sp.End, sp.File)
}

func (s *Session) resolveSymbolChain(m *modNode, fi *resolve.FileInfo, b *checker.Body, unitID types.ItemID, chain []ast.Node, off uint32) (SymbolHit, bool) {
	qx := s.index()
	if qx == nil {
		return SymbolHit{}, false
	}
	leaf := chain[len(chain)-1]
	var parent, grand ast.Node
	if len(chain) >= 2 {
		parent = chain[len(chain)-2]
	}
	if len(chain) >= 3 {
		grand = chain[len(chain)-3]
	}

	// 1. Check `..zero` span on CallExpr.
	for i := len(chain) - 1; i >= 0; i-- {
		if ce, ok := chain[i].(*ast.CallExpr); ok && ce.RestZero && ce.RestZeroSpan.File != source.NoFile &&
			ce.RestZeroSpan.Start <= off && off <= ce.RestZeroSpan.End {
			return s.hitRestZero(b, ce), true
		}
	}

	// 2. Check Import lines.
	for i := len(chain) - 1; i >= 0; i-- {
		if imp, ok := chain[i].(*ast.Import); ok {
			return s.hitImport(fi, imp, leaf.Span())
		}
	}

	// 3. SelfParam in a method signature.
	if sp, ok := leaf.(*ast.SelfParam); ok {
		return s.hitSelfParam(m, b, unitID, sp)
	}

	// 4. ImplDecl keyword itself (`impl I for T`).
	if im, ok := leaf.(*ast.ImplDecl); ok {
		return s.hitImplKeyword(fi, im)
	}

	// 5. Leaf is *ast.Ident — check declaration sites and structured parent sites first.
	id, isIdent := leaf.(*ast.Ident)
	if !isIdent {
		return SymbolHit{}, false
	}

	// 5a. Item declaration names, field decls, variant decls, interface method decls, type params, loop labels.
	if h, ok := s.hitDeclIdent(qx, m, fi, b, unitID, id, parent, grand); ok {
		return h, true
	}

	// 5b. Construction argument: named label `Point(x: 1)` or shorthand `Point(x)`.
	if arg, ok := parent.(*ast.Arg); ok {
		if ce, ok := grand.(*ast.CallExpr); ok {
			if h, ok := s.hitCallArgIdent(qx, m, fi, b, unitID, ce, arg, id); ok {
				return h, true
			}
		}
	}

	// 5c. Record literal field `RecField`: `(a: 1)` or shorthand `(a)`.
	if rf, ok := parent.(*ast.RecField); ok {
		if rl, ok := grand.(*ast.RecordLit); ok {
			if h, ok := s.hitRecFieldIdent(qx, m, fi, b, unitID, rl, rf, id); ok {
				return h, true
			}
		}
	}

	// 5d. Pattern field `PatField`: `Point(x, y) := p`, `Point(x: a) := p`, `.Rect(w, h)`, `for var S(a, ..) := opt`.
	if pf, ok := parent.(*ast.PatField); ok && pf.Name == id {
		if h, ok := s.hitPatFieldIdent(qx, m, fi, b, unitID, grand, pf, id); ok {
			return h, true
		}
	}

	// 5e. VariantPattern `.Variant`.
	if vp, ok := parent.(*ast.VariantPattern); ok && vp.Name == id {
		if h, ok := s.hitVariantPattern(qx, b, vp, id); ok {
			return h, true
		}
	}

	// VariantExpr `.Variant`, or the callee of `.Variant(..)`.
	if ve, ok := parent.(*ast.VariantExpr); ok && ve.Name == id {
		n := ast.Node(ve)
		if ce, ok := grand.(*ast.CallExpr); ok && ce.Fun == ast.Expr(ve) {
			n = ce // its use and its type are the call's
		}
		if h, ok := s.hitVariantPattern(qx, b, n, id); ok {
			return h, true
		}
	}

	// 5f. FieldExpr `x.Name` (field, method, interface method, variant, builtin, module item, static method).
	if fe, ok := parent.(*ast.FieldExpr); ok && fe.Name == id {
		if h, ok := s.hitFieldExpr(qx, m, fi, b, unitID, chain, fe, id); ok {
			return h, true
		}
	}

	// 5g. Flow clauses: `from p.f`, `ends p`, `into p.f`, `*a into b.f`, `valid_until p.Ev`.
	if h, ok := s.hitFlowIdent(qx, m, fi, chain, id); ok {
		return h, true
	}

	// 5h. Path segments (`a.b.C` in Path, PathType, PathPattern, RecordPat).
	if p, ok := parent.(*ast.Path); ok {
		if h, ok := s.hitPathIdent(qx, m, fi, b, unitID, chain, p, id); ok {
			return h, true
		}
	}

	// 5i. NamePattern in match arm (binding, const, error test, bool).
	if np, ok := parent.(*ast.NamePattern); ok && np.Name == id {
		if h, ok := s.hitNamePattern(qx, m, fi, b, unitID, np, id); ok {
			return h, true
		}
	}

	// 5j. Break/Continue label.
	if br, ok := parent.(*ast.BreakStmt); ok && br.Label == id {
		return s.hitLabelRef(fi, br.ID(), id)
	}
	if ct, ok := parent.(*ast.ContinueStmt); ok && ct.Label == id {
		return s.hitLabelRef(fi, ct.ID(), id)
	}

	// 5k. General expression/ident reference via resolve.Refs and check.Uses.
	return s.hitGeneralIdent(qx, m, fi, b, unitID, chain, id)
}

func (s *Session) hitImport(fi *resolve.FileInfo, imp *ast.Import, sp source.Span) (SymbolHit, bool) {
	for _, ib := range fi.Imports {
		if ib.Node != imp.ID() {
			continue
		}
		h := SymbolHit{
			Kind:     SymModule,
			ItemKind: "module",
			Name:     s.w.in.Str(ib.Name),
			Module:   ib.Path,
			SigText:  "import " + ib.Path,
			Span:     sp,
			modID:    ib.Module,
		}
		s.fillModuleTarget(&h, ib.Module)
		return h, true
	}
	return SymbolHit{}, false
}

func (s *Session) fillModuleTarget(h *SymbolHit, modID types.ModuleID) {
	if modID == types.NoModule {
		return
	}
	tm := s.w.items.Module(modID)
	if tm == nil {
		return
	}
	if h.Module == "" {
		h.Module = tm.Path
	}
	if h.SigText == "" {
		h.SigText = "import " + tm.Path
	}
	if len(tm.Files) == 0 {
		return
	}
	// Prefer <lastSeg>.mk if present, else first non-test file.
	last := lastSeg(tm.Path) + ".mk"
	pick := tm.Files[0]
	for _, fid := range tm.Files {
		f := s.w.sm.File(fid)
		if f == nil {
			continue
		}
		base := f.Path[strings.LastIndexByte(f.Path, '/')+1:]
		if base == last {
			pick = fid
			break
		}
	}
	f := s.w.sm.File(pick)
	if f != nil {
		h.DeclPos = f.Position(0)
		h.DeclEnd = f.Position(0)
		h.DocLines = extractHeaderComment(f.Contents())
	}
}

func (s *Session) hitSelfParam(m *modNode, b *checker.Body, unitID types.ItemID, sp *ast.SelfParam) (SymbolHit, bool) {
	if b != nil && len(b.Locals) > 1 && b.Locals[1].Name == source.SymSelf {
		loc := b.Locals[1]
		h := SymbolHit{
			Kind:     SymParam,
			ItemKind: "param",
			Name:     "self",
			Span:     sp.Span(),
			DeclPos:  s.pos(sp.Span().Start, sp.Span().File),
			DeclEnd:  s.pos(sp.Span().End, sp.Span().File),
			TypeText: s.w.tab.TypeString(loc.Type, b.Generics),
			IsLocal:  true,
			localID:  1,
			unitItem: unitID,
		}
		h.SigText = "(param) self: " + h.TypeText
		s.fillTypeFacts(&h, s.w.sem5.chk.NewEnv(b.Generics), b.Generics, loc.Type)
		return h, true
	}
	return SymbolHit{}, false
}

func (s *Session) hitImplKeyword(fi *resolve.FileInfo, im *ast.ImplDecl) (SymbolHit, bool) {
	r := s.refOf(fi, im.ID())
	if r.Kind != resolve.RefItem {
		return SymbolHit{}, false
	}
	it := s.w.items.Get(types.ItemID(r.A))
	d, ok := it.Decl.(*types.ImplDecl)
	if !ok {
		return SymbolHit{}, false
	}
	qx := s.index()
	h := SymbolHit{
		Kind:     SymItem,
		ItemKind: "impl",
		Name:     "impl",
		Span:     it.Span,
		DeclPos:  s.pos(it.Span.Start, it.Span.File),
		DeclEnd:  s.pos(it.Span.End, it.Span.File),
		SigText:  "impl " + qx.boundString(d.Bound, d.Generics) + " for " + s.w.tab.TypeString(d.For, d.Generics),
		itemID:   it.ID,
	}
	if d.Bound.Kind == types.BoundInterface && d.Bound.Item != types.NoItem {
		iface := s.w.items.Get(d.Bound.Item)
		h.ImplIface = s.w.in.Str(iface.Name)
		h.TypeDeclPos, h.TypeDeclEnd = s.spanPos(iface.Span)
	}
	return h, true
}

func (s *Session) hitRestZero(b *checker.Body, ce *ast.CallExpr) SymbolHit {
	h := SymbolHit{
		Kind:     SymBuiltin,
		ItemKind: "builtin",
		Name:     "..zero",
		Span:     ce.RestZeroSpan,
		SigText:  "..zero",
	}
	if b == nil {
		h.DocLines = []string{"Fills omitted zero-valid fields with all-zero bytes."}
		return h
	}
	t, u, _ := s.bodyLookup(b, ce.ID())
	if t != types.NoType && t != types.Poison {
		h.TypeText = s.w.tab.TypeString(t, b.Generics)
	}
	var fields []types.FieldDecl
	var instArgs []types.GenericArg
	if u.Inst > 0 && int(u.Inst) < len(b.Generic) {
		instArgs = b.Generic[u.Inst]
	}
	if u.Item != types.NoItem {
		switch d := s.w.items.Get(u.Item).Decl.(type) {
		case *types.StructDecl:
			fields = d.Fields
		case *types.ErrorDecl:
			fields = d.Fields
		case *types.EnumDecl:
			if int(u.Index) < len(d.Variants) {
				fields = d.Variants[u.Index].Fields
			}
		}
	}
	written := map[source.Symbol]bool{}
	for _, a := range ce.Args {
		if a == nil {
			continue
		}
		if a.Name != nil {
			written[a.Name.Name] = true
		} else if id, ok := a.Value.(*ast.Ident); ok {
			written[id.Name] = true
		}
	}
	var omitted []string
	for _, fd := range fields {
		if written[fd.Name] {
			continue
		}
		ft := s.substType(fd.Type, instArgs, types.NoType)
		omitted = append(omitted, s.w.in.Str(fd.Name)+": "+s.w.tab.TypeString(ft, b.Generics))
	}
	if len(omitted) > 0 {
		h.DocLines = []string{"Zero-initializes omitted fields: `" + strings.Join(omitted, ", ") + "`."}
	} else {
		h.DocLines = []string{"Fills omitted zero-valid fields with all-zero bytes."}
	}
	return h
}

func (s *Session) hitDeclIdent(qx *queryIndex, m *modNode, fi *resolve.FileInfo, b *checker.Body, unitID types.ItemID, id *ast.Ident, parent, grand ast.Node) (SymbolHit, bool) {
	switch p := parent.(type) {
	case *ast.StructDecl, *ast.EnumDecl, *ast.ErrorDecl, *ast.InterfaceDecl, *ast.AliasDecl, *ast.ConstDecl, *ast.GlobalDecl:
		if r := s.refOf(fi, p.ID()); r.Kind == resolve.RefItem {
			it := s.w.items.Get(types.ItemID(r.A))
			if it.Span == id.Span() {
				return s.buildItemHit(qx, it, id.Span(), nil, types.NoType, nil), true
			}
		}
	case *ast.FuncName:
		if p.Owner == id {
			if r := s.refOf(fi, id.ID()); r.Kind == resolve.RefItem {
				it := s.w.items.Get(types.ItemID(r.A))
				return s.buildItemHit(qx, it, id.Span(), nil, types.NoType, nil), true
			}
			if r := s.refOf(fi, id.ID()); r.Kind == resolve.RefPrim {
				return s.hitPrim(types.TypeID(r.A), id.Span()), true
			}
		}
		if p.Name == id {
			// Check interface method declaration vs FuncDecl/ExternDecl.
			if sigNode, ok := grand.(*ast.Signature); ok {
				if it, ok := s.itemAtSpan(m, id.Span()); ok {
					return s.buildItemHit(qx, it, id.Span(), nil, types.NoType, nil), true
				}
				if h, ok := s.hitInterfaceMethodDecl(qx, m, sigNode, id); ok {
					return h, true
				}
			}
		}
	case *ast.FieldMember:
		if p.Name == id {
			if sd, ok := grand.(*ast.StructDecl); ok {
				if r := s.refOf(fi, sd.ID()); r.Kind == resolve.RefItem {
					return s.hitFieldOfItem(qx, types.ItemID(r.A), -1, id.Name, id.Span(), nil, nil)
				}
			}
		}
	case *ast.Variant:
		if p.Name == id {
			if ed, ok := grand.(*ast.EnumDecl); ok {
				if r := s.refOf(fi, ed.ID()); r.Kind == resolve.RefItem {
					return s.hitVariantOfItem(qx, types.ItemID(r.A), id.Name, id.Span(), nil, nil)
				}
			}
		}
	case *ast.Field:
		if p.Name == id {
			switch g := grand.(type) {
			case *ast.ErrorDecl:
				if r := s.refOf(fi, g.ID()); r.Kind == resolve.RefItem {
					return s.hitFieldOfItem(qx, types.ItemID(r.A), -1, id.Name, id.Span(), nil, nil)
				}
			case *ast.Variant:
				if it, varIdx, ok := s.enumVariantAtSpan(m, g.Name.Span()); ok {
					return s.hitFieldOfItem(qx, it.ID, varIdx, id.Name, id.Span(), nil, nil)
				}
			}
		}
	case *ast.TypeParam:
		if p.Name == id {
			if owner, idx, ok := s.typeParamAtSpan(m, id.Span()); ok {
				return s.hitTypeParam(qx, owner, idx, id.Span()), true
			}
		}
	case *ast.ForStmt:
		if p.Label == id {
			return s.hitLabelDecl(p, id), true
		}
	case *ast.Param:
		if p.Name == id {
			if h, ok := s.hitLocalBinding(m, b, unitID, id.ID(), p.ID(), id.Span()); ok {
				return h, true
			}
			// Bodiless / interface method parameter: read from signature.
			if h, ok := s.hitBodilessParam(qx, m, id); ok {
				return h, true
			}
		}
	case *ast.BindStmt:
		if p.Name == id {
			return s.hitLocalBinding(m, b, unitID, id.ID(), p.ID(), id.Span())
		}
	case *ast.BindCond:
		if p.Name == id {
			return s.hitLocalBinding(m, b, unitID, id.ID(), p.ID(), id.Span())
		}
	case *ast.InHead:
		if p.Key == id || p.Value == id || slices.Contains(p.Values, id) {
			return s.hitLocalBinding(m, b, unitID, id.ID(), p.ID(), id.Span())
		}
	case *ast.ScopeStmt:
		if p.Name == id {
			return s.hitLocalBinding(m, b, unitID, id.ID(), p.ID(), id.Span())
		}
	case *ast.ElseExpr:
		if p.Name == id {
			return s.hitLocalBinding(m, b, unitID, id.ID(), p.ID(), id.Span())
		}
	}
	return SymbolHit{}, false
}

func (s *Session) itemAtSpan(m *modNode, sp source.Span) (*types.Item, bool) {
	if m.mod == nil {
		return nil, false
	}
	for _, id := range m.mod.Items {
		it := s.w.items.Get(id)
		if it.Span == sp && it.Origin == nil {
			return it, true
		}
	}
	return nil, false
}

func (s *Session) enumVariantAtSpan(m *modNode, sp source.Span) (*types.Item, int, bool) {
	if m.mod == nil {
		return nil, -1, false
	}
	for _, id := range m.mod.Items {
		it := s.w.items.Get(id)
		if ed, ok := it.Decl.(*types.EnumDecl); ok {
			for i, v := range ed.Variants {
				if v.Span == sp {
					return it, i, true
				}
			}
		}
	}
	return nil, -1, false
}

func (s *Session) typeParamAtSpan(m *modNode, sp source.Span) (types.ItemID, uint32, bool) {
	if m.mod == nil {
		return types.NoItem, 0, false
	}
	for _, id := range m.mod.Items {
		it := s.w.items.Get(id)
		var gs []types.GenericParam
		switch d := it.Decl.(type) {
		case *types.StructDecl:
			gs = d.Generics
		case *types.EnumDecl:
			gs = d.Generics
		case *types.InterfaceDecl:
			gs = d.Generics
		case *types.ImplDecl:
			gs = d.Generics
		case *types.AliasDecl:
			gs = d.Generics
		case *types.FuncDecl:
			gs = d.Sig.Generics
		}
		for i, g := range gs {
			if g.Span == sp {
				return id, uint32(i), true
			}
		}
	}
	return types.NoItem, 0, false
}

func (s *Session) hitInterfaceMethodDecl(qx *queryIndex, m *modNode, sigNode *ast.Signature, id *ast.Ident) (SymbolHit, bool) {
	if m.mod == nil {
		return SymbolHit{}, false
	}
	for _, iid := range m.mod.Items {
		it := s.w.items.Get(iid)
		iface, ok := it.Decl.(*types.InterfaceDecl)
		if !ok {
			continue
		}
		for idx := range iface.Methods {
			ms := &iface.Methods[idx]
			if ms.Span == id.Span() || ms.Span == sigNode.Span() {
				return s.buildIfaceMethodHit(qx, it, uint32(idx), id.Span(), nil, types.NoType, iface.Generics), true
			}
		}
	}
	return SymbolHit{}, false
}

func (s *Session) hitBodilessParam(qx *queryIndex, m *modNode, id *ast.Ident) (SymbolHit, bool) {
	if m.mod == nil {
		return SymbolHit{}, false
	}
	checkSig := func(sig *types.Signature, ownerItem types.ItemID) (SymbolHit, bool) {
		for i, p := range sig.Params {
			if p.Span == id.Span() || (p.Span.File == id.Span().File && p.Name == id.Name && p.Span.Start <= id.Span().Start && id.Span().End <= p.Span.End) {
				tstr := s.w.tab.TypeString(p.Type, sig.Generics)
				prefix := "(param) "
				if p.Var {
					prefix += "var "
				}
				if p.Const {
					prefix += "const "
				}
				h := SymbolHit{
					Kind:     SymParam,
					ItemKind: "param",
					Name:     s.w.in.Str(p.Name),
					Span:     id.Span(),
					DeclPos:  s.pos(id.Span().Start, id.Span().File),
					DeclEnd:  s.pos(id.Span().End, id.Span().File),
					TypeText: tstr,
					SigText:  prefix + s.w.in.Str(p.Name) + ": " + tstr,
					IsVar:    p.Var,
					IsConst:  p.Const,
					IsLocal:  true,
					localID:  resolve.LocalID(i + 1),
					unitItem: ownerItem,
				}
				s.fillTypeFacts(&h, s.w.sem5.chk.NewEnv(sig.Generics), sig.Generics, p.Type)
				return h, true
			}
		}
		return SymbolHit{}, false
	}
	for _, iid := range m.mod.Items {
		it := s.w.items.Get(iid)
		switch d := it.Decl.(type) {
		case *types.FuncDecl:
			if h, ok := checkSig(&d.Sig, iid); ok {
				return h, true
			}
		case *types.InterfaceDecl:
			for i := range d.Methods {
				if h, ok := checkSig(&d.Methods[i], iid); ok {
					return h, true
				}
			}
		}
	}
	return SymbolHit{}, false
}

func (s *Session) hitCallArgIdent(qx *queryIndex, m *modNode, fi *resolve.FileInfo, b *checker.Body, unitID types.ItemID, ce *ast.CallExpr, arg *ast.Arg, id *ast.Ident) (SymbolHit, bool) {
	if b == nil {
		return SymbolHit{}, false
	}
	_, argUse, _ := s.bodyLookup(b, arg.ID())
	_, callUse, _ := s.bodyLookup(b, ce.ID())
	var instArgs []types.GenericArg
	if callUse.Inst > 0 && int(callUse.Inst) < len(b.Generic) {
		instArgs = b.Generic[callUse.Inst]
	}
	// Named field label `Point(x: 1)` or `.Circle(r: 1.0)` or `MyErr(msg: "a")`.
	if arg.Name == id && argUse.Kind == checker.UseField && argUse.Item != types.NoItem {
		varIdx := -1
		if s.w.items.Get(argUse.Item).Kind == types.KindEnum && callUse.Kind == checker.UseConstruct {
			varIdx = int(callUse.Index)
		}
		return s.hitFieldOfItem(qx, argUse.Item, varIdx, id.Name, id.Span(), instArgs, b.Generics)
	}
	// Field init shorthand `Point(x)`: arg.Name == nil, arg.Value == id, argUse.Kind == UseField.
	if arg.Name == nil && arg.Value == id && argUse.Kind == checker.UseField && argUse.Item != types.NoItem {
		varIdx := -1
		if s.w.items.Get(argUse.Item).Kind == types.KindEnum && callUse.Kind == checker.UseConstruct {
			varIdx = int(callUse.Index)
		}
		fieldHit, hasField := s.hitFieldOfItem(qx, argUse.Item, varIdx, id.Name, id.Span(), instArgs, b.Generics)
		localHit, hasLocal := s.hitGeneralIdent(qx, m, fi, b, unitID, nil, id)
		if hasLocal {
			if hasField {
				localHit.IsFieldShorthand = true
				localHit.FieldDeclPos = fieldHit.DeclPos
				localHit.FieldDeclEnd = fieldHit.DeclEnd
				localHit.FieldType = fieldHit.TypeText
				localHit.Owner = fieldHit.Owner
				localHit.OwnerType = fieldHit.OwnerType
				localHit.LocalDeclPos = localHit.DeclPos
				localHit.LocalDeclEnd = localHit.DeclEnd
			}
			return localHit, true
		}
		if hasField {
			fieldHit.IsFieldShorthand = true
			return fieldHit, true
		}
	}
	return SymbolHit{}, false
}

func (s *Session) hitRecFieldIdent(qx *queryIndex, m *modNode, fi *resolve.FileInfo, b *checker.Body, unitID types.ItemID, rl *ast.RecordLit, rf *ast.RecField, id *ast.Ident) (SymbolHit, bool) {
	if b == nil {
		return SymbolHit{}, false
	}
	// Shorthand `(x)`: rf.Value == nil, rf.Name == id -> resolves to local x AND record field x.
	if rf.Value == nil && rf.Name == id {
		h, ok := s.hitGeneralIdent(qx, m, fi, b, unitID, nil, id)
		if ok {
			h.IsFieldShorthand = true
			h.LocalDeclPos = h.DeclPos
			h.LocalDeclEnd = h.DeclEnd
			h.FieldDeclPos, h.FieldDeclEnd = s.spanPos(id.Span())
			h.FieldType = h.TypeText
			return h, true
		}
	}
	// Label `(a: 1)`: cursor on `a`.
	if rf.Name == id {
		rt, _, _ := s.bodyLookup(b, rl.ID())
		var ft types.TypeID
		if rf.Value != nil {
			ft, _, _ = s.bodyLookup(b, rf.Value.ID())
		}
		if (ft == types.NoType || ft == types.Poison) && rt != types.NoType && s.w.tab.Kind(rt) == types.KRecord {
			for _, f := range s.w.tab.Get(rt).Fields {
				if f.Name == id.Name {
					ft = f.Type
					break
				}
			}
		}
		tstr := ""
		if ft != types.NoType && ft != types.Poison {
			tstr = s.w.tab.TypeString(ft, b.Generics)
		}
		h := SymbolHit{
			Kind:     SymField,
			ItemKind: "field",
			Name:     s.w.in.Str(id.Name),
			Span:     id.Span(),
			DeclPos:  s.pos(id.Span().Start, id.Span().File),
			DeclEnd:  s.pos(id.Span().End, id.Span().File),
			TypeText: tstr,
			SigText:  "(record field) " + s.w.in.Str(id.Name),
		}
		if tstr != "" {
			h.SigText += ": " + tstr
			s.fillTypeFacts(&h, s.w.sem5.chk.NewEnv(b.Generics), b.Generics, ft)
		}
		if rt != types.NoType && rt != types.Poison {
			h.OwnerType = s.w.tab.TypeString(rt, b.Generics)
		}
		return h, true
	}
	return SymbolHit{}, false
}

func (s *Session) hitPatFieldIdent(qx *queryIndex, m *modNode, fi *resolve.FileInfo, b *checker.Body, unitID types.ItemID, parent ast.Node, pf *ast.PatField, id *ast.Ident) (SymbolHit, bool) {
	// Resolve the owning struct / enum variant / error / record field from parent pattern.
	fieldHit, hasField := s.patFieldDecl(qx, b, parent, id)
	// When pf.Pat == nil, pf.Name is BOTH the field name and the bound local!
	if pf.Pat == nil {
		if locHit, ok := s.hitLocalBinding(m, b, unitID, id.ID(), pf.ID(), id.Span()); ok {
			if hasField {
				locHit.IsFieldShorthand = true
				locHit.FieldDeclPos = fieldHit.DeclPos
				locHit.FieldDeclEnd = fieldHit.DeclEnd
				locHit.FieldType = fieldHit.TypeText
				locHit.Owner = fieldHit.Owner
				locHit.OwnerType = fieldHit.OwnerType
				locHit.LocalDeclPos = locHit.DeclPos
				locHit.LocalDeclEnd = locHit.DeclEnd
			}
			return locHit, true
		}
	}
	if hasField {
		return fieldHit, true
	}
	return SymbolHit{}, false
}

func (s *Session) patFieldDecl(qx *queryIndex, b *checker.Body, parent ast.Node, id *ast.Ident) (SymbolHit, bool) {
	if b == nil || parent == nil {
		return SymbolHit{}, false
	}
	pt, pu, _ := s.bodyLookup(b, parent.ID())
	pt = s.derefType(pt)
	var itemID types.ItemID
	var instArgs []types.GenericArg
	varIdx := -1
	switch pu.Kind {
	case checker.UseVariant:
		itemID, varIdx = pu.Item, int(pu.Index)
	case checker.UseError:
		itemID = pu.Item
	case checker.UseItem:
		itemID = pu.Item
	}
	if pt != types.NoType && pt != types.Poison {
		ty := s.w.tab.Get(pt)
		switch ty.Kind {
		case types.KNamed:
			if itemID == types.NoItem {
				itemID = ty.Item
			}
			instArgs = ty.Args
		case types.KRecord:
			for _, f := range ty.Fields {
				if f.Name == id.Name {
					tstr := s.w.tab.TypeString(f.Type, b.Generics)
					h := SymbolHit{
						Kind:      SymField,
						ItemKind:  "field",
						Name:      s.w.in.Str(id.Name),
						OwnerType: s.w.tab.TypeString(pt, b.Generics),
						Span:      id.Span(),
						DeclPos:   s.pos(id.Span().Start, id.Span().File),
						DeclEnd:   s.pos(id.Span().End, id.Span().File),
						TypeText:  tstr,
						SigText:   "(record field) " + s.w.in.Str(id.Name) + ": " + tstr,
					}
					s.fillTypeFacts(&h, s.w.sem5.chk.NewEnv(b.Generics), b.Generics, f.Type)
					return h, true
				}
			}
		case types.KErrorSet:
			if itemID == types.NoItem {
				if eid := singleError(s.w.tab, ty.Errors); eid != types.NoItem {
					itemID = eid
				}
			}
		}
	}
	if itemID != types.NoItem {
		return s.hitFieldOfItem(qx, itemID, varIdx, id.Name, id.Span(), instArgs, b.Generics)
	}
	return SymbolHit{}, false
}

// hitVariantPattern is the variant that n names by id with a leading dot:
// a VariantPattern, a VariantExpr, or the CallExpr that constructs one.
func (s *Session) hitVariantPattern(qx *queryIndex, b *checker.Body, n ast.Node, id *ast.Ident) (SymbolHit, bool) {
	if b == nil {
		return SymbolHit{}, false
	}
	pt, pu, _ := s.bodyLookup(b, n.ID())
	pt = s.derefType(pt)
	var itemID types.ItemID
	var instArgs []types.GenericArg
	if pu.Kind == checker.UseVariant || pu.Kind == checker.UseConstruct {
		itemID = pu.Item
	}
	if pt != types.NoType && pt != types.Poison && s.w.tab.Kind(pt) == types.KNamed {
		ty := s.w.tab.Get(pt)
		if itemID == types.NoItem {
			itemID = ty.Item
		}
		instArgs = ty.Args
	}
	if itemID != types.NoItem {
		return s.hitVariantOfItem(qx, itemID, id.Name, id.Span(), instArgs, b.Generics)
	}
	return SymbolHit{}, false
}
