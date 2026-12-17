// Why: Keeps compiler-backed symbol resolution modular and under the file-size cap.
//
// What: Field, path, flow, general identifier, local, capture, field, and
// variant resolution helpers for Session.SymbolAt.
//
// How: Split from lsp_symbol.go; shares Session helpers with lsp_symbol*.go.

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

func (s *Session) hitFieldExpr(qx *queryIndex, m *modNode, fi *resolve.FileInfo, b *checker.Body, unitID types.ItemID, chain []ast.Node, fe *ast.FieldExpr, id *ast.Ident) (SymbolHit, bool) {
	// Module-qualified item via resolve.Refs (`fs.ReadText`, `mod.Point`).
	if r := s.refOf(fi, fe.ID()); r.Kind == resolve.RefItem {
		var instArgs []types.GenericArg
		var ctxGens []types.GenericParam
		if b != nil {
			ctxGens = b.Generics
			instArgs = s.instArgsInChain(b, chain, fe)
		}
		return s.buildItemHit(qx, s.w.items.Get(types.ItemID(r.A)), id.Span(), instArgs, types.NoType, ctxGens), true
	}
	if b == nil {
		return SymbolHit{}, false
	}
	ft, fu, _ := s.bodyLookup(b, fe.ID())
	instArgs := s.instArgsInChain(b, chain, fe)
	// For namespace calls `T.New()` or `T.New[U]()`, the Use lives on CallExpr (or IndexExpr).
	if fu.Kind == checker.UseNone {
		fu = s.callUseInChain(b, chain, fe)
	}
	recvType, _, _ := s.bodyLookup(b, fe.X.ID())
	derefRecv := s.derefType(recvType)
	var recvArgs []types.GenericArg
	if derefRecv != types.NoType && derefRecv != types.Poison && s.w.tab.Kind(derefRecv) == types.KNamed {
		recvArgs = s.w.tab.Get(derefRecv).Args
	}
	if len(instArgs) == 0 && len(recvArgs) > 0 {
		instArgs = recvArgs
	}

	switch fu.Kind {
	case checker.UseField:
		if fu.Item != types.NoItem {
			h, ok := s.hitFieldOfItem(qx, fu.Item, -1, id.Name, id.Span(), recvArgs, b.Generics)
			if ok {
				if ft != types.NoType && ft != types.Poison {
					h.TypeText = s.w.tab.TypeString(ft, b.Generics)
					h.SigText = "(field) " + h.Name + ": " + h.TypeText
					s.fillTypeFacts(&h, s.w.sem5.chk.NewEnv(b.Generics), b.Generics, ft)
				}
				if derefRecv != types.NoType && derefRecv != types.Poison {
					h.OwnerType = s.w.tab.TypeString(derefRecv, b.Generics)
				}
				return h, true
			}
		}
		// Record field access `rec.a`.
		tstr := ""
		if ft != types.NoType && ft != types.Poison {
			tstr = s.w.tab.TypeString(ft, b.Generics)
		}
		h := SymbolHit{
			Kind:     SymField,
			ItemKind: "field",
			Name:     s.w.in.Str(id.Name),
			Span:     id.Span(),
			TypeText: tstr,
			SigText:  "(record field) " + s.w.in.Str(id.Name),
		}
		if tstr != "" {
			h.SigText += ": " + tstr
			s.fillTypeFacts(&h, s.w.sem5.chk.NewEnv(b.Generics), b.Generics, ft)
		}
		if derefRecv != types.NoType && derefRecv != types.Poison {
			h.OwnerType = s.w.tab.TypeString(derefRecv, b.Generics)
		}
		return h, true

	case checker.UseVariant:
		return s.hitVariantOfItem(qx, fu.Item, id.Name, id.Span(), instArgs, b.Generics)

	case checker.UseMethod, checker.UseItem:
		if fu.Item != types.NoItem {
			it := s.w.items.Get(fu.Item)
			if len(instArgs) == 0 && fu.Inst > 0 && int(fu.Inst) < len(b.Generic) {
				instArgs = b.Generic[fu.Inst]
			}
			h := s.buildItemHit(qx, it, id.Span(), instArgs, derefRecv, b.Generics)
			if derefRecv != types.NoType && derefRecv != types.Poison && h.OwnerType == "" {
				h.OwnerType = s.w.tab.TypeString(derefRecv, b.Generics)
			}
			return h, true
		}

	case checker.UseIfaceMethod:
		if fu.Item != types.NoItem {
			iface := s.w.items.Get(fu.Item)
			if len(instArgs) == 0 && fu.Inst > 0 && int(fu.Inst) < len(b.Generic) {
				instArgs = b.Generic[fu.Inst]
			}
			return s.buildIfaceMethodHit(qx, iface, fu.Index, id.Span(), instArgs, derefRecv, b.Generics), true
		}

	case checker.UseConstruct:
		if fu.Item != types.NoItem {
			it := s.w.items.Get(fu.Item)
			if it.Kind == types.KindEnum {
				return s.hitVariantOfItem(qx, fu.Item, id.Name, id.Span(), instArgs, b.Generics)
			}
			return s.buildItemHit(qx, it, id.Span(), instArgs, types.NoType, b.Generics), true
		}

	case checker.UseBuiltin:
		return s.hitBuiltinUse(checker.Builtin(fu.Index), id.Span(), derefRecv, ft, b.Generics), true
	}

	// Fallback: static `Type.Variant` where Type is a named enum and `fe` has type `KNamed`.
	if ft != types.NoType && ft != types.Poison && s.w.tab.Kind(ft) == types.KNamed {
		ty := s.w.tab.Get(ft)
		if it := s.w.items.Get(ty.Item); it.Kind == types.KindEnum {
			if h, ok := s.hitVariantOfItem(qx, it.ID, id.Name, id.Span(), ty.Args, b.Generics); ok {
				return h, true
			}
		}
	}
	return SymbolHit{}, false
}

