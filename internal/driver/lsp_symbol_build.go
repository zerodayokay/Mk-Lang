// Why: Keeps compiler-backed SymbolHit builders modular and under the file-size cap.
//
// What: Item, interface-method, type-parameter, primitive, universe, and
// builtin SymbolHit constructors for Session.SymbolAt.
//
// How: Formats substituted generic signatures, contracts, flows, error sets,
// layout, members, and clean doc lines into AST-free SymbolHit DTOs.

package driver

import (
	"strings"

	"mk/internal/ast"
	checker "mk/internal/check"
	"mk/internal/source"
	"mk/internal/types"
)

func (s *Session) buildItemHit(qx *queryIndex, it *types.Item, sp source.Span, instArgs []types.GenericArg, selfType types.TypeID, ctxGens []types.GenericParam) SymbolHit {
	name := s.w.in.Str(it.Name)
	owner := s.ownerName(it)
	mod := ""
	if tm := s.w.items.Module(it.Module); tm != nil {
		mod = qx.modPath(tm.Path)
	}
	kind := SymItem
	ik := it.Kind.String()
	implIface := ""
	isProvided := false
	declSpan := it.Span

	if it.Kind == types.KindError {
		kind = SymError
	}
	if it.Kind == types.KindFunc && (it.Owner != types.NoItem || it.OwnerPrim != types.NoType) {
		kind = SymMethod
		ik = "method"
		if it.Owner != types.NoItem {
			o := s.w.items.Get(it.Owner)
			if o.Kind == types.KindImpl {
				kind = SymImplMethod
				if im, ok := o.Decl.(*types.ImplDecl); ok {
					implIface = qx.boundString(im.Bound, im.Generics)
					if errItem := qx.providedFormatOf(im); errItem != types.NoItem {
						isProvided = true
						declSpan = s.w.items.Get(errItem).Span
					}
					if ty := s.w.tab.Get(im.For); ty.Kind == types.KNamed {
						owner = s.w.in.Str(s.w.items.Get(ty.Item).Name)
					} else if ty.Kind == types.KErrorSet {
						if eid := singleError(s.w.tab, ty.Errors); eid != types.NoItem {
							owner = s.w.in.Str(s.w.items.Get(eid).Name)
						}
					}
				}
			}
		}
	}

	h := SymbolHit{
		Kind:       kind,
		ItemKind:   ik,
		Name:       name,
		Owner:      owner,
		ImplIface:  implIface,
		Span:       sp,
		DeclPos:    s.pos(declSpan.Start, declSpan.File),
		DeclEnd:    s.pos(declSpan.End, declSpan.File),
		Module:     mod,
		IsExported: it.Exported,
		IsProvided: isProvided,
		itemID:     it.ID,
	}
	if !isProvided {
		h.DocLines = s.extractDocLines(it.Span, s.isStdItem(it))
	}

	e := qEntry{id: it.ID, name: qx.displayName(it), mod: mod}
	if tm := s.w.items.Module(it.Module); tm != nil {
		e.mod = tm.Path
		e.std = tm.Std
		e.module = s.w.sem5.mods[tm.ID]
	}

	switch d := it.Decl.(type) {
	case *types.FuncDecl:
		disp := e.name
		if disp == "" {
			if owner != "" {
				disp = owner + "." + name
			} else {
				disp = name
			}
		}
		if len(instArgs) > 0 || (selfType != types.NoType && selfType != types.Poison) {
			if selfType != types.NoType && selfType != types.Poison && owner != "" {
				ot := s.w.tab.TypeString(selfType, ctxGens)
				h.OwnerType = ot
				disp = ot + "." + name
			}
			h.SigText = s.substSigLine(disp, &d.Sig, instArgs, selfType, ctxGens)
		} else {
			h.SigText = qx.sigLine(disp, &d.Sig)
		}
		for _, c := range d.Sig.Contracts {
			w := "requires "
			if c.Kind == types.Ensures {
				w = "ensures "
			}
			h.Contracts = append(h.Contracts, w+c.Text)
		}
		if fs := qx.flows(e); len(fs) > 0 && !strings.HasSuffix(fs[0], "is not a function") {
			h.Flows = fs
		}
		if d.Sig.Errors != types.EmptyErrors {
			es := d.Sig.Errors
			if len(instArgs) > 0 {
				es = s.substErrors(es, instArgs)
			}
			h.Errors = s.errorSetLines(qx, es, ctxGens, d.Sig.Generics)
		}
		retT := d.Sig.Result
		if len(instArgs) > 0 || selfType != types.NoType {
			retT = s.substType(retT, instArgs, selfType)
		}
		h.TypeText = s.w.tab.ResultString(retT, s.substErrors(d.Sig.Errors, instArgs), ctxGens)
		if h.TypeText == "" {
			h.TypeText = "void"
		}
		s.fillTypeDecl(&h, retT)

	case *types.StructDecl, *types.EnumDecl, *types.ErrorDecl, *types.InterfaceDecl, *types.AliasDecl:
		h.SigText = qx.declLine(e)
		h.TypeDeclPos, h.TypeDeclEnd = h.DeclPos, h.DeclEnd
		if ad, ok := d.(*types.AliasDecl); ok {
			h.TypeText = s.w.tab.TypeString(ad.Type, ad.Generics)
			s.fillTypeDecl(&h, ad.Type)
		}
		var concreteT types.TypeID
		switch td := d.(type) {
		case *types.StructDecl:
			if len(td.Generics) == 0 {
				concreteT = s.w.tab.Named(it.ID, nil)
			} else if len(instArgs) == len(td.Generics) {
				concreteT = s.w.tab.Named(it.ID, instArgs)
			}
		case *types.EnumDecl:
			if len(td.Generics) == 0 {
				concreteT = s.w.tab.Named(it.ID, nil)
			} else if len(instArgs) == len(td.Generics) {
				concreteT = s.w.tab.Named(it.ID, instArgs)
			}
		case *types.AliasDecl:
			if len(td.Generics) == 0 {
				concreteT = td.Type
			} else if len(instArgs) == len(td.Generics) {
				concreteT = s.substType(td.Type, instArgs, types.NoType)
			}
		case *types.ErrorDecl:
			concreteT = s.w.tab.ErrorSetType(s.w.tab.ErrorSet([]types.ErrorMember{{Item: it.ID}}))
		}
		if concreteT != types.NoType && concreteT != types.Poison {
			h.TypeText = s.w.tab.TypeString(concreteT, ctxGens)
			env := s.w.sem5.chk.NewEnv(ctxGens)
			s.fillTypeFacts(&h, env, ctxGens, concreteT)
			if len(ctxGens) == 0 {
				if sh := qx.shape(e, false); len(sh) > 0 && strings.Contains(sh[0], "size") {
					h.Layout = strings.Join(sh, "; ")
				}
				if kw := qx.shape(e, true); len(kw) > 1 {
					h.KindWhy = kw[1:]
				}
			}
		}
		if ms := qx.members(e); len(ms) > 0 {
			h.Members = ms
		}

	case *types.ConstDecl:
		h.IsConst = true
		h.SigText = qx.declLine(e)
		h.TypeText = s.w.tab.TypeString(d.Type, nil)
		s.fillTypeFacts(&h, s.w.sem5.chk.NewEnv(nil), nil, d.Type)

	case *types.GlobalDecl:
		h.IsVar = true
		h.SigText = qx.declLine(e)
		h.TypeText = s.w.tab.TypeString(d.Type, nil)
		s.fillTypeFacts(&h, s.w.sem5.chk.NewEnv(nil), nil, d.Type)
	}

	return h
}

