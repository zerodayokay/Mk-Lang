// Why: Lexical semantic token scanning suffers from flat std-name collisions
// (Code/Header/Set/Client), impl-method scope mismatches, and treating
// `.Variant` patterns as properties. Compiler-backed semantic tokens resolve
// every identifier directly from the AST, resolve.Refs, and check.Body.
//
// What: SemTokenKind, SemTokenMod, SemTokenHit, and Session.SemanticTokensForFile.
//
// How: Performs a single AST walk over a checked file's retained syntax,
// switching active check.Body when entering functions, methods, impl methods,
// consts, globals, tests, and closures, tracking unsafe blocks/impls, and
// consulting resolve.Refs, check.Body.Uses/Types/Locals, and Checker.FactsIn.

package driver

import (
	"cmp"
	"slices"
	"strings"

	"mk/internal/ast"
	checker "mk/internal/check"
	"mk/internal/resolve"
	"mk/internal/source"
	"mk/internal/types"
)

// SemTokenKind classifies an identifier or semantic token from the compiler.
type SemTokenKind uint8

const (
	SemNone SemTokenKind = iota
	SemLocal
	SemParam
	SemVariable
	SemProperty
	SemEnumMember
	SemMethod
	SemFunction
	SemType
	SemStruct
	SemEnum
	SemInterface
	SemTypeParam
	SemNamespace
	SemKeyword
	SemOperator
	SemMacro
)

// SemTokenMod is a bitmask of semantic token modifiers.
type SemTokenMod uint32

const (
	SemModDecl SemTokenMod = 1 << iota
	SemModReadonly
	SemModModification
	SemModLinear
	SemModUnique
	SemModView
	SemModUnsafe
)

// SemTokenHit is one compiler-resolved semantic token in normalized byte offsets.
type SemTokenHit struct {
	Start uint32
	End   uint32
	Kind  SemTokenKind
	Mods  SemTokenMod
}

// SemanticTokensForFile returns compiler-exact semantic tokens for every
// resolved identifier in path (normalized source text), sorted by Start.
// Returns false when path has no retained syntax or semantics in the session.
func (s *Session) SemanticTokensForFile(path string) ([]SemTokenHit, bool) {
	if s.memo() == nil || s.w.sem5 == nil {
		return nil, false
	}
	f, ok := s.fileAt(path)
	if !ok {
		return nil, false
	}
	m, fiIdx := s.moduleOfFile(f.ID)
	if m == nil || m.info == nil || fiIdx < 0 || fiIdx >= len(m.info.Files) {
		return nil, false
	}
	fi := m.info.Files[fiIdx]
	if fi == nil || fi.File == nil {
		return nil, false
	}
	w := &semTokWalker{
		s:       s,
		m:       m,
		fi:      fi,
		fileID:  f.ID,
		parents: parentMapOf(fi.File),
		bySpan:  map[source.Span]types.ItemID{},
		litSpan: map[source.Span]types.ItemID{},
		seen:    map[uint32]int{},
	}
	if m.mod != nil {
		for _, id := range m.mod.Items {
			it := s.w.items.Get(id)
			if it.Span.File != f.ID {
				continue
			}
			if it.Kind == types.KindLiteral {
				w.litSpan[it.Span] = id
			} else {
				w.bySpan[it.Span] = id
			}
		}
	}
	w.walk(fi.File)
	slices.SortFunc(w.out, func(a, b SemTokenHit) int {
		if d := cmp.Compare(a.Start, b.Start); d != 0 {
			return d
		}
		return cmp.Compare(a.End, b.End)
	})
	return w.out, true
}

type semTokWalker struct {
	s       *Session
	m       *modNode
	fi      *resolve.FileInfo
	fileID  source.FileID
	parents map[ast.NodeID]ast.Node
	bySpan  map[source.Span]types.ItemID
	litSpan map[source.Span]types.ItemID

	unitID  types.ItemID
	body    *checker.Body
	unsafeD int
	out     []SemTokenHit
	seen    map[uint32]int
}

func (w *semTokWalker) emit(sp source.Span, kind SemTokenKind, mods SemTokenMod) {
	if kind == SemNone || sp.File != w.fileID || sp.End <= sp.Start {
		return
	}
	if w.unsafeD > 0 {
		mods |= SemModUnsafe
	}
	if idx, ok := w.seen[sp.Start]; ok {
		// Keep declaration tokens or richer modifiers if emitted twice.
		prev := &w.out[idx]
		if mods&SemModDecl != 0 && prev.Mods&SemModDecl == 0 {
			prev.Kind = kind
			prev.Mods = mods
		} else {
			prev.Mods |= mods
		}
		return
	}
	w.seen[sp.Start] = len(w.out)
	w.out = append(w.out, SemTokenHit{Start: sp.Start, End: sp.End, Kind: kind, Mods: mods})
}