func (s *Session) instArgsInChain(b *checker.Body, chain []ast.Node, start ast.Node) []types.GenericArg {
	if b == nil {
		return nil
	}
	checkNode := func(n ast.Node) []types.GenericArg {
		_, u, _ := s.bodyLookup(b, n.ID())
		if u.Inst > 0 && int(u.Inst) < len(b.Generic) {
			return b.Generic[u.Inst]
		}
		return nil
	}
	if args := checkNode(start); len(args) > 0 {
		return args
	}
	for i := len(chain) - 1; i >= 0; i-- {
		switch n := chain[i].(type) {
		case *ast.CallExpr:
			if args := checkNode(n); len(args) > 0 {
				return args
			}
			return nil
		case *ast.IndexExpr:
			if args := checkNode(n); len(args) > 0 {
				return args
			}
		case *ast.PathType:
			t, _, _ := s.bodyLookup(b, n.ID())
			if t != types.NoType && s.w.tab.Kind(t) == types.KNamed {
				return s.w.tab.Get(t).Args
			}
		}
	}
	return nil
}

func (s *Session) callUseInChain(b *checker.Body, chain []ast.Node, fe *ast.FieldExpr) checker.Use {
	for i := len(chain) - 1; i >= 0; i-- {
		switch n := chain[i].(type) {
		case *ast.CallExpr:
			if n.Fun == fe {
				_, u, _ := s.bodyLookup(b, n.ID())
				return u
			}
			if idx, ok := n.Fun.(*ast.IndexExpr); ok && idx.X == fe {
				_, u, _ := s.bodyLookup(b, n.ID())
				return u
			}
			return checker.Use{}
		case *ast.IndexExpr:
			if n.X == fe {
				_, u, _ := s.bodyLookup(b, n.ID())
				if u.Kind != checker.UseNone {
					return u
				}
			}
		}
	}
	return checker.Use{}
}

