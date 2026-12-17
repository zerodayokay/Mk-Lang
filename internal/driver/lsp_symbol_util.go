// Why: Provides compiler-backed interface/impl navigation and shared type,
// substitution, zero-validity, and doc-extraction helpers across lsp_*.go.
//
// What: Session.ImplementationsAt plus type unwrapping, generic substitution,
// Zero-bound validation, error-set rendering, and /// doc extraction.
//
// How: Operates directly on types.Table, checker.Checker, and source.Map.

package driver

import (
	"cmp"
	"slices"
	"strings"

	checker "mk/internal/check"
	"mk/internal/source"
	"mk/internal/types"
)

// ImplementationsAt returns the compiler-exact implementations or interface
// targets for the symbol at (path, off):
//   - On an interface: all impl blocks for it (across package, deps, std).
//   - On an interface method (declaration or call site `s.Area()`): the method
//     in every impl of that interface.
//   - On an impl method: the interface method it implements.
//   - On an impl keyword: its interface declaration.
//   - On a concrete type (struct, enum, error): all impl blocks for that type.
func (s *Session) ImplementationsAt(path string, off uint32) ([]SymbolHit, bool) {
	hit, ok := s.SymbolAt(path, off)
	if !ok {
		return nil, false
	}
	qx := s.index()
	if qx == nil {
		return nil, false
	}
	var out []SymbolHit
	seen := map[source.Span]bool{}
	add := func(h SymbolHit) {
		sp := source.Span{}
		if h.DeclPos.IsValid() {
			if f, ok := s.fileAt(h.DeclPos.Path); ok {
				if o, ok := f.Offset(h.DeclPos.LineCol); ok {
					sp = source.Span{File: f.ID, Start: o}
				}
			}
		}
		if sp.File != source.NoFile && seen[sp] {
			return
		}
		if sp.File != source.NoFile {
			seen[sp] = true
		}
		out = append(out, h)
	}

	switch {
	case hit.ItemKind == "impl" && hit.itemID != types.NoItem:
		it := s.w.items.Get(hit.itemID)
		if im, ok := it.Decl.(*types.ImplDecl); ok && im.Bound.Kind == types.BoundInterface && im.Bound.Item != types.NoItem {
			iface := s.w.items.Get(im.Bound.Item)
			add(s.buildItemHit(qx, iface, iface.Span, nil, types.NoType, nil))
		}

	case hit.Kind == SymImplMethod && hit.itemID != types.NoItem:
		// Impl method -> interface method declaration.
		it := s.w.items.Get(hit.itemID)
		if it.Owner != types.NoItem {
			if im, ok := s.w.items.Get(it.Owner).Decl.(*types.ImplDecl); ok && im.Bound.Kind == types.BoundInterface && im.Bound.Item != types.NoItem {
				iface := s.w.items.Get(im.Bound.Item)
				if id, ok := iface.Decl.(*types.InterfaceDecl); ok {
					for i := range id.Methods {
						if id.Methods[i].Name == it.Name {
							add(s.buildIfaceMethodHit(qx, iface, uint32(i), id.Methods[i].Span, nil, types.NoType, id.Generics))
						}
					}
				}
			}
		}

	case hit.Kind == SymMethod && hit.itemID != types.NoItem && s.w.items.Get(hit.itemID).Kind == types.KindInterface:
		// Interface method (declaration or UseIfaceMethod call site) -> all impl methods!
		iface := s.w.items.Get(hit.itemID)
		id, ok := iface.Decl.(*types.InterfaceDecl)
		if !ok || int(hit.memberIdx) >= len(id.Methods) {
			return nil, false
		}
		wantName := id.Methods[hit.memberIdx].Name
		for _, m := range s.allMods() {
			if m.mod == nil {
				continue
			}
			for _, iid := range m.mod.Items {
				it := s.w.items.Get(iid)
				im, ok := it.Decl.(*types.ImplDecl)
				if !ok || im.Bound.Kind != types.BoundInterface || im.Bound.Item != iface.ID {
					continue
				}
				for _, mid := range im.Methods {
					mit := s.w.items.Get(mid)
					if mit.Name == wantName && mit.Span.File != source.NoFile {
						add(s.buildItemHit(qx, mit, mit.Span, nil, types.NoType, nil))
					}
				}
			}
		}

	case hit.itemID != types.NoItem:
		it := s.w.items.Get(hit.itemID)
		switch it.Kind {
		case types.KindInterface:
			for _, m := range s.allMods() {
				if m.mod == nil {
					continue
				}
				for _, iid := range m.mod.Items {
					cand := s.w.items.Get(iid)
					im, ok := cand.Decl.(*types.ImplDecl)
					if !ok || im.Bound.Kind != types.BoundInterface || im.Bound.Item != it.ID {
						continue
					}
					if cand.Span.File == source.NoFile {
						continue
					}
					add(SymbolHit{
						Kind:     SymItem,
						ItemKind: "impl",
						Name:     "impl",
						DeclPos:  s.pos(cand.Span.Start, cand.Span.File),
						DeclEnd:  s.pos(cand.Span.End, cand.Span.File),
						SigText:  "impl " + qx.boundString(im.Bound, im.Generics) + " for " + s.w.tab.TypeString(im.For, im.Generics),
						itemID:   cand.ID,
					})
				}
			}
		case types.KindStruct, types.KindEnum, types.KindError:
			for _, m := range s.allMods() {
				if m.mod == nil {
					continue
				}
				for _, iid := range m.mod.Items {
					cand := s.w.items.Get(iid)
					im, ok := cand.Decl.(*types.ImplDecl)
					if !ok || im.For == types.NoType || cand.Span.File == source.NoFile {
						continue
					}
					if !s.implTargetsItem(im.For, it.ID) {
						continue
					}
					add(SymbolHit{
						Kind:     SymItem,
						ItemKind: "impl",
						Name:     "impl",
						DeclPos:  s.pos(cand.Span.Start, cand.Span.File),
						DeclEnd:  s.pos(cand.Span.End, cand.Span.File),
						SigText:  "impl " + qx.boundString(im.Bound, im.Generics) + " for " + s.w.tab.TypeString(im.For, im.Generics),
						itemID:   cand.ID,
					})
				}
			}
		}
	}

	if len(out) == 0 {
		return nil, false
	}
	slices.SortFunc(out, func(a, b SymbolHit) int {
		return cmp.Or(strings.Compare(a.DeclPos.Path, b.DeclPos.Path), cmp.Compare(a.DeclPos.Line, b.DeclPos.Line), cmp.Compare(a.DeclPos.Col, b.DeclPos.Col))
	})
	return out, true
}