func (w *semTokWalker) withUnit(id types.ItemID, fn func()) {
	if id == types.NoItem {
		fn()
		return
	}
	prevUnit, prevBody := w.unitID, w.body
	w.unitID = id
	if w.m.cmod != nil {
		w.body = w.s.body(w.m, id)
	} else {
		w.body = nil
	}
	fn()
	w.unitID, w.body = prevUnit, prevBody
}

func (w *semTokWalker) itemForDecl(n ast.Node, nameSp source.Span) types.ItemID {
	if r := w.s.refOf(w.fi, n.ID()); r.Kind == resolve.RefItem && types.ItemID(r.A) != types.NoItem {
		return types.ItemID(r.A)
	}
	if id, ok := w.bySpan[nameSp]; ok {
		return id
	}
	if id, ok := w.bySpan[n.Span()]; ok {
		return id
	}
	return types.NoItem
}

func (w *semTokWalker) walk(n ast.Node) {
	if n == nil {
		return
	}
	switch n := n.(type) {
	case *ast.Import:
		if n == nil {
			return
		}
		if n.Alias != nil {
			w.emit(n.Alias.Span(), SemNamespace, SemModDecl)
		}
		if n.Path != nil {
			for i, seg := range n.Path.Names {
				mods := SemTokenMod(0)
				if n.Alias == nil && i == len(n.Path.Names)-1 {
					mods |= SemModDecl
				}
				w.emit(seg.Span(), SemNamespace, mods)
			}
		}
		return

	case *ast.StructDecl:
		if n == nil {
			return
		}
		var nameSp source.Span
		if n.Name != nil {
			nameSp = n.Name.Span()
		}
		id := w.itemForDecl(n, nameSp)
		mods := SemModDecl
		if id != types.NoItem {
			mods |= w.itemTypeMods(w.s.w.items.Get(id))
		}
		if n.Name != nil {
			w.emit(n.Name.Span(), SemStruct, mods)
		}
		w.walkTypeParams(n.TypeParams)
		for _, mem := range n.Members {
			if fm, ok := mem.(*ast.FieldMember); ok && fm.Name != nil {
				fmods := SemModDecl
				if id != types.NoItem {
					fmods |= w.fieldDeclMods(id, -1, fm.Name.Name)
				}
				w.emit(fm.Name.Span(), SemProperty, fmods)
				if fm.Type != nil {
					w.walk(fm.Type)
				}
			} else if mem != nil {
				w.walk(mem)
			}
		}
		return

	case *ast.EnumDecl:
		if n == nil {
			return
		}
		var nameSp source.Span
		if n.Name != nil {
			nameSp = n.Name.Span()
		}
		id := w.itemForDecl(n, nameSp)
		mods := SemModDecl
		if id != types.NoItem {
			mods |= w.itemTypeMods(w.s.w.items.Get(id))
		}
		if n.Name != nil {
			w.emit(n.Name.Span(), SemEnum, mods)
		}
		w.walkTypeParams(n.TypeParams)
		if n.Tag != nil {
			w.walk(n.Tag)
		}
		for vi, v := range n.Variants {
			if v.Name != nil {
				w.emit(v.Name.Span(), SemEnumMember, SemModDecl)
			}
			for _, f := range v.Fields {
				if f.Name != nil {
					fmods := SemModDecl
					if id != types.NoItem {
						fmods |= w.fieldDeclMods(id, vi, f.Name.Name)
					}
					w.emit(f.Name.Span(), SemProperty, fmods)
				}
				if f.Type != nil {
					w.walk(f.Type)
				}
			}
			if v.Value != nil {
				w.walk(v.Value)
			}
		}
		return

	case *ast.ErrorDecl:
		if n == nil {
			return
		}
		var nameSp source.Span
		if n.Name != nil {
			nameSp = n.Name.Span()
			w.emit(nameSp, SemStruct, SemModDecl)
		}
		id := w.itemForDecl(n, nameSp)
		for _, f := range n.Fields {
			if f.Name != nil {
				fmods := SemModDecl
				if id != types.NoItem {
					fmods |= w.fieldDeclMods(id, -1, f.Name.Name)
				}
				w.emit(f.Name.Span(), SemProperty, fmods)
			}
			if f.Type != nil {
				w.walk(f.Type)
			}
		}
		return

	case *ast.InterfaceDecl:
		if n == nil {
			return
		}
		if n.Name != nil {
			w.emit(n.Name.Span(), SemInterface, SemModDecl)
		}
		w.walkTypeParams(n.TypeParams)
		for _, sig := range n.Methods {
			w.walkSignature(sig, types.NoItem, true)
		}
		return

	case *ast.ImplDecl:
		if n == nil {
			return
		}
		if n.Unsafe {
			w.unsafeD++
			defer func() { w.unsafeD-- }()
		}
		w.walkTypeParams(n.TypeParams)
		if n.Interface != nil {
			w.walk(n.Interface)
		}
		if n.For != nil {
			w.walk(n.For)
		}
		for _, fn := range n.Methods {
			if fn != nil {
				w.walk(fn)
			}
		}
		return

	case *ast.AliasDecl:
		if n == nil {
			return
		}
		var nameSp source.Span
		if n.Name != nil {
			nameSp = n.Name.Span()
		}
		id := w.itemForDecl(n, nameSp)
		mods := SemModDecl
		if id != types.NoItem {
			mods |= w.itemTypeMods(w.s.w.items.Get(id))
		}
		if n.Name != nil {
			w.emit(n.Name.Span(), SemType, mods)
		}
		w.walkTypeParams(n.TypeParams)
		if n.Type != nil {
			w.walk(n.Type)
		}
		return

	case *ast.ConstDecl:
		if n == nil {
			return
		}
		var nameSp source.Span
		if n.Name != nil {
			nameSp = n.Name.Span()
			w.emit(nameSp, SemVariable, SemModDecl|SemModReadonly)
		}
		id := w.itemForDecl(n, nameSp)
		if n.Type != nil {
			w.walk(n.Type)
		}
		w.withUnit(id, func() {
			if n.Value != nil {
				w.walk(n.Value)
			}
			if n.Fuel != nil {
				w.walk(n.Fuel)
			}
		})
		return

	case *ast.GlobalDecl:
		if n == nil {
			return
		}
		var nameSp source.Span
		if n.Name != nil {
			nameSp = n.Name.Span()
			w.emit(nameSp, SemVariable, SemModDecl)
		}
		id := w.itemForDecl(n, nameSp)
		if n.Type != nil {
			w.walk(n.Type)
		}
		w.withUnit(id, func() {
			if n.Value != nil {
				w.walk(n.Value)
			}
		})
		return

	case *ast.FuncDecl:
		if n == nil {
			return
		}
		var nameSp source.Span
		if n.Sig != nil && n.Sig.Name != nil && n.Sig.Name.Name != nil {
			nameSp = n.Sig.Name.Name.Span()
		}
		id := w.itemForDecl(n, nameSp)
		isMethod := id != types.NoItem && ownedItem(w.s.w.items.Get(id))
		w.withUnit(id, func() {
			if n.Shader != nil {
				for _, dim := range n.Shader.Workgroup {
					if dim != nil {
						w.walk(dim)
					}
				}
			}
			w.walkSignature(n.Sig, id, isMethod)
			if n.Body != nil {
				w.walk(n.Body)
			}
		})
		return

	case *ast.ExternDecl:
		if n == nil {
			return
		}
		var nameSp source.Span
		if n.Sig != nil && n.Sig.Name != nil && n.Sig.Name.Name != nil {
			nameSp = n.Sig.Name.Name.Span()
		}
		id := w.itemForDecl(n, nameSp)
		w.withUnit(id, func() {
			w.walkSignature(n.Sig, id, false)
			if n.Body != nil {
				w.walk(n.Body)
			}
		})
		return

	case *ast.TestItem:
		if n == nil {
			return
		}
		id := w.itemForDecl(n, n.Span())
		w.withUnit(id, func() {
			if n.Param != nil {
				w.walkParam(n.Param, id)
			}
			if n.Body != nil {
				w.walk(n.Body)
			}
		})
		return

	case *ast.GenItem:
		if n == nil {
			return
		}
		if n.Generator != nil {
			for i, seg := range n.Generator.Names {
				if i == len(n.Generator.Names)-1 {
					w.emit(seg.Span(), SemMacro, 0)
				} else {
					w.emit(seg.Span(), SemNamespace, 0)
				}
			}
		}
		for _, a := range n.Args {
			if a != nil {
				w.walk(a)
			}
		}
		if n.Fuel != nil {
			w.walk(n.Fuel)
		}
		return

	case *ast.FnLit:
		if n == nil {
			return
		}
		litID := types.NoItem
		if r := w.s.refOf(w.fi, n.ID()); r.Kind == resolve.RefItem {
			litID = types.ItemID(r.A)
		} else if id, ok := w.litSpan[n.Span()]; ok {
			litID = id
		}
		w.withUnit(litID, func() {
			for _, p := range n.Params {
				w.walkParam(p, litID)
			}
			if n.Result != nil {
				w.walk(n.Result)
			}
			if n.Body != nil {
				w.walk(n.Body)
			}
		})
		return

	case *ast.UnsafeStmt:
		if n == nil {
			return
		}
		w.unsafeD++
		if n.Body != nil {
			w.walk(n.Body)
		}
		w.unsafeD--
		return

	case *ast.BindStmt:
		if n == nil {
			return
		}
		if n.Name != nil {
			w.emitLocalDecl(n.Name.Span(), n.ID(), n.Name.ID(), n.Var)
		}
		if n.Type != nil {
			w.walk(n.Type)
		}
		if n.Value != nil {
			w.walk(n.Value)
		}
		return

	case *ast.BindCond:
		if n == nil {
			return
		}
		if n.Name != nil {
			w.emitLocalDecl(n.Name.Span(), n.ID(), n.Name.ID(), n.Var)
		}
		if n.Pat != nil {
			w.walk(n.Pat)
		}
		if n.Value != nil {
			w.walk(n.Value)
		}
		return

	case *ast.InHead:
		if n == nil {
			return
		}
		if n.Key != nil {
			w.emitLocalDecl(n.Key.Span(), n.ID(), n.Key.ID(), false)
		}
		for _, v := range n.AllValues() {
			w.emitLocalDecl(v.Span(), n.ID(), v.ID(), false)
		}
		if n.Pat != nil {
			w.walk(n.Pat)
		}
		if n.Source != nil {
			w.walk(n.Source)
		}
		return

	case *ast.ElseExpr:
		if n == nil {
			return
		}
		if n.X != nil {
			w.walk(n.X)
		}
		if n.Name != nil {
			w.emitLocalDecl(n.Name.Span(), n.ID(), n.Name.ID(), false)
		}
		if n.Handler != nil {
			w.walk(n.Handler)
		}
		return

	case *ast.ForStmt:
		if n == nil {
			return
		}
		if n.Label != nil {
			w.emit(n.Label.Span(), SemVariable, SemModDecl)
		}
		if n.Head != nil {
			w.walk(n.Head)
		}
		if n.Body != nil {
			w.walk(n.Body)
		}
		return

	case *ast.BreakStmt:
		if n != nil && n.Label != nil {
			w.emit(n.Label.Span(), SemVariable, 0)
		}
		return

	case *ast.ContinueStmt:
		if n != nil && n.Label != nil {
			w.emit(n.Label.Span(), SemVariable, 0)
		}
		return

	case *ast.VariantExpr:
		if n != nil && n.Name != nil {
			w.emit(n.Name.Span(), SemEnumMember, 0)
		}
		return

	case *ast.VariantPattern:
		if n == nil {
			return
		}
		if n.Name != nil {
			w.emit(n.Name.Span(), SemEnumMember, 0)
		}
		for _, pf := range n.Fields {
			if pf != nil {
				w.walk(pf)
			}
		}
		return

	case *ast.PatField:
		if n == nil {
			return
		}
		if n.Name != nil {
			if n.Pat == nil {
				w.emitLocalDecl(n.Name.Span(), n.ID(), n.Name.ID(), w.isVarDestructure(n))
			} else {
				w.emit(n.Name.Span(), SemProperty, 0)
			}
		}
		if n.Pat != nil {
			w.walk(n.Pat)
		}
		return

	case *ast.NamePattern:
		if n != nil && n.Name != nil {
			if r := w.s.refOf(w.fi, n.ID()); r.Kind == resolve.RefItem || r.Kind == resolve.RefUniverse {
				w.emitRef(r, n.Name.Span(), n)
			} else {
				w.emitLocalDecl(n.Name.Span(), n.ID(), n.Name.ID(), false)
			}
		}
		return

	case *ast.Arg:
		if n == nil {
			return
		}
		if n.Name != nil {
			w.emit(n.Name.Span(), SemProperty, 0)
		}
		if n.Value != nil {
			w.walk(n.Value)
		}
		return

	case *ast.RecField:
		if n == nil {
			return
		}
		if n.Name != nil {
			w.emit(n.Name.Span(), SemProperty, 0)
		}
		if n.Value != nil {
			w.walk(n.Value)
		}
		return

	case *ast.BasicLit:
		w.walkHoles(n)
		return

	case *ast.FieldExpr:
		if n == nil {
			return
		}
		if n.X != nil {
			w.walk(n.X)
		}
		if n.Name != nil {
			w.emitFieldExprName(n)
		}
		return

	case *ast.Path:
		if n != nil {
			w.emitPath(n)
		}
		return

	case *ast.Ident:
		if n != nil {
			w.emitIdent(n)
		}
		return
	}
	ast.EachChild(n, w.walk)
}