func (s *Session) hitFlowIdent(qx *queryIndex, m *modNode, fi *resolve.FileInfo, chain []ast.Node, id *ast.Ident) (SymbolHit, bool) {
	// Find enclosing signature for flow clauses.
	var sigNode *ast.Signature
	for i := len(chain) - 1; i >= 0; i-- {
		if sn, ok := chain[i].(*ast.Signature); ok {
			sigNode = sn
			break
		}
	}
	if sigNode == nil {
		return SymbolHit{}, false
	}
	var fnItem *types.Item
	if sigNode.Name != nil && sigNode.Name.Name != nil {
		if it, ok := s.itemAtSpan(m, sigNode.Name.Name.Span()); ok {
			fnItem = it
		}
	}
	if fnItem == nil {
		return SymbolHit{}, false
	}
	fd, ok := fnItem.Decl.(*types.FuncDecl)
	if !ok {
		return SymbolHit{}, false
	}
	sig := &fd.Sig
	parent := chain[len(chain)-2]
	switch p := parent.(type) {
	case *ast.Source:
		// p.Names[0] is parameter, p.Names[1:] are field steps!
		idx := slices.Index(p.Names, id)
		if idx < 0 {
			return SymbolHit{}, false
		}
		pidx := sig.ParamByName(p.Names[0].Name)
		if pidx == types.NoParam {
			return SymbolHit{}, false
		}
		param := sig.Param(pidx)
		if idx == 0 {
			return s.paramHitFromSig(fnItem.ID, sig, pidx, id.Span()), true
		}
		return s.walkFieldPathHit(qx, param.Type, p.Names[1:idx+1], id.Span(), sig.Generics)
	case *ast.EndsFlow:
		if p.Name == id {
			if pidx := sig.ParamByName(id.Name); pidx != types.NoParam {
				return s.paramHitFromSig(fnItem.ID, sig, pidx, id.Span()), true
			}
		}
	case *ast.IntoTarget:
		if p.Target == id {
			if pidx := sig.ParamByName(id.Name); pidx != types.NoParam {
				return s.paramHitFromSig(fnItem.ID, sig, pidx, id.Span()), true
			}
		}
		if idx := slices.Index(p.Path, id); idx >= 0 {
			if pidx := sig.ParamByName(p.Target.Name); pidx != types.NoParam {
				return s.walkFieldPathHit(qx, sig.Param(pidx).Type, p.Path[:idx+1], id.Span(), sig.Generics)
			}
		}
	case *ast.StoreFlow:
		if p.From == id {
			if pidx := sig.ParamByName(id.Name); pidx != types.NoParam {
				return s.paramHitFromSig(fnItem.ID, sig, pidx, id.Span()), true
			}
		}
		if p.Into == id {
			if pidx := sig.ParamByName(id.Name); pidx != types.NoParam {
				return s.paramHitFromSig(fnItem.ID, sig, pidx, id.Span()), true
			}
		}
		if idx := slices.Index(p.IntoPath, id); idx >= 0 {
			if pidx := sig.ParamByName(p.Into.Name); pidx != types.NoParam {
				return s.walkFieldPathHit(qx, sig.Param(pidx).Type, p.IntoPath[:idx+1], id.Span(), sig.Generics)
			}
		}
	case *ast.FieldSrc:
		if p.Name == id {
			rt := sig.Result
			for s.w.tab.Kind(rt) == types.KOptional || s.w.tab.Kind(rt) == types.KErrorUnion {
				rt = s.w.tab.Get(rt).Elem
			}
			rt = s.derefType(rt)
			if s.w.tab.Kind(rt) == types.KNamed {
				ty := s.w.tab.Get(rt)
				return s.hitFieldOfItem(qx, ty.Item, -1, id.Name, id.Span(), ty.Args, sig.Generics)
			}
		}
	}
	return SymbolHit{}, false
}

func (s *Session) paramHitFromSig(fnID types.ItemID, sig *types.Signature, pidx types.ParamIndex, sp source.Span) SymbolHit {
	p := sig.Param(pidx)
	name := s.w.in.Str(p.Name)
	if pidx == 1 && sig.Receiver != types.NoReceiver {
		name = "self"
	}
	tstr := s.w.tab.TypeString(p.Type, sig.Generics)
	declSpan := p.Span
	if name != "" && declSpan.File != source.NoFile && declSpan.End-declSpan.Start > uint32(len(name)) {
		if sf := s.w.sm.File(declSpan.File); sf != nil && int(declSpan.End) <= len(sf.Text) {
			seg := sf.Text[declSpan.Start:declSpan.End]
			if idx := strings.Index(seg, name); idx >= 0 {
				declSpan.Start += uint32(idx)
				declSpan.End = declSpan.Start + uint32(len(name))
			}
		}
	}
	h := SymbolHit{
		Kind:     SymParam,
		ItemKind: "param",
		Name:     name,
		Span:     sp,
		DeclPos:  s.pos(declSpan.Start, declSpan.File),
		DeclEnd:  s.pos(declSpan.End, declSpan.File),
		TypeText: tstr,
		SigText:  "(param) " + name + ": " + tstr,
		IsVar:    p.Var,
		IsConst:  p.Const,
		IsLocal:  true,
		localID:  resolve.LocalID(pidx),
		unitItem: fnID,
	}
	s.fillTypeFacts(&h, s.w.sem5.chk.NewEnv(sig.Generics), sig.Generics, p.Type)
	return h
}

func (s *Session) walkFieldPathHit(qx *queryIndex, startType types.TypeID, steps []*ast.Ident, sp source.Span, gens []types.GenericParam) (SymbolHit, bool) {
	t := startType
	for i, step := range steps {
		t = s.derefType(t)
		ty := s.w.tab.Get(t)
		if ty.Kind != types.KNamed {
			return SymbolHit{}, false
		}
		sd, ok := s.w.items.Get(ty.Item).Decl.(*types.StructDecl)
		if !ok {
			return SymbolHit{}, false
		}
		found := -1
		for k, fd := range sd.Fields {
			if fd.Name == step.Name {
				found = k
				break
			}
		}
		if found < 0 {
			return SymbolHit{}, false
		}
		if i == len(steps)-1 {
			return s.hitFieldOfItem(qx, ty.Item, -1, step.Name, sp, ty.Args, gens)
		}
		t = s.substType(sd.Fields[found].Type, ty.Args, types.NoType)
	}
	return SymbolHit{}, false
}