func (s *Session) implTargetsItem(t types.TypeID, item types.ItemID) bool {
	ty := s.w.tab.Get(t)
	switch ty.Kind {
	case types.KNamed:
		return ty.Item == item
	case types.KErrorSet:
		return singleError(s.w.tab, ty.Errors) == item
	}
	return false
}

// --- Shared helpers for substitution, facts, zero-validity, and docs ---

func itemGenerics(it *types.Item) []types.GenericParam {
	if it == nil {
		return nil
	}
	switch d := it.Decl.(type) {
	case *types.StructDecl:
		return d.Generics
	case *types.EnumDecl:
		return d.Generics
	case *types.InterfaceDecl:
		return d.Generics
	case *types.AliasDecl:
		return d.Generics
	case *types.FuncDecl:
		return d.Sig.Generics
	case *types.ImplDecl:
		return d.Generics
	}
	return nil
}

func (s *Session) derefType(t types.TypeID) types.TypeID {
	for i := 0; i < 8 && t != types.NoType && t != types.Poison; i++ {
		k := s.w.tab.Kind(t)
		if k != types.KRef && k != types.KMut {
			break
		}
		t = s.w.tab.Get(t).Elem
	}
	return t
}

func (s *Session) unwrapNamedType(t types.TypeID) (types.ItemID, []types.GenericArg, bool) {
	for i := 0; i < 16 && t != types.NoType && t != types.Poison; i++ {
		ty := s.w.tab.Get(t)
		switch ty.Kind {
		case types.KRef, types.KMut, types.KSlice, types.KMutSlice, types.KRawPtr, types.KArray, types.KOptional, types.KErrorUnion:
			t = ty.Elem
			continue
		case types.KNamed:
			return ty.Item, ty.Args, true
		case types.KErrorSet:
			if eid := singleError(s.w.tab, ty.Errors); eid != types.NoItem {
				return eid, nil, true
			}
			return types.NoItem, nil, false
		default:
			return types.NoItem, nil, false
		}
	}
	return types.NoItem, nil, false
}