func (w *semTokWalker) walkTypeParams(tps *ast.TypeParams) {
	if tps == nil {
		return
	}
	for _, tp := range tps.Params {
		if tp.Name != nil {
			w.emit(tp.Name.Span(), SemTypeParam, SemModDecl)
		}
		if tp.Type != nil {
			w.walk(tp.Type)
		}
		for _, b := range tp.Bounds {
			if b != nil {
				w.walk(b)
			}
		}
	}
}

func (w *semTokWalker) walkSignature(sig *ast.Signature, fnID types.ItemID, isMethod bool) {
	if sig == nil {
		return
	}
	if sig.Name != nil {
		if sig.Name.Owner != nil {
			w.emitIdent(sig.Name.Owner)
		}
		if sig.Name.OwnerArgs != nil {
			w.walk(sig.Name.OwnerArgs)
		}
		if sig.Name.Name != nil {
			kind := SemFunction
			if isMethod || sig.Name.Owner != nil {
				kind = SemMethod
			}
			w.emit(sig.Name.Name.Span(), kind, SemModDecl)
		}
	}
	w.walkTypeParams(sig.TypeParams)
	if sig.Self != nil {
		var mods SemTokenMod = SemModDecl
		if sig.Self.Mode != ast.ByMut {
			mods |= SemModReadonly
		}
		if w.body != nil && len(w.body.Locals) > 1 {
			mods |= w.typeMods(w.body.Locals[1].Type, w.body.Generics)
		}
		sp := sig.Self.Span()
		if sig.Self.Into == nil && len(sig.Self.IntoTargets) == 0 && sp.End >= sp.Start+4 {
			sp.Start = sp.End - 4
		} else if sf := w.s.w.sm.File(w.fileID); sf != nil && int(sp.End) <= len(sf.Text) {
			if idx := strings.Index(sf.Text[sp.Start:sp.End], "self"); idx >= 0 {
				sp.Start += uint32(idx)
				sp.End = sp.Start + 4
			}
		}
		w.emit(sp, SemParam, mods)
	}
	for _, p := range sig.Params {
		w.walkParam(p, fnID)
	}
	if sig.Result != nil {
		w.walk(sig.Result)
	}
	for _, fl := range sig.Flows {
		if fl != nil {
			w.walkFlow(fl)
		}
	}
	for _, c := range sig.Contracts {
		if c != nil && c.X != nil {
			w.walk(c.X)
		}
	}
}