func (s *Session) buildIfaceMethodHit(qx *queryIndex, ifaceItem *types.Item, methodIdx uint32, sp source.Span, instArgs []types.GenericArg, selfType types.TypeID, ctxGens []types.GenericParam) SymbolHit {
	iface, ok := ifaceItem.Decl.(*types.InterfaceDecl)
	if !ok || int(methodIdx) >= len(iface.Methods) {
		return SymbolHit{}
	}
	ms := &iface.Methods[methodIdx]
	iname := s.w.in.Str(ifaceItem.Name)
	mname := s.w.in.Str(ms.Name)
	mod := ""
	if tm := s.w.items.Module(ifaceItem.Module); tm != nil {
		mod = qx.modPath(tm.Path)
	}
	disp := iname + "." + mname
	ownerType := iname
	if selfType != types.NoType && selfType != types.Poison {
		ownerType = s.w.tab.TypeString(selfType, ctxGens)
		disp = ownerType + "." + mname
	}
	sigText := s.substSigLine(disp, ms, instArgs, selfType, ctxGens)
	if len(instArgs) == 0 && (selfType == types.NoType || selfType == types.Poison) {
		sigText = qx.sigLine(disp, ms)
	}
	h := SymbolHit{
		Kind:       SymMethod,
		ItemKind:   "method",
		Name:       mname,
		Owner:      iname,
		OwnerType:  ownerType,
		ImplIface:  iname,
		Span:       sp,
		DeclPos:    s.pos(ms.Span.Start, ms.Span.File),
		DeclEnd:    s.pos(ms.Span.End, ms.Span.File),
		SigText:    sigText,
		DocLines:   s.extractDocLines(ms.Span, s.isStdItem(ifaceItem)),
		Module:     mod,
		IsExported: ifaceItem.Exported,
		itemID:     ifaceItem.ID,
		memberIdx:  methodIdx,
	}
	for _, c := range ms.Contracts {
		w := "requires "
		if c.Kind == types.Ensures {
			w = "ensures "
		}
		h.Contracts = append(h.Contracts, w+c.Text)
	}
	if ms.Errors != types.EmptyErrors {
		es := s.substErrors(ms.Errors, instArgs)
		h.Errors = s.errorSetLines(qx, es, ctxGens, ms.Generics)
	}
	return h
}