func (s *Session) fillTypeDecl(h *SymbolHit, t types.TypeID) {
	s.fillTypeDeclWithGens(h, t, nil)
}

func (s *Session) fillTypeDeclWithGens(h *SymbolHit, t types.TypeID, gens []types.GenericParam) {
	if t == types.NoType || t == types.Poison {
		return
	}
	// Unwrap reference/slice/optional/error-union wrappers to inspect inner param or named type.
	u := t
	for i := 0; i < 16 && u != types.NoType && u != types.Poison; i++ {
		ty := s.w.tab.Get(u)
		switch ty.Kind {
		case types.KRef, types.KMut, types.KSlice, types.KMutSlice, types.KRawPtr, types.KArray, types.KOptional, types.KErrorUnion:
			u = ty.Elem
			continue
		case types.KParam:
			if int(ty.Index) < len(gens) && gens[ty.Index].Span.File != source.NoFile {
				h.TypeDeclPos, h.TypeDeclEnd = s.spanPos(gens[ty.Index].Span)
			}
			return
		}
		break
	}
	if item, _, ok := s.unwrapNamedType(t); ok {
		it := s.w.items.Get(item)
		if it.Span.File != source.NoFile {
			h.TypeDeclPos, h.TypeDeclEnd = s.spanPos(it.Span)
		}
	}
}

func (s *Session) fillTypeFacts(h *SymbolHit, env *checker.Env, gens []types.GenericParam, t types.TypeID) {
	if t == types.NoType || t == types.Poison {
		return
	}
	s.fillTypeDeclWithGens(h, t, gens)
	var f types.Facts
	if ie := source.Guard("lsp facts", source.Span{}, func() {
		f = s.w.sem5.chk.FactsIn(env, t)
	}); ie != nil {
		return
	}
	h.KindFact = f.Kind.String()
	h.Send = f.Send
	h.Share = f.Share
	h.Freeze = f.Freeze
	h.ZeroValid = s.isZeroValid(env, gens, t, map[types.TypeID]bool{})
	if len(h.KindWhy) == 0 && (f.Kind == types.Unique || f.Kind == types.Linear) {
		if qx := s.index(); qx != nil && s.w.tab.Kind(t) == types.KNamed {
			it := s.w.items.Get(s.w.tab.Get(t).Item)
			e := qEntry{id: it.ID, name: qx.displayName(it)}
			if ks := qx.shape(e, true); len(ks) > 1 {
				h.KindWhy = ks[1:]
			}
		}
	}
	parts := []string{h.KindFact}
	if h.ZeroValid {
		parts = append(parts, "Zero")
	}
	if h.Send {
		parts = append(parts, "Send")
	}
	if h.Share {
		parts = append(parts, "Share")
	}
	if h.Freeze {
		parts = append(parts, "Freeze")
	}
	h.Facts = strings.Join(parts, ", ")
}