func (s *Session) hitPathIdent(qx *queryIndex, m *modNode, fi *resolve.FileInfo, b *checker.Body, unitID types.ItemID, chain []ast.Node, p *ast.Path, id *ast.Ident) (SymbolHit, bool) {
	idx := slices.Index(p.Names, id)
	if idx < 0 {
		return SymbolHit{}, false
	}
	r := s.refOf(fi, p.ID())
	if r.Kind == resolve.RefNone && len(chain) >= 3 {
		r = s.refOf(fi, chain[len(chain)-3].ID())
	}
	// Module prefix before Segs (e.g. `fs` in `fs.File` or `std` in `std.fs.File`).
	if idx < int(r.Segs)-1 {
		for _, ib := range fi.Imports {
			if ib.Name == p.Names[0].Name {
				h := SymbolHit{
					Kind:     SymModule,
					ItemKind: "module",
					Name:     s.w.in.Str(ib.Name),
					Module:   ib.Path,
					SigText:  "import " + ib.Path,
					Span:     id.Span(),
					modID:    ib.Module,
				}
				s.fillModuleTarget(&h, ib.Module)
				return h, true
			}
		}
	}
	// Exact segment resolved by resolve.Refs.
	if int(r.Segs) == 0 || idx == int(r.Segs)-1 {
		var instArgs []types.GenericArg
		var ctxGens []types.GenericParam
		if b != nil {
			ctxGens = b.Generics
			instArgs = s.instArgsInChain(b, chain, p)
		}
		return s.hitRef(qx, m, fi, b, unitID, r, id.Span(), instArgs, ctxGens)
	}
	// Tail segment past Segs: enum variant `Color.Red` or `mod.Color.Red` in PathPattern.
	if idx > int(r.Segs)-1 && r.Kind == resolve.RefItem {
		it := s.w.items.Get(types.ItemID(r.A))
		if it.Kind == types.KindEnum {
			var instArgs []types.GenericArg
			var ctxGens []types.GenericParam
			if b != nil {
				ctxGens = b.Generics
				instArgs = s.instArgsInChain(b, chain, p)
			}
			return s.hitVariantOfItem(qx, it.ID, id.Name, id.Span(), instArgs, ctxGens)
		}
	}
	return SymbolHit{}, false
}

func (s *Session) hitNamePattern(qx *queryIndex, m *modNode, fi *resolve.FileInfo, b *checker.Body, unitID types.ItemID, np *ast.NamePattern, id *ast.Ident) (SymbolHit, bool) {
	if h, ok := s.hitLocalBinding(m, b, unitID, id.ID(), np.ID(), id.Span()); ok {
		return h, true
	}
	r := s.refOf(fi, np.ID())
	if r.Kind == resolve.RefNone {
		r = s.refOf(fi, id.ID())
	}
	var ctxGens []types.GenericParam
	if b != nil {
		ctxGens = b.Generics
	}
	return s.hitRef(qx, m, fi, b, unitID, r, id.Span(), nil, ctxGens)
}

func (s *Session) hitLabelDecl(fs *ast.ForStmt, id *ast.Ident) SymbolHit {
	name := s.w.in.Str(id.Name)
	return SymbolHit{
		Kind:      SymLabel,
		ItemKind:  "label",
		Name:      name,
		Span:      id.Span(),
		DeclPos:   s.pos(id.Span().Start, id.Span().File),
		DeclEnd:   s.pos(id.Span().End, id.Span().File),
		SigText:   "(label) " + name,
		DocLines:  []string{"Loop label: `break " + name + "` and `continue " + name + "` target this loop."},
		IsLocal:   true,
		labelNode: fs.ID(),
	}
}

func (s *Session) hitLabelRef(fi *resolve.FileInfo, stmtID ast.NodeID, id *ast.Ident) (SymbolHit, bool) {
	r := s.refOf(fi, stmtID)
	if r.Kind != resolve.RefLabel {
		return SymbolHit{}, false
	}
	nodes := s.memo().nodesOf(fi.File)
	if int(r.A) >= len(nodes) {
		return SymbolHit{}, false
	}
	if fs, ok := nodes[r.A].(*ast.ForStmt); ok && fs.Label != nil {
		h := s.hitLabelDecl(fs, fs.Label)
		h.Span = id.Span()
		return h, true
	}
	return SymbolHit{}, false
}