func (w *semTokWalker) walkParam(p *ast.Param, fnID types.ItemID) {
	if p == nil {
		return
	}
	if p.Name != nil {
		mods := SemModDecl
		if !p.Var {
			mods |= SemModReadonly
		}
		if fnID != types.NoItem {
			it := w.s.w.items.Get(fnID)
			if fd, ok := it.Decl.(*types.FuncDecl); ok {
				if pidx := fd.Sig.ParamByName(p.Name.Name); pidx != types.NoParam {
					mods |= w.typeMods(fd.Sig.Param(pidx).Type, fd.Sig.Generics)
				}
			}
		}
		w.emit(p.Name.Span(), SemParam, mods)
	}
	if p.Type != nil {
		w.walk(p.Type)
	}
	if p.Into != nil {
		w.emit(p.Into.Span(), SemParam, 0)
	}
	for _, t := range p.IntoTargets {
		if t.Target != nil {
			w.emit(t.Target.Span(), SemParam, 0)
		}
		for _, seg := range t.Path {
			w.emit(seg.Span(), SemProperty, 0)
		}
	}
}

func (w *semTokWalker) walkFlow(fl ast.Flow) {
	ast.Inspect(fl, func(n ast.Node) bool {
		switch fn := n.(type) {
		case *ast.Source:
			for i, id := range fn.Names {
				if i == 0 {
					w.emit(id.Span(), SemParam, 0)
				} else {
					w.emit(id.Span(), SemProperty, 0)
				}
			}
			return false
		case *ast.EndsFlow:
			if fn.Name != nil {
				w.emit(fn.Name.Span(), SemParam, 0)
			}
			return false
		case *ast.IntoTarget:
			if fn.Target != nil {
				w.emit(fn.Target.Span(), SemParam, 0)
			}
			for _, id := range fn.Path {
				w.emit(id.Span(), SemProperty, 0)
			}
			return false
		case *ast.StoreFlow:
			if fn.From != nil {
				w.emit(fn.From.Span(), SemParam, 0)
			}
			if fn.Into != nil {
				w.emit(fn.Into.Span(), SemParam, 0)
			}
			for _, id := range fn.IntoPath {
				w.emit(id.Span(), SemProperty, 0)
			}
			return false
		case *ast.FieldSrc:
			if fn.Name != nil {
				w.emit(fn.Name.Span(), SemProperty, 0)
			}
			return true
		}
		return true
	})
}