func (s *Session) isZeroValid(env *checker.Env, gens []types.GenericParam, t types.TypeID, seen map[types.TypeID]bool) bool {
	if t == types.NoType || t == types.Poison {
		return false
	}
	tab := s.w.tab
	ty := tab.Get(t)
	switch ty.Kind {
	case types.KInt, types.KIntPtr, types.KFloat, types.KBool, types.KChar, types.KVoid, types.KRawPtr:
		return true
	case types.KParam:
		if int(ty.Index) < len(gens) {
			for _, b := range gens[ty.Index].Bounds {
				if b.Kind == types.BoundZero {
					return true
				}
			}
		}
		return false
	case types.KNever, types.KStr, types.KRef, types.KMut, types.KSlice, types.KMutSlice, types.KFn,
		types.KErrorSet, types.KSelf, types.KInfer, types.KNone:
		return false
	}
	if seen[t] {
		return true
	}
	seen[t] = true
	known := &s.w.sem5.known
	if ty.Kind == types.KNamed && known.Io != types.NoItem && ty.Item == known.Io {
		return false
	}
	var facts types.Facts
	if ie := source.Guard("lsp zerovalid", source.Span{}, func() {
		facts = s.w.sem5.chk.FactsIn(env, t)
	}); ie != nil {
		return false
	}
	if ty.Kind == types.KOptional {
		var ef types.Facts
		if ie := source.Guard("lsp zerovalid elem", source.Span{}, func() {
			ef = s.w.sem5.chk.FactsIn(env, ty.Elem)
		}); ie != nil {
			return false
		}
		return ef.Kind != types.Linear
	}
	if facts.Kind != types.Plain {
		if facts.Kind == types.Linear || !s.zeroIdentity(ty) {
			return false
		}
	}
	switch ty.Kind {
	case types.KArray, types.KErrorUnion:
		return s.isZeroValid(env, gens, ty.Elem, seen)
	case types.KRecord:
		for _, f := range ty.Fields {
			if !s.isZeroValid(env, gens, f.Type, seen) {
				return false
			}
		}
		return true
	case types.KNamed:
		switch d := s.w.items.Get(ty.Item).Decl.(type) {
		case *types.StructDecl:
			if len(d.Invariants) > 0 {
				return false
			}
			for _, f := range d.Fields {
				if !s.isZeroValid(env, gens, s.substType(f.Type, ty.Args, types.NoType), seen) {
					return false
				}
			}
			return true
		case *types.EnumDecl:
			if d.Tag == types.NoType && len(d.Variants) == 2 {
				v0, v1 := len(d.Variants[0].Fields), len(d.Variants[1].Fields)
				carryIdx := -1
				if v0 == 0 && v1 == 1 {
					carryIdx = 1
				} else if v0 == 1 && v1 == 0 {
					carryIdx = 0
				}
				if carryIdx >= 0 {
					ft := s.substType(d.Variants[carryIdx].Fields[0].Type, ty.Args, types.NoType)
					if types.NicheOptional(tab.Kind(ft)) {
						return true
					}
				}
			}
			for _, v := range d.Variants {
				if v.Discr != 0 {
					continue
				}
				for _, f := range v.Fields {
					if !s.isZeroValid(env, gens, s.substType(f.Type, ty.Args, types.NoType), seen) {
						return false
					}
				}
				return true
			}
			return false
		}
	}
	return false
}

func (s *Session) zeroIdentity(ty *types.Type) bool {
	switch ty.Kind {
	case types.KArray, types.KRecord, types.KErrorUnion:
		return true
	case types.KNamed:
	default:
		return false
	}
	k := &s.w.sem5.known
	switch ty.Item {
	case types.NoItem, k.Mutex, k.Chan, k.SpinCore, k.Alloc:
		return false
	case k.Atomic, k.Cell:
		return true
	}
	it := s.w.items.Get(ty.Item)
	switch d := it.Decl.(type) {
	case *types.StructDecl:
		return !d.View
	case *types.EnumDecl:
		return true
	}
	return false
}