func (s *Session) hitGeneralIdent(qx *queryIndex, m *modNode, fi *resolve.FileInfo, b *checker.Body, unitID types.ItemID, chain []ast.Node, id *ast.Ident) (SymbolHit, bool) {
	r := s.refOf(fi, id.ID())
	var instArgs []types.GenericArg
	var ctxGens []types.GenericParam
	if b != nil {
		ctxGens = b.Generics
		if len(chain) > 0 {
			instArgs = s.instArgsInChain(b, chain, id)
		}
	}
	if r.Kind != resolve.RefNone && r.Kind != resolve.RefPoison {
		if h, ok := s.hitRef(qx, m, fi, b, unitID, r, id.Span(), instArgs, ctxGens); ok {
			// If this is a universe builtin call (e.g. Zero[T](), Cast[i32](x)), enrich with call result type!
			if h.Kind == SymBuiltin && b != nil && len(chain) >= 2 {
				s.enrichBuiltinCall(&h, b, chain, id)
			}
			return h, true
		}
	}
	// Check if node has a direct check.Use (e.g. invariant bare field or builtin).
	if b != nil {
		t, u, lid := s.bodyLookup(b, id.ID())
		if lid != 0 {
			return s.hitCheckedLocal(m, b, unitID, lid, id.Span())
		}
		if u.Kind == checker.UseLocal && u.Local != 0 {
			return s.hitCheckedLocal(m, b, unitID, u.Local, id.Span())
		}
		if u.Kind == checker.UseBuiltin {
			return s.hitBuiltinUse(checker.Builtin(u.Index), id.Span(), types.NoType, t, b.Generics), true
		}
	}
	return SymbolHit{}, false
}

func (s *Session) hitRef(qx *queryIndex, m *modNode, fi *resolve.FileInfo, b *checker.Body, unitID types.ItemID, r resolve.Ref, sp source.Span, instArgs []types.GenericArg, ctxGens []types.GenericParam) (SymbolHit, bool) {
	switch r.Kind {
	case resolve.RefLocal, resolve.RefParam:
		targetItem := types.ItemID(r.B)
		if targetItem == types.NoItem {
			targetItem = unitID
		}
		tb := b
		if tb == nil || tb.Item != targetItem {
			tb = s.body(m, targetItem)
		}
		if tb != nil && int(r.A) < len(tb.Locals) && r.A != 0 {
			return s.hitCheckedLocal(m, tb, targetItem, checker.LocalID(r.A), sp)
		}
		return s.hitResolvedLocal(m, targetItem, resolve.LocalID(r.A), sp)

	case resolve.RefCapture:
		litItem := types.ItemID(r.B)
		if declItem, lid, ok := s.chaseCapture(m, litItem, r.A); ok {
			tb := s.body(m, declItem)
			if tb != nil && int(lid) < len(tb.Locals) && lid != 0 {
				return s.hitCheckedLocal(m, tb, declItem, checker.LocalID(lid), sp)
			}
			return s.hitResolvedLocal(m, declItem, lid, sp)
		}

	case resolve.RefItem:
		if r.A != 0 {
			return s.buildItemHit(qx, s.w.items.Get(types.ItemID(r.A)), sp, instArgs, types.NoType, ctxGens), true
		}

	case resolve.RefModule:
		modID := types.ModuleID(r.A)
		tm := s.w.items.Module(modID)
		h := SymbolHit{
			Kind:     SymModule,
			ItemKind: "module",
			Name:     lastSeg(tm.Path),
			Module:   tm.Path,
			SigText:  "import " + tm.Path,
			Span:     sp,
			modID:    modID,
		}
		s.fillModuleTarget(&h, modID)
		return h, true

	case resolve.RefTypeParam:
		return s.hitTypeParam(qx, types.ItemID(r.B), r.A, sp), true

	case resolve.RefPrim:
		return s.hitPrim(types.TypeID(r.A), sp), true

	case resolve.RefUniverse:
		return s.hitUniverse(source.Symbol(r.A), sp), true

	case resolve.RefSelfType:
		owner := s.w.items.Get(types.ItemID(r.B))
		if im, ok := owner.Decl.(*types.ImplDecl); ok {
			if ty := s.w.tab.Get(im.For); ty.Kind == types.KNamed {
				return s.buildItemHit(qx, s.w.items.Get(ty.Item), sp, ty.Args, types.NoType, im.Generics), true
			}
		}
		return s.buildItemHit(qx, owner, sp, nil, types.NoType, nil), true

	case resolve.RefResult:
		fn := s.w.items.Get(types.ItemID(r.B))
		if fd, ok := fn.Decl.(*types.FuncDecl); ok {
			tstr := s.w.tab.TypeString(fd.Sig.Result, fd.Sig.Generics)
			h := SymbolHit{
				Kind:     SymLocal,
				ItemKind: "local",
				Name:     "result",
				Span:     sp,
				TypeText: tstr,
				SigText:  "(result) result: " + tstr,
			}
			s.fillTypeFacts(&h, s.w.sem5.chk.NewEnv(fd.Sig.Generics), fd.Sig.Generics, fd.Sig.Result)
			return h, true
		}

	case resolve.RefField:
		it := s.w.items.Get(types.ItemID(r.B))
		if sd, ok := it.Decl.(*types.StructDecl); ok && int(r.A) < len(sd.Fields) {
			return s.hitFieldOfItem(qx, it.ID, -1, sd.Fields[r.A].Name, sp, nil, sd.Generics)
		}

	case resolve.RefLabel:
		nodes := s.memo().nodesOf(fi.File)
		if int(r.A) < len(nodes) {
			if fs, ok := nodes[r.A].(*ast.ForStmt); ok && fs.Label != nil {
				h := s.hitLabelDecl(fs, fs.Label)
				h.Span = sp
				return h, true
			}
		}
	}
	return SymbolHit{}, false
}