func (w *semTokWalker) emitFieldExprName(fe *ast.FieldExpr) {
	sp := fe.Name.Span()
	if r := w.s.refOf(w.fi, fe.ID()); r.Kind == resolve.RefItem && types.ItemID(r.A) != types.NoItem {
		it := w.s.w.items.Get(types.ItemID(r.A))
		k, mods := w.itemKindAndMods(it)
		w.emit(sp, k, mods)
		return
	}
	if w.body != nil {
		t, u, _ := w.s.bodyLookup(w.body, fe.ID())
		if u.Kind == checker.UseNone {
			if p := w.parents[fe.ID()]; p != nil {
				if ce, ok := p.(*ast.CallExpr); ok && ce.Fun == fe {
					_, u, _ = w.s.bodyLookup(w.body, ce.ID())
				} else if ix, ok := p.(*ast.IndexExpr); ok && ix.X == fe {
					_, u, _ = w.s.bodyLookup(w.body, ix.ID())
					if u.Kind == checker.UseNone {
						if ce, ok := w.parents[ix.ID()].(*ast.CallExpr); ok && ce.Fun == ix {
							_, u, _ = w.s.bodyLookup(w.body, ce.ID())
						}
					}
				}
			}
		}
		switch u.Kind {
		case checker.UseMethod, checker.UseIfaceMethod, checker.UseBuiltin:
			w.emit(sp, SemMethod, 0)
			return
		case checker.UseVariant:
			w.emit(sp, SemEnumMember, 0)
			return
		case checker.UseConstruct:
			if u.Item != types.NoItem && w.s.w.items.Get(u.Item).Kind == types.KindEnum {
				w.emit(sp, SemEnumMember, 0)
				return
			}
			w.emit(sp, SemType, 0)
			return
		case checker.UseField:
			mods := w.typeMods(t, w.body.Generics)
			if w.s.classifyExprAccess(w.body, w.parents, fe) == RefWrite {
				mods |= SemModModification
			}
			w.emit(sp, SemProperty, mods)
			return
		case checker.UseItem:
			if u.Item != types.NoItem {
				k, mods := w.itemKindAndMods(w.s.w.items.Get(u.Item))
				w.emit(sp, k, mods)
				return
			}
		}
	}
	w.emit(sp, SemProperty, 0)
}