func (s *Session) hitTypeParam(qx *queryIndex, ownerID types.ItemID, idx uint32, sp source.Span) SymbolHit {
	it := s.w.items.Get(ownerID)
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
	if int(idx) >= len(gs) {
		return SymbolHit{}
	}
	gp := gs[idx]
	name := s.w.in.Str(gp.Name)
	sig := "(type param) " + name
	if gp.Const {
		sig = "(const param) const " + name + ": " + s.w.tab.TypeString(gp.Type, gs)
	} else if len(gp.Bounds) > 0 {
		var bs []string
		for _, b := range gp.Bounds {
			bs = append(bs, qx.boundString(b, gs))
		}
		sig += ": " + strings.Join(bs, " + ")
	}
	h := SymbolHit{
		Kind:        SymTypeParam,
		ItemKind:    "typeparam",
		Name:        name,
		Span:        sp,
		DeclPos:     s.pos(gp.Span.Start, gp.Span.File),
		DeclEnd:     s.pos(gp.Span.End, gp.Span.File),
		TypeDeclPos: s.pos(gp.Span.Start, gp.Span.File),
		TypeDeclEnd: s.pos(gp.Span.End, gp.Span.File),
		SigText:     sig,
		IsConst:     gp.Const,
		IsLocal:     true,
		typeParamI:  idx,
		typeParamO:  ownerID,
	}
	if gp.Const {
		h.TypeText = s.w.tab.TypeString(gp.Type, gs)
	}
	return h
}

func (s *Session) hitPrim(t types.TypeID, sp source.Span) SymbolHit {
	name := s.w.tab.TypeString(t, nil)
	h := SymbolHit{
		Kind:     SymBuiltin,
		ItemKind: "builtin",
		Name:     name,
		Span:     sp,
		TypeText: name,
		SigText:  name,
	}
	s.fillTypeFacts(&h, s.w.sem5.chk.NewEnv(nil), nil, t)
	return h
}

func (s *Session) hitUniverse(sym source.Symbol, sp source.Span) SymbolHit {
	name := s.w.in.Str(sym)
	h := SymbolHit{
		Kind:     SymBuiltin,
		ItemKind: "builtin",
		Name:     name,
		Span:     sp,
		SigText:  name,
	}
	switch name {
	case "Zero":
		h.SigText = "Zero[T: Zero](): T"
		h.DocLines = []string{"Returns an all-zero value of zero-valid type `T`, or names the `Zero` built-in bound."}
	case "Cast":
		h.SigText = "Cast[T](x): T"
		h.DocLines = []string{"Checked numeric conversion to `T` (panics if out of range or NaN)."}
	case "Trunc":
		h.SigText = "Trunc[T](x): T"
		h.DocLines = []string{"Truncating integer conversion keeping the low bits of `x`."}
	case "SizeOf":
		h.SigText = "SizeOf[T](): int"
		h.DocLines = []string{"Size of type `T` in bytes."}
	case "AlignOf":
		h.SigText = "AlignOf[T](): int"
		h.DocLines = []string{"Alignment of type `T` in bytes."}
	case "Assert":
		h.SigText = "Assert(cond: bool)"
		h.DocLines = []string{"Panics if `cond` is false."}
	case "Panic":
		h.SigText = "Panic(msg: str): never"
		h.DocLines = []string{"Terminates the process with a panic report."}
	case "EvalArena":
		h.SigText = "EvalArena(): &Arena"
		h.DocLines = []string{"Compile-time arena available during constant evaluation."}
	case "Target":
		h.SigText = "const Target: TargetInfo"
		h.DocLines = []string{"Compile-time build target information."}
	case "Plain", "Send", "Share", "Freeze", "Fields":
		h.SigText = "bound " + name
	case "true", "false":
		h.TypeText = "bool"
		h.SigText = name + ": bool"
	}
	return h
}