func (s *Session) hitLocalBinding(m *modNode, b *checker.Body, unitID types.ItemID, idNode, parentNode ast.NodeID, sp source.Span) (SymbolHit, bool) {
	if b != nil {
		_, _, lid := s.bodyLookup(b, idNode)
		if lid == 0 && parentNode != 0 {
			_, _, lid = s.bodyLookup(b, parentNode)
		}
		if lid != 0 && int(lid) < len(b.Locals) {
			return s.hitCheckedLocal(m, b, unitID, lid, sp)
		}
		// Match by Decl span as fallback (e.g., parameter nodes).
		for i := 1; i < len(b.Locals); i++ {
			if b.Locals[i].Span == sp || b.Locals[i].Node == idNode || (parentNode != 0 && b.Locals[i].Node == parentNode) {
				return s.hitCheckedLocal(m, b, unitID, checker.LocalID(i), sp)
			}
		}
	}
	return SymbolHit{}, false
}

func (s *Session) hitCheckedLocal(m *modNode, b *checker.Body, unitID types.ItemID, lid checker.LocalID, sp source.Span) (SymbolHit, bool) {
	if b == nil || int(lid) >= len(b.Locals) || lid == 0 {
		return SymbolHit{}, false
	}
	loc := b.Locals[lid]
	name := s.w.in.Str(loc.Name)
	isParam := loc.Param != types.NoParam
	isConst := false
	declSpan := loc.Span
	if ii := s.resolveItemInfo(m, unitID); ii != nil && ii.Body != nil && int(lid) < len(ii.Body.Locals) {
		rl := ii.Body.Locals[lid]
		isConst = rl.Const
		if rl.Kind == resolve.LocalParam || rl.Kind == resolve.LocalSelf {
			isParam = true
		}
		// Prefer the exact declaring Ident span (e.g. `x` rather than full `x: int`).
		if rl.Decl != ast.NoNode && m != nil && m.info != nil && ii.File >= 0 && ii.File < len(m.info.Files) {
			if fi := m.info.Files[ii.File]; fi != nil && fi.File != nil {
				nodes := s.memo().nodesOf(fi.File)
				if int(rl.Decl) < len(nodes) && nodes[rl.Decl] != nil {
					declSpan = nodes[rl.Decl].Span()
				}
			}
		}
	}
	kind := SymLocal
	ik := "local"
	prefix := "(local) "
	if isParam {
		kind = SymParam
		ik = "param"
		prefix = "(param) "
	}
	if isConst {
		prefix += "const "
	}
	tstr := ""
	if loc.Type != types.NoType && loc.Type != types.Poison {
		tstr = s.w.tab.TypeString(loc.Type, b.Generics)
	}
	if declSpan.File == source.NoFile {
		declSpan = sp
	}
	// If declSpan still covers a full parameter `x: int`, trim to the name identifier.
	if isParam && name != "" && declSpan.End-declSpan.Start > uint32(len(name)) {
		if sf := s.w.sm.File(declSpan.File); sf != nil && int(declSpan.End) <= len(sf.Text) {
			seg := sf.Text[declSpan.Start:declSpan.End]
			if idx := strings.Index(seg, name); idx >= 0 {
				declSpan.Start += uint32(idx)
				declSpan.End = declSpan.Start + uint32(len(name))
			}
		}
	}
	h := SymbolHit{
		Kind:     kind,
		ItemKind: ik,
		Name:     name,
		Span:     sp,
		DeclPos:  s.pos(declSpan.Start, declSpan.File),
		DeclEnd:  s.pos(declSpan.End, declSpan.File),
		TypeText: tstr,
		SigText:  prefix + name,
		IsVar:    loc.Var,
		IsConst:  isConst,
		IsLocal:  true,
		localID:  resolve.LocalID(lid),
		unitItem: unitID,
	}
	if tstr != "" {
		h.SigText += ": " + tstr
		s.fillTypeFacts(&h, s.w.sem5.chk.NewEnv(b.Generics), b.Generics, loc.Type)
	}
	// Attach lifetime/loan summary from LifetimeReports if available.
	h.LifetimeNote = s.localLifetimeNote(m, unitID, name, declSpan)
	return h, true
}