func (w *semTokWalker) emitPath(p *ast.Path) {
	if len(p.Names) == 0 {
		return
	}
	r := w.s.refOf(w.fi, p.ID())
	if r.Kind == resolve.RefNone && w.parents[p.ID()] != nil {
		r = w.s.refOf(w.fi, w.parents[p.ID()].ID())
	}
	if r.Kind != resolve.RefNone {
		segs := int(r.Segs)
		if segs <= 0 || segs > len(p.Names) {
			segs = len(p.Names)
		}
		for i := 0; i < segs-1; i++ {
			w.emit(p.Names[i].Span(), SemNamespace, 0)
		}
		w.emitRef(r, p.Names[segs-1].Span(), p)
		for i := segs; i < len(p.Names); i++ {
			k := SemProperty
			if w.body != nil {
				_, u, _ := w.s.bodyLookup(w.body, p.ID())
				if u.Kind == checker.UseNone && w.parents[p.ID()] != nil {
					_, u, _ = w.s.bodyLookup(w.body, w.parents[p.ID()].ID())
				}
				switch u.Kind {
				case checker.UseVariant:
					k = SemEnumMember
				case checker.UseConstruct:
					if u.Item != types.NoItem && w.s.w.items.Get(u.Item).Kind == types.KindEnum {
						k = SemEnumMember
					}
				case checker.UseMethod, checker.UseIfaceMethod:
					k = SemMethod
				}
			}
			w.emit(p.Names[i].Span(), k, 0)
		}
		return
	}
	for _, seg := range p.Names {
		w.emitIdent(seg)
	}
}