func (s *Session) substType(t types.TypeID, args []types.GenericArg, self types.TypeID) types.TypeID {
	if t == types.NoType || t == types.Poison || (len(args) == 0 && (self == types.NoType || self == types.Poison)) {
		return t
	}
	tab := s.w.tab
	ty := tab.Get(t)
	switch ty.Kind {
	case types.KParam:
		if int(ty.Index) < len(args) && !args[ty.Index].IsConst {
			return args[ty.Index].Type
		}
		return t
	case types.KSelf:
		if self != types.NoType && self != types.Poison {
			return self
		}
		return t
	case types.KRef:
		return tab.Ref(s.substType(ty.Elem, args, self))
	case types.KMut:
		return tab.Mut(s.substType(ty.Elem, args, self))
	case types.KSlice:
		return tab.Slice(s.substType(ty.Elem, args, self))
	case types.KMutSlice:
		return tab.MutSlice(s.substType(ty.Elem, args, self))
	case types.KRawPtr:
		return tab.RawPtr(s.substType(ty.Elem, args, self))
	case types.KOptional:
		return tab.Optional(s.substType(ty.Elem, args, self))
	case types.KArray:
		return tab.Array(s.substConstArg(ty.Len, args, self), s.substType(ty.Elem, args, self))
	case types.KErrorUnion:
		es := s.substErrors(ty.Errors, args)
		if es == types.EmptyErrors {
			return types.Poison
		}
		return tab.ErrorUnion(es, s.substType(ty.Elem, args, self))
	case types.KErrorSet:
		es := s.substErrors(ty.Errors, args)
		if es == types.EmptyErrors {
			return types.Poison
		}
		return tab.ErrorSetType(es)
	case types.KRecord:
		fs := make([]types.RecordField, len(ty.Fields))
		for i, f := range ty.Fields {
			fs[i] = types.RecordField{Name: f.Name, Type: s.substType(f.Type, args, self)}
		}
		return tab.Record(fs)
	case types.KNamed:
		as := make([]types.GenericArg, len(ty.Args))
		for i, a := range ty.Args {
			if a.IsConst {
				as[i] = types.ConstGenericArg(s.substConstArg(a.Const, args, self))
			} else {
				as[i] = types.TypeArg(s.substType(a.Type, args, self))
			}
		}
		return tab.Named(ty.Item, as)
	case types.KFn:
		fn := *ty.Fn
		fn.Params = make([]types.FnParam, len(ty.Fn.Params))
		for i, p := range ty.Fn.Params {
			fn.Params[i] = types.FnParam{Type: s.substType(p.Type, args, self), Into: p.Into}
		}
		fn.Result = s.substType(ty.Fn.Result, args, self)
		fn.Errors = s.substErrors(ty.Fn.Errors, args)
		return tab.Fn(fn)
	}
	return t
}

func (s *Session) substConstArg(a types.ConstArg, args []types.GenericArg, self types.TypeID) types.ConstArg {
	switch a.Kind {
	case types.CAParam:
		if int(a.Param) < len(args) && args[a.Param].IsConst {
			return args[a.Param].Const
		}
	case types.CASizeOf:
		return types.ConstArg{Kind: types.CASizeOf, Type: s.substType(a.Type, args, self)}
	}
	return a
}

func (s *Session) substErrors(es types.ErrorSetID, args []types.GenericArg) types.ErrorSetID {
	if es == types.EmptyErrors || len(args) == 0 {
		return es
	}
	tab := s.w.tab
	ms := tab.Members(es)
	changed := false
	for _, m := range ms {
		if m.IsParam && int(m.Param) < len(args) {
			changed = true
			break
		}
	}
	if !changed {
		return es
	}
	var out []types.ErrorMember
	for _, m := range ms {
		if !m.IsParam || int(m.Param) >= len(args) {
			out = append(out, m)
			continue
		}
		a := args[m.Param]
		if a.IsConst || a.Type == types.Poison || a.Type == types.NoType {
			continue
		}
		if ty := tab.Get(a.Type); ty.Kind == types.KErrorSet {
			out = append(out, tab.Members(ty.Errors)...)
		} else if ty.Kind == types.KParam {
			out = append(out, types.ErrorMember{IsParam: true, Param: ty.Index})
		}
	}
	if len(out) == 0 {
		return types.EmptyErrors
	}
	return tab.ErrorSet(out)
}

func (s *Session) substSigLine(display string, sig *types.Signature, args []types.GenericArg, self types.TypeID, ctxGens []types.GenericParam) string {
	qx := s.index()
	tab := s.w.tab
	dispGens := sig.Generics
	if len(args) > 0 || (self != types.NoType && self != types.Poison) {
		dispGens = ctxGens
	}
	var b strings.Builder
	if sig.Exported {
		b.WriteString("export ")
	}
	if sig.Extern {
		b.WriteString("extern ")
	}
	b.WriteString(sig.Effects.Prefix())
	b.WriteString(display)
	// Show remaining uninstantiated own generics only when not instantiated.
	if len(args) < len(sig.Generics) {
		ownStart := len(sig.Generics) - int(sig.OwnGenerics)
		if ownStart < len(args) {
			ownStart = len(args)
		}
		if ownStart < len(sig.Generics) {
			b.WriteString(qx.genericsString(sig.Generics[ownStart:], sig.Generics))
		}
	}
	b.WriteByte('(')
	for i, p := range sig.Params {
		if i > 0 {
			b.WriteString(", ")
		}
		if i == 0 && sig.Receiver != types.NoReceiver {
			b.WriteString([...]string{"", "self", "&self", "mut self"}[min(int(sig.Receiver), 3)])
		} else {
			if p.Const {
				b.WriteString("const ")
			}
			if p.Var {
				b.WriteString("var ")
			}
			pt := s.substType(p.Type, args, self)
			b.WriteString(s.w.in.Str(p.Name) + ": " + tab.TypeString(pt, dispGens))
		}
		if targets := qx.intoNames(sig, p); len(targets) > 0 {
			b.WriteString(" into " + strings.Join(targets, ", "))
		}
	}
	if sig.Variadic {
		b.WriteString(", ...")
	}
	b.WriteByte(')')
	resT := s.substType(sig.Result, args, self)
	resE := s.substErrors(sig.Errors, args)
	if r := tab.ResultString(resT, resE, dispGens); r != "" {
		b.WriteString(": " + r)
	}
	if f := qx.flowClauses(sig); f != "" {
		b.WriteString(" " + f)
	}
	for _, v := range sig.Validity {
		if v.Invalidates {
			b.WriteString(" invalidates ")
		} else {
			b.WriteString(" valid_until ")
		}
		b.WriteString(qx.paramName(sig, v.Param) + "." + v.Event)
	}
	return b.String()
}