func (s *Session) localLifetimeNote(m *modNode, unitID types.ItemID, name string, declSpan source.Span) string {
	if m == nil || m.std || unitID == types.NoItem || declSpan.File == source.NoFile {
		return ""
	}
	f := s.w.sm.File(declSpan.File)
	if f == nil {
		return ""
	}
	qx := s.index()
	if qx == nil {
		return ""
	}
	it := s.w.items.Get(unitID)
	if it.Kind != types.KindFunc {
		return ""
	}
	rep, _ := qx.lifetimeReport(qEntry{id: unitID, name: qx.displayName(it), mod: m.path, module: m}, "")
	if rep == nil {
		return ""
	}
	var notes []string
	for _, l := range rep.Locals {
		if l.Name == name && l.Acquired.Start == declSpan.Start {
			if l.Ownership != "" {
				notes = append(notes, "ownership: "+l.Ownership)
			}
			if l.Resource != "" {
				notes = append(notes, "resource: "+l.Resource)
			}
			break
		}
	}
	for _, loan := range rep.Loans {
		if loan.Name == name && loan.Place != "" {
			notes = append(notes, "holds "+loan.Kind+" loan from `"+loan.Place+"`")
			break
		}
	}
	return strings.Join(notes, "; ")
}

func (s *Session) hitResolvedLocal(m *modNode, unitID types.ItemID, lid resolve.LocalID, sp source.Span) (SymbolHit, bool) {
	ii := s.resolveItemInfo(m, unitID)
	if ii == nil || ii.Body == nil || int(lid) >= len(ii.Body.Locals) || lid == 0 {
		return SymbolHit{}, false
	}
	rl := ii.Body.Locals[lid]
	name := s.w.in.Str(rl.Name)
	kind := SymLocal
	ik := "local"
	prefix := "(local) "
	if rl.Kind == resolve.LocalParam || rl.Kind == resolve.LocalSelf {
		kind, ik, prefix = SymParam, "param", "(param) "
	}
	if rl.Var {
		prefix += "var "
	}
	declSpan := sp
	if rl.Decl != 0 && ii.File < len(m.info.Files) {
		nodes := s.memo().nodesOf(m.info.Files[ii.File].File)
		if int(rl.Decl) < len(nodes) && nodes[rl.Decl] != nil {
			declSpan = nodes[rl.Decl].Span()
		}
	}
	return SymbolHit{
		Kind:     kind,
		ItemKind: ik,
		Name:     name,
		Span:     sp,
		DeclPos:  s.pos(declSpan.Start, declSpan.File),
		DeclEnd:  s.pos(declSpan.End, declSpan.File),
		SigText:  prefix + name,
		IsVar:    rl.Var,
		IsConst:  rl.Const,
		IsLocal:  true,
		localID:  lid,
		unitItem: unitID,
	}, true
}

func (s *Session) resolveItemInfo(m *modNode, id types.ItemID) *resolve.ItemInfo {
	if m == nil || m.info == nil || id == types.NoItem {
		return nil
	}
	for _, ii := range m.info.Items {
		if ii.Item == id {
			return ii
		}
	}
	return nil
}

func (s *Session) chaseCapture(m *modNode, litItem types.ItemID, capIdx uint32) (types.ItemID, resolve.LocalID, bool) {
	curItem := litItem
	idx := capIdx
	for depth := 0; depth < 32; depth++ {
		ii := s.resolveItemInfo(m, curItem)
		if ii == nil || int(idx) >= len(ii.Captures) {
			return types.NoItem, 0, false
		}
		of := ii.Captures[idx].Of
		switch of.Kind {
		case resolve.RefLocal, resolve.RefParam:
			return types.ItemID(of.B), resolve.LocalID(of.A), true
		case resolve.RefCapture:
			curItem = types.ItemID(of.B)
			idx = of.A
		default:
			return types.NoItem, 0, false
		}
	}
	return types.NoItem, 0, false
}