func (w *semTokWalker) emitIdent(id *ast.Ident) {
	if id == nil {
		return
	}
	r := w.s.refOf(w.fi, id.ID())
	if r.Kind != resolve.RefNone {
		w.emitRef(r, id.Span(), id)
		return
	}
	if w.body != nil {
		_, u, _ := w.s.bodyLookup(w.body, id.ID())
		if u.Kind == checker.UseItem && u.Item != types.NoItem {
			k, mods := w.itemKindAndMods(w.s.w.items.Get(u.Item))
			w.emit(id.Span(), k, mods)
		}
	}
}

func (w *semTokWalker) emitRef(r resolve.Ref, sp source.Span, n ast.Node) {
	switch r.Kind {
	case resolve.RefLocal:
		mods := w.localRefMods(types.ItemID(r.B), resolve.LocalID(r.A), n)
		w.emit(sp, SemLocal, mods)
	case resolve.RefParam:
		mods := w.localRefMods(types.ItemID(r.B), resolve.LocalID(r.A), n)
		w.emit(sp, SemParam, mods)
	case resolve.RefCapture:
		origU, origL, ok := w.s.chaseCapture(w.m, types.ItemID(r.B), r.A)
		if !ok {
			w.emit(sp, SemLocal, 0)
			return
		}
		kind := SemLocal
		if it := w.s.w.items.Get(origU); it.Kind == types.KindFunc {
			if fd, ok := it.Decl.(*types.FuncDecl); ok && int(origL) >= 1 && int(origL) <= len(fd.Sig.Params) {
				kind = SemParam
			}
		}
		mods := w.localRefMods(origU, origL, n)
		w.emit(sp, kind, mods)
	case resolve.RefItem:
		if id := types.ItemID(r.A); id != types.NoItem {
			it := w.s.w.items.Get(id)
			k, mods := w.itemKindAndMods(it)
			if it.Kind == types.KindGlobal && w.s.classifyExprAccess(w.body, w.parents, n) == RefWrite {
				mods |= SemModModification
			}
			w.emit(sp, k, mods)
		}
	case resolve.RefModule:
		w.emit(sp, SemNamespace, 0)
	case resolve.RefTypeParam:
		w.emit(sp, SemTypeParam, 0)
	case resolve.RefPrim, resolve.RefSelfType:
		w.emit(sp, SemType, 0)
	case resolve.RefField:
		w.emit(sp, SemProperty, 0)
	case resolve.RefResult:
		w.emit(sp, SemVariable, SemModReadonly)
	case resolve.RefUniverse:
		name := w.s.w.in.Str(source.Symbol(r.A))
		switch name {
		case "Assert", "Panic", "Cast", "Trunc", "SizeOf", "AlignOf", "Zero", "EvalArena":
			w.emit(sp, SemFunction, 0)
		case "Plain", "Send", "Share", "Freeze", "Fields":
			w.emit(sp, SemInterface, 0)
		case "Target":
			w.emit(sp, SemVariable, SemModReadonly)
		default:
			w.emit(sp, SemKeyword, 0)
		}
	}
}

func (w *semTokWalker) emitLocalDecl(sp source.Span, parentID, idNode ast.NodeID, isVar bool) {
	mods := SemModDecl
	if !isVar {
		mods |= SemModReadonly
	}
	if w.body != nil {
		_, _, lid := w.s.bodyLookup(w.body, idNode)
		if lid == 0 {
			_, _, lid = w.s.bodyLookup(w.body, parentID)
		}
		if lid > 0 && int(lid) < len(w.body.Locals) {
			loc := w.body.Locals[lid]
			if loc.Var {
				mods &^= SemModReadonly
			}
			mods |= w.typeMods(loc.Type, w.body.Generics)
		}
	}
	w.emit(sp, SemLocal, mods)
}