func (s *Session) enrichBuiltinCall(h *SymbolHit, b *checker.Body, chain []ast.Node, id *ast.Ident) {
	for i := len(chain) - 1; i >= 0; i-- {
		ce, ok := chain[i].(*ast.CallExpr)
		if !ok {
			continue
		}
		t, u, _ := s.bodyLookup(b, ce.ID())
		if u.Kind == checker.UseBuiltin {
			*h = s.hitBuiltinUse(checker.Builtin(u.Index), id.Span(), types.NoType, t, b.Generics)
		}
		return
	}
}

func (s *Session) hitBuiltinUse(bk checker.Builtin, sp source.Span, recv, res types.TypeID, gens []types.GenericParam) SymbolHit {
	recvStr := ""
	if recv != types.NoType && recv != types.Poison {
		recvStr = s.w.tab.TypeString(recv, gens)
	}
	resStr := ""
	if res != types.NoType && res != types.Poison {
		resStr = s.w.tab.TypeString(res, gens)
	}
	h := SymbolHit{
		Kind:      SymBuiltin,
		ItemKind:  "builtin",
		Span:      sp,
		OwnerType: recvStr,
		TypeText:  resStr,
	}
	switch bk {
	case checker.BuiltinOptMust:
		h.Name = "Must"
		h.SigText = "(" + recvStr + ").Must(self): " + resStr
		h.DocLines = []string{"Returns the payload of `?T`, or panics on `none`."}
	case checker.BuiltinOptIsSome:
		h.Name = "IsSome"
		h.SigText = "(" + recvStr + ").IsSome(&self): bool"
		h.DocLines = []string{"Reports whether the optional holds a value (`some`)."}
	case checker.BuiltinOptIsNone:
		h.Name = "IsNone"
		h.SigText = "(" + recvStr + ").IsNone(&self): bool"
		h.DocLines = []string{"Reports whether the optional is `none`."}
	case checker.BuiltinErrMust:
		h.Name = "Must"
		h.SigText = "(" + recvStr + ").Must(self): " + resStr
		h.DocLines = []string{"Returns the `ok` value of `E!T`, or panics on error."}
	case checker.BuiltinLen:
		h.Name = "Len"
		h.Module = "std.core"
		h.SigText = "(" + recvStr + ").Len(&self): int"
		h.DocLines = []string{"Number of elements in the array, slice, or string."}
	case checker.BuiltinZero:
		h.Name = "Zero"
		if resStr != "" {
			h.SigText = "Zero[" + resStr + "](): " + resStr
		} else {
			h.SigText = "Zero[T: Zero](): T"
		}
		h.DocLines = []string{"Returns an all-zero value of zero-valid type `T`."}
	case checker.BuiltinCast:
		h.Name = "Cast"
		h.SigText = "Cast[" + resStr + "](x): " + resStr
		h.DocLines = []string{"Checked conversion to `" + resStr + "`."}
	case checker.BuiltinTrunc:
		h.Name = "Trunc"
		h.SigText = "Trunc[" + resStr + "](x): " + resStr
		h.DocLines = []string{"Truncating conversion to `" + resStr + "`."}
	case checker.BuiltinSizeOf:
		h.Name = "SizeOf"
		h.SigText = "SizeOf[T](): int"
		h.DocLines = []string{"Size of type `T` in bytes."}
	case checker.BuiltinAlignOf:
		h.Name = "AlignOf"
		h.SigText = "AlignOf[T](): int"
		h.DocLines = []string{"Alignment of type `T` in bytes."}
	case checker.BuiltinAssert:
		h.Name = "Assert"
		h.SigText = "Assert(cond: bool)"
		h.DocLines = []string{"Panics if `cond` is false."}
	case checker.BuiltinPanic:
		h.Name = "Panic"
		h.SigText = "Panic(msg: str): never"
		h.DocLines = []string{"Terminates the process with a panic report."}
	case checker.BuiltinEvalArena:
		h.Name = "EvalArena"
		h.SigText = "EvalArena(): &Arena"
		h.DocLines = []string{"Compile-time arena available during constant evaluation."}
	default:
		h.Name = "builtin"
		h.SigText = resStr
	}
	if res != types.NoType && res != types.Poison {
		s.fillTypeDecl(&h, res)
	}
	return h
}