func (s *Session) hitFieldOfItem(qx *queryIndex, itemID types.ItemID, varIdx int, fieldSym source.Symbol, sp source.Span, instArgs []types.GenericArg, ctxGens []types.GenericParam) (SymbolHit, bool) {
	it := s.w.items.Get(itemID)
	var fields []types.FieldDecl
	var gens []types.GenericParam
	owner := s.w.in.Str(it.Name)
	switch d := it.Decl.(type) {
	case *types.StructDecl:
		fields, gens = d.Fields, d.Generics
	case *types.ErrorDecl:
		fields = d.Fields
	case *types.EnumDecl:
		gens = d.Generics
		if varIdx >= 0 && varIdx < len(d.Variants) {
			fields = d.Variants[varIdx].Fields
			owner += "." + s.w.in.Str(d.Variants[varIdx].Name)
		}
	default:
		return SymbolHit{}, false
	}
	idx := -1
	for i, f := range fields {
		if f.Name == fieldSym {
			idx = i
			break
		}
	}
	if idx < 0 {
		return SymbolHit{}, false
	}
	fd := fields[idx]
	ft := fd.Type
	dispGens := gens
	if len(instArgs) > 0 {
		ft = s.substType(ft, instArgs, types.NoType)
		dispGens = ctxGens
	}
	tstr := s.w.tab.TypeString(ft, dispGens)
	name := s.w.in.Str(fd.Name)
	ownerType := owner
	if len(instArgs) > 0 && (it.Kind == types.KindStruct || it.Kind == types.KindEnum) {
		ownerType = s.w.tab.TypeString(s.w.tab.Named(it.ID, instArgs), ctxGens)
		if varIdx >= 0 {
			ed := it.Decl.(*types.EnumDecl)
			ownerType += "." + s.w.in.Str(ed.Variants[varIdx].Name)
		}
	}
	mod := ""
	if tm := s.w.items.Module(it.Module); tm != nil {
		mod = qx.modPath(tm.Path)
	}
	h := SymbolHit{
		Kind:            SymField,
		ItemKind:        "field",
		Name:            name,
		Owner:           owner,
		OwnerType:       ownerType,
		Span:            sp,
		DeclPos:         s.pos(fd.Span.Start, fd.Span.File),
		DeclEnd:         s.pos(fd.Span.End, fd.Span.File),
		TypeText:        tstr,
		SigText:         "(field) " + name + ": " + tstr,
		DocLines:        s.extractDocLines(fd.Span, s.isStdItem(it)),
		Module:          mod,
		IsExported:      fd.Exported,
		itemID:          itemID,
		memberIdx:       uint32(idx),
		variantIdxPlus1: uint32(varIdx + 1),
	}
	s.fillTypeFacts(&h, s.w.sem5.chk.NewEnv(dispGens), dispGens, ft)
	return h, true
}

func (s *Session) hitVariantOfItem(qx *queryIndex, itemID types.ItemID, varSym source.Symbol, sp source.Span, instArgs []types.GenericArg, ctxGens []types.GenericParam) (SymbolHit, bool) {
	it := s.w.items.Get(itemID)
	ed, ok := it.Decl.(*types.EnumDecl)
	if !ok {
		return SymbolHit{}, false
	}
	idx := -1
	for i, v := range ed.Variants {
		if v.Name == varSym {
			idx = i
			break
		}
	}
	if idx < 0 {
		return SymbolHit{}, false
	}
	v := ed.Variants[idx]
	vname := s.w.in.Str(v.Name)
	owner := s.w.in.Str(it.Name)
	dispGens := ed.Generics
	ownerType := owner
	if len(instArgs) > 0 {
		dispGens = ctxGens
		ownerType = s.w.tab.TypeString(s.w.tab.Named(it.ID, instArgs), ctxGens)
	}
	sig := vname
	if len(v.Fields) > 0 {
		var parts []string
		for _, f := range v.Fields {
			ft := f.Type
			if len(instArgs) > 0 {
				ft = s.substType(ft, instArgs, types.NoType)
			}
			parts = append(parts, s.w.in.Str(f.Name)+": "+s.w.tab.TypeString(ft, dispGens))
		}
		sig += "(" + strings.Join(parts, ", ") + ")"
	}
	mod := ""
	if tm := s.w.items.Module(it.Module); tm != nil {
		mod = qx.modPath(tm.Path)
	}
	h := SymbolHit{
		Kind:        SymVariant,
		ItemKind:    "variant",
		Name:        vname,
		Owner:       owner,
		OwnerType:   ownerType,
		Span:        sp,
		DeclPos:     s.pos(v.Span.Start, v.Span.File),
		DeclEnd:     s.pos(v.Span.End, v.Span.File),
		TypeDeclPos: s.pos(it.Span.Start, it.Span.File),
		TypeDeclEnd: s.pos(it.Span.End, it.Span.File),
		TypeText:    ownerType,
		SigText:     "(variant) " + ownerType + "." + sig,
		DocLines:    s.extractDocLines(v.Span, s.isStdItem(it)),
		Module:      mod,
		IsExported:  it.Exported,
		itemID:      itemID,
		memberIdx:   uint32(idx),
	}
	return h, true
}