func (w *semTokWalker) isVarDestructure(pf *ast.PatField) bool {
	cur := ast.Node(pf)
	for depth := 0; depth < 8 && cur != nil; depth++ {
		switch p := w.parents[cur.ID()].(type) {
		case *ast.DestructureStmt:
			return p.Var
		case *ast.BindCond:
			return p.Var
		case nil:
			return false
		default:
			cur = p
		}
	}
	return false
}

func (w *semTokWalker) localRefMods(unitID types.ItemID, lid resolve.LocalID, n ast.Node) SemTokenMod {
	var mods SemTokenMod
	isVar := false
	b := w.body
	if unitID != w.unitID && unitID != types.NoItem && w.m.cmod != nil {
		b = w.s.body(w.m, unitID)
	}
	if b != nil && int(lid) < len(b.Locals) {
		loc := b.Locals[lid]
		isVar = loc.Var
		mods |= w.typeMods(loc.Type, b.Generics)
	}
	if !isVar {
		mods |= SemModReadonly
	}
	if w.s.classifyExprAccess(w.body, w.parents, n) == RefWrite {
		mods |= SemModModification
	}
	return mods
}

func (w *semTokWalker) itemKindAndMods(it *types.Item) (SemTokenKind, SemTokenMod) {
	switch it.Kind {
	case types.KindStruct:
		return SemStruct, w.itemTypeMods(it)
	case types.KindEnum:
		return SemEnum, w.itemTypeMods(it)
	case types.KindError:
		return SemStruct, 0
	case types.KindInterface:
		return SemInterface, 0
	case types.KindAlias:
		return SemType, w.itemTypeMods(it)
	case types.KindConst:
		return SemVariable, SemModReadonly
	case types.KindGlobal:
		return SemVariable, 0
	case types.KindFunc:
		if ownedItem(it) {
			return SemMethod, 0
		}
		return SemFunction, 0
	case types.KindGen:
		return SemMacro, 0
	default:
		return SemType, 0
	}
}

func (w *semTokWalker) itemTypeMods(it *types.Item) SemTokenMod {
	if sd, ok := it.Decl.(*types.StructDecl); ok {
		var m SemTokenMod
		if sd.Linear {
			m |= SemModLinear
		}
		if sd.View {
			m |= SemModView
		}
		if len(sd.Generics) == 0 {
			m |= w.typeMods(w.s.w.tab.Named(it.ID, nil), nil)
		}
		return m
	}
	if ed, ok := it.Decl.(*types.EnumDecl); ok && len(ed.Generics) == 0 {
		return w.typeMods(w.s.w.tab.Named(it.ID, nil), nil)
	}
	if ad, ok := it.Decl.(*types.AliasDecl); ok && len(ad.Generics) == 0 {
		return w.typeMods(ad.Type, nil)
	}
	return 0
}

func (w *semTokWalker) fieldDeclMods(itemID types.ItemID, varIdx int, sym source.Symbol) SemTokenMod {
	it := w.s.w.items.Get(itemID)
	gens := itemGenerics(it)
	var fields []types.FieldDecl
	switch d := it.Decl.(type) {
	case *types.StructDecl:
		fields = d.Fields
	case *types.ErrorDecl:
		fields = d.Fields
	case *types.EnumDecl:
		if varIdx >= 0 && varIdx < len(d.Variants) {
			fields = d.Variants[varIdx].Fields
		}
	}
	for _, f := range fields {
		if f.Name == sym {
			return w.typeMods(f.Type, gens)
		}
	}
	return 0
}

func (w *semTokWalker) typeMods(t types.TypeID, gens []types.GenericParam) SemTokenMod {
	if t == types.NoType || t == types.Poison {
		return 0
	}
	var m SemTokenMod
	u := w.s.derefType(t)
	if w.s.w.tab.Kind(u) == types.KNamed {
		it := w.s.w.items.Get(w.s.w.tab.Get(u).Item)
		if sd, ok := it.Decl.(*types.StructDecl); ok && sd.View {
			m |= SemModView
		}
	}
	facts := w.s.w.sem5.chk.FactsIn(w.s.w.sem5.chk.NewEnv(gens), t)
	switch facts.Kind {
	case types.Linear:
		m |= SemModLinear
	case types.Unique:
		m |= SemModUnique
	}
	return m
}