func (s *Session) errorSetLines(qx *queryIndex, es types.ErrorSetID, ctxGens, sigGens []types.GenericParam) []string {
	var out []string
	for _, m := range s.w.tab.Members(es) {
		if m.IsParam {
			gs := ctxGens
			if int(m.Param) >= len(gs) {
				gs = sigGens
			}
			if int(m.Param) < len(gs) {
				out = append(out, s.w.in.Str(gs[m.Param].Name)+" (generic error set)")
			}
			continue
		}
		it := s.w.items.Get(m.Item)
		l := s.w.in.Str(it.Name) + "  " + qx.modPath(s.w.items.Module(it.Module).Path)
		if d, ok := it.Decl.(*types.ErrorDecl); ok && len(d.Fields) > 0 {
			var fs []string
			for _, f := range d.Fields {
				fs = append(fs, qx.fieldLine(f, nil))
			}
			l += "  (" + strings.Join(fs, ", ") + ")"
		}
		out = append(out, l)
	}
	return out
}

func (s *Session) isStdItem(it *types.Item) bool {
	if it == nil || it.Module == types.NoModule {
		return false
	}
	m := s.w.items.Module(it.Module)
	return m != nil && m.Std
}

// extractDocLines extracts ALL contiguous `///` doc lines directly above sp
// without truncation, stripping the `///` prefix and one leading space. When
// allowPlain is true and no `///` lines exist (as in some std files), it falls
// back to contiguous `//` lines directly above sp.
func (s *Session) extractDocLines(sp source.Span, allowPlain bool) []string {
	if sp.File == source.NoFile {
		return nil
	}
	f := s.w.sm.File(sp.File)
	if f == nil {
		return nil
	}
	text := f.Contents()
	if int(sp.Start) > len(text) {
		return nil
	}
	start := strings.LastIndexByte(text[:sp.Start], '\n') + 1
	var docLines, plainLines []string
	for start > 0 {
		prev := strings.LastIndexByte(text[:start-1], '\n') + 1
		l := strings.TrimSpace(text[prev : start-1])
		if strings.HasPrefix(l, "///") && !strings.HasPrefix(l, "////") {
			body := strings.TrimPrefix(strings.TrimPrefix(l, "///"), " ")
			docLines = append(docLines, body)
			start = prev
			continue
		}
		if allowPlain && len(docLines) == 0 && strings.HasPrefix(l, "//") {
			body := strings.TrimPrefix(strings.TrimPrefix(l, "//"), " ")
			plainLines = append(plainLines, body)
			start = prev
			continue
		}
		break
	}
	out := docLines
	if len(out) == 0 {
		out = plainLines
	}
	slices.Reverse(out)
	return out
}

func extractHeaderComment(text string) []string {
	var out []string
	for _, l := range strings.Split(text, "\n") {
		t := strings.TrimSpace(l)
		if !strings.HasPrefix(t, "//") {
			break
		}
		t = strings.TrimPrefix(strings.TrimPrefix(t, "///"), "//")
		out = append(out, strings.TrimPrefix(t, " "))
	}
	return out
}
