// Why: mk lsp signature help needs exact parameter types (with substituted
// generic arguments), active parameter matching for positional/named/shorthand
// arguments, [Start, End] label offsets, and doc/flow/error details across
// calls, generic calls, chained receivers, constructors, builtins, and fn values.
//
// What: SignatureParam, SignatureHit, Session.SignatureAt,
// Session.SignatureAtWithText, and shared call-signature resolution helpers.
//
// How: Uses sessionForCursor (with cursor-shadow recovery for unclosed parens),
// finds the innermost CallExpr covering the cursor, resolves the callee via
// check.Body.Uses or fallback receiver/typeHead/resolve lookup, and formats
// substituted parameter labels with exact byte offsets.

package driver

import (
	"strings"

	"mk/internal/ast"
	checker "mk/internal/check"
	"mk/internal/resolve"
	"mk/internal/source"
	"mk/internal/types"
)

// SignatureParam describes one parameter of a SignatureHit with exact byte
// offsets [Start, End) inside SignatureHit.Label.
type SignatureParam struct {
	Label    string
	Start    int
	End      int
	Name     string
	TypeText string
}

// SignatureHit is the compiler-exact signature help at a call or constructor site.
type SignatureHit struct {
	Label       string
	Params      []SignatureParam
	ActiveParam int
	DocLines    []string
	Contracts   []string
	Flows       []string
	Errors      []string
}

// SignatureAt returns compiler-exact signature help at byte offset off in path
// using the session's last checked text.
func (s *Session) SignatureAt(path string, off uint32) (SignatureHit, bool) {
	f, ok := s.fileAt(path)
	if !ok {
		return SignatureHit{}, false
	}
	return s.SignatureAtWithText(path, f.Text, off)
}

// SignatureAtWithText returns compiler-exact signature help at byte offset off
// in the live buffer text (running single-buffer shadow recovery if needed).
func (s *Session) SignatureAtWithText(path, text string, off uint32) (SignatureHit, bool) {
	if s.memo() == nil || s.w.sem5 == nil {
		return SignatureHit{}, false
	}
	norm, noff := normCRLF(text, off)
	if inCommentOrString(norm, noff) {
		return SignatureHit{}, false
	}
	ca := analyzeCursor(norm, noff)
	as, srcPath, probeOff, ok := s.sessionForCursor(path, norm, noff, ca, true)
	if !ok {
		return SignatureHit{}, false
	}
	return as.signatureInSession(srcPath, probeOff)
}

func (s *Session) signatureInSession(path string, off uint32) (SignatureHit, bool) {
	f, ok := s.fileAt(path)
	if !ok {
		return SignatureHit{}, false
	}
	m, fiIdx := s.moduleOfFile(f.ID)
	if m == nil || m.info == nil || fiIdx < 0 || fiIdx >= len(m.info.Files) {
		return SignatureHit{}, false
	}
	fi := m.info.Files[fiIdx]
	if fi == nil || fi.File == nil {
		return SignatureHit{}, false
	}
	unitID := s.unitAt(m, fiIdx, off)
	var b *checker.Body
	if unitID != types.NoItem && m.cmod != nil {
		b = s.body(m, unitID)
	}
	// Find innermost CallExpr whose '('..')' encloses off.
	ce := innermostCallAt(fi.File, f.Text, off)
	if ce == nil {
		return SignatureHit{}, false
	}
	argIdx, activeArg := activeArgAt(f.Text, ce, off)

	// 1. Universe builtins (`Zero[T]()`, `Cast[i32](`, `Trunc[u8](`, `Assert(`, `Panic(`, `SizeOf[T]()`, `AlignOf[T]()`, `EvalArena()`).
	if h, ok := s.sigForUniverseBuiltin(fi, b, ce, argIdx); ok {
		return h, true
	}

	// 2. Struct / Enum Variant / Error constructors (`Point(`, `Pair[int](`, `Shape.Rect(`, `MyErr(`).
	if itemID, varIdx, instArgs, ok := s.ctorTargetForCall(fi, b, ce); ok {
		return s.sigForConstructor(itemID, varIdx, instArgs, b, argIdx, activeArg)
	}

	// 3. Builtin member methods (`opt.Must(`, `xs.Len(`, etc.).
	if b != nil {
		_, cu, _ := s.bodyLookup(b, ce.ID())
		if cu.Kind == checker.UseBuiltin {
			if h, ok := s.sigForBuiltinMember(b, ce, checker.Builtin(cu.Index)); ok {
				return h, true
			}
		}
	}

	// 4. Function / method / interface method calls (regular, generic, chained receivers).
	if sig, instArgs, selfT, ok := s.callSignatureFor(fi, b, ce); ok {
		return s.sigForFuncCall(fi, b, ce, sig, instArgs, selfT, argIdx, activeArg)
	}

	// 5. Function value / closure calls (`cb(a, b)`).
	if b != nil && ce.Fun != nil {
		if ft, _, _ := s.bodyLookup(b, ce.Fun.ID()); ft != types.NoType && ft != types.Poison {
			ft = s.derefType(ft)
			if s.w.tab.Kind(ft) == types.KFn {
				return s.sigForFnValue(ft, b.Generics, argIdx), true
			}
		}
	}

	return SignatureHit{}, false
}

func innermostCallAt(f *ast.File, text string, off uint32) *ast.CallExpr {
	var best *ast.CallExpr
	ast.Inspect(f, func(n ast.Node) bool {
		if n == nil {
			return false
		}
		sp := n.Span()
		if sp.Start > off || sp.End < off {
			return false
		}
		if ce, ok := n.(*ast.CallExpr); ok && ce.Fun != nil {
			// Cursor must be past '(' of the call (i.e. > ce.Fun.Span().End).
			lp := findCallLParen(text, ce)
			if lp >= 0 && uint32(lp) < off && off <= sp.End {
				if best == nil || (sp.End-sp.Start) <= (best.Span().End-best.Span().Start) {
					best = ce
				}
			}
		}
		return true
	})
	return best
}

func findCallLParen(text string, ce *ast.CallExpr) int {
	if ce == nil || ce.Fun == nil {
		return -1
	}
	start := int(ce.Fun.Span().End)
	end := int(ce.Span().End)
	if start < 0 {
		start = 0
	}
	if end > len(text) {
		end = len(text)
	}
	if start >= end {
		return -1
	}
	found := -1
	scanCode(text[start:end], end-start, func(i int, c byte) {
		if found < 0 && c == '(' {
			found = start + i
		}
	})
	return found
}

// activeArgAt computes the 0-based argument slot at off by scanning top-level
// commas inside ce's parens (ignoring comments and strings), and returns the
// covering *ast.Arg if any.
func activeArgAt(text string, ce *ast.CallExpr, off uint32) (int, *ast.Arg) {
	lp := findCallLParen(text, ce)
	idx := 0
	if lp >= 0 {
		limit := int(off)
		if limit > len(text) {
			limit = len(text)
		}
		if lp+1 < limit {
			depth := 0
			scanCode(text[lp+1:], limit-(lp+1), func(_ int, c byte) {
				switch c {
				case '(', '[', '{':
					depth++
				case ')', ']', '}':
					if depth > 0 {
						depth--
					}
				case ',':
					if depth == 0 {
						idx++
					}
				}
			})
		}
	}
	var active *ast.Arg
	for _, a := range ce.Args {
		sp := a.Span()
		if sp.Start <= off && off <= sp.End {
			active = a
			break
		}
	}
	return idx, active
}

type sigParamSpec struct{ name, typ string }

func (s *Session) sigForUniverseBuiltin(fi *resolve.FileInfo, b *checker.Body, ce *ast.CallExpr, argIdx int) (SignatureHit, bool) {
	base := ce.Fun
	var typeArgStrs []string
	if ix, ok := base.(*ast.IndexExpr); ok {
		for _, a := range ix.Args {
			if t := s.evalTypeArgExpr(fi, b, a); t != types.NoType {
				var gens []types.GenericParam
				if b != nil {
					gens = b.Generics
				}
				typeArgStrs = append(typeArgStrs, s.w.tab.TypeString(t, gens))
			}
		}
		base = ix.X
	}
	id, ok := base.(*ast.Ident)
	if !ok {
		return SignatureHit{}, false
	}
	r := s.refOf(fi, id.ID())
	if r.Kind != resolve.RefUniverse {
		return SignatureHit{}, false
	}
	name := s.w.in.Str(source.Symbol(r.A))
	t0 := "T"
	if len(typeArgStrs) > 0 {
		t0 = typeArgStrs[0]
	}
	var head, ret string
	var pspecs []sigParamSpec
	var doc string
	switch name {
	case "Zero":
		head, ret = "Zero["+t0+"]", t0
		doc = "Returns the zero value of a Zero-valid type."
	case "Cast":
		head, ret = "Cast["+t0+"]", t0
		pspecs = []sigParamSpec{{"x", "From"}}
		doc = "Converts a value losslessly to target type " + t0 + "."
	case "Trunc":
		head, ret = "Trunc["+t0+"]", t0
		pspecs = []sigParamSpec{{"x", "From"}}
		doc = "Truncates a numeric value to target type " + t0 + "."
	case "SizeOf":
		head, ret = "SizeOf["+t0+"]", "int"
		doc = "Compile-time byte size of type " + t0 + "."
	case "AlignOf":
		head, ret = "AlignOf["+t0+"]", "int"
		doc = "Compile-time byte alignment of type " + t0 + "."
	case "Assert":
		head, ret = "Assert", "void"
		pspecs = []sigParamSpec{{"cond", "bool"}, {"msg", "str"}}
		doc = "Panics if condition is false."
	case "Panic":
		head, ret = "Panic", "never"
		pspecs = []sigParamSpec{{"msg", "str"}}
		doc = "Aborts execution immediately with a message."
	case "EvalArena":
		head, ret = "EvalArena", "&Arena"
		doc = "Returns the compile-time evaluation arena."
	default:
		return SignatureHit{}, false
	}
	h := buildSignatureHit(head, ret, pspecs, argIdx, []string{doc}, nil, nil, nil)
	return h, true
}

func (s *Session) sigForConstructor(itemID types.ItemID, varIdx int, instArgs []types.GenericArg, b *checker.Body, argIdx int, activeArg *ast.Arg) (SignatureHit, bool) {
	it := s.w.items.Get(itemID)
	fields := fieldsOfDecl(it, varIdx)
	var ctxGens []types.GenericParam
	if b != nil {
		ctxGens = b.Generics
	}
	dispGens := itemGenerics(it)
	if len(instArgs) > 0 {
		dispGens = ctxGens
	}
	head := s.w.in.Str(it.Name)
	if len(instArgs) > 0 && (it.Kind == types.KindStruct || it.Kind == types.KindEnum) {
		head = s.w.tab.TypeString(s.w.tab.Named(it.ID, instArgs), ctxGens)
	}
	docSpan := it.Span
	if it.Kind == types.KindEnum && varIdx >= 0 {
		ed := it.Decl.(*types.EnumDecl)
		head += "." + s.w.in.Str(ed.Variants[varIdx].Name)
		docSpan = ed.Variants[varIdx].Span
	}

	var specs []sigParamSpec
	for _, fd := range fields {
		ft := fd.Type
		if len(instArgs) > 0 {
			ft = s.substType(ft, instArgs, types.NoType)
		}
		specs = append(specs, sigParamSpec{
			name: s.w.in.Str(fd.Name),
			typ:  s.w.tab.TypeString(ft, dispGens),
		})
	}

	active := argIdx
	if activeArg != nil {
		if activeArg.Name != nil {
			want := s.w.in.Str(activeArg.Name.Name)
			for i, sp := range specs {
				if sp.name == want {
					active = i
					break
				}
			}
		} else if id, ok := activeArg.Value.(*ast.Ident); ok {
			// Shorthand argument `Point(y)` matches field `y`!
			want := s.w.in.Str(id.Name)
			for i, sp := range specs {
				if sp.name == want {
					active = i
					break
				}
			}
		}
	}

	return buildSignatureHit(head, "", specs, active, s.extractDocLines(docSpan, s.isStdItem(it)), nil, nil, nil), true
}

func (s *Session) sigForBuiltinMember(b *checker.Body, ce *ast.CallExpr, bk checker.Builtin) (SignatureHit, bool) {
	var recv types.TypeID
	if fe, ok := ce.Fun.(*ast.FieldExpr); ok && fe.X != nil {
		recv, _, _ = s.bodyLookup(b, fe.X.ID())
	}
	res, _, _ := s.bodyLookup(b, ce.ID())
	hit := s.hitBuiltinUse(bk, ce.Span(), recv, res, b.Generics)
	if hit.Kind == SymNone {
		return SignatureHit{}, false
	}
	return SignatureHit{
		Label:    hit.SigText,
		DocLines: hit.DocLines,
	}, true
}

func (s *Session) sigForFuncCall(fi *resolve.FileInfo, b *checker.Body, ce *ast.CallExpr, sig *types.Signature, instArgs []types.GenericArg, selfT types.TypeID, argIdx int, activeArg *ast.Arg) (SignatureHit, bool) {
	var ctxGens []types.GenericParam
	if b != nil {
		ctxGens = b.Generics
	}
	dispGens := sig.Generics
	if len(instArgs) > 0 || selfT != types.NoType {
		dispGens = ctxGens
	}

	head := s.w.in.Str(sig.Name)
	var docSpan source.Span
	var isStd bool
	if it, ok := s.callItemFor(fi, b, ce); ok {
		docSpan = it.Span
		isStd = s.isStdItem(it)
		if own := s.ownerName(it); own != "" {
			if selfT != types.NoType && selfT != types.Poison {
				head = s.w.tab.TypeString(s.derefType(selfT), ctxGens) + "." + head
			} else {
				head = own + "." + head
			}
		}
		if it.Exported {
			head = "export " + head
		}
	} else if fe, ok := ce.Fun.(*ast.FieldExpr); ok && fe.Name != nil {
		if selfT != types.NoType && selfT != types.Poison {
			head = s.w.tab.TypeString(s.derefType(selfT), ctxGens) + "." + s.w.in.Str(fe.Name.Name)
		} else {
			head = s.w.in.Str(fe.Name.Name)
		}
	}

	start := 0
	if sig.Receiver != types.NoReceiver && !s.isStaticTypeCall(fi, b, ce) {
		start = 1
	}

	var specs []sigParamSpec
	for i := start; i < len(sig.Params); i++ {
		p := sig.Params[i]
		pt := p.Type
		if len(instArgs) > 0 || selfT != types.NoType {
			pt = s.substType(pt, instArgs, selfT)
		}
		pname := s.w.in.Str(p.Name)
		if i == 0 && sig.Receiver != types.NoReceiver {
			pname = "self"
		}
		prefix := ""
		if p.Const {
			prefix = "const "
		} else if p.Var {
			prefix = "var "
		}
		specs = append(specs, sigParamSpec{
			name: prefix + pname,
			typ:  s.w.tab.TypeString(pt, dispGens),
		})
	}

	retT := sig.Result
	es := sig.Errors
	if len(instArgs) > 0 || selfT != types.NoType {
		retT = s.substType(retT, instArgs, selfT)
		if es != types.EmptyErrors {
			es = s.substErrors(es, instArgs)
		}
	}
	retStr := s.w.tab.TypeString(s.w.tab.ReturnType(retT, es), dispGens)

	active := argIdx
	if activeArg != nil && activeArg.Name != nil {
		want := s.w.in.Str(activeArg.Name.Name)
		for i, sp := range specs {
			clean := strings.TrimPrefix(strings.TrimPrefix(sp.name, "const "), "var ")
			if clean == want {
				active = i
				break
			}
		}
	}

	var docs, contracts, flows, errorsList []string
	if docSpan.File != source.NoFile {
		docs = s.extractDocLines(docSpan, isStd)
	}
	for _, c := range sig.Contracts {
		w := "requires "
		if c.Kind == types.Ensures {
			w = "ensures "
		}
		contracts = append(contracts, w+c.Text)
	}
	qx := s.index()
	if qx != nil {
		if it, ok := s.callItemFor(fi, b, ce); ok {
			e := qEntry{id: it.ID, name: qx.displayName(it)}
			if fs := qx.flows(e); len(fs) > 0 && !strings.HasSuffix(fs[0], "is not a function") {
				flows = fs
			}
		}
		if es != types.EmptyErrors {
			errorsList = s.errorSetLines(qx, es, ctxGens, sig.Generics)
		}
	}

	return buildSignatureHit(head, retStr, specs, active, docs, contracts, flows, errorsList), true
}

func (s *Session) sigForFnValue(ft types.TypeID, gens []types.GenericParam, argIdx int) SignatureHit {
	ty := s.w.tab.Get(ft)
	if ty.Fn == nil {
		return SignatureHit{}
	}
	var specs []sigParamSpec
	for _, fp := range ty.Fn.Params {
		specs = append(specs, sigParamSpec{typ: s.w.tab.TypeString(fp.Type, gens)})
	}
	ret := s.w.tab.TypeString(s.w.tab.ReturnType(ty.Fn.Result, ty.Fn.Errors), gens)
	return buildSignatureHit("fn", ret, specs, argIdx, nil, nil, nil, nil)
}

func buildSignatureHit(head, ret string, specs []sigParamSpec, active int, docs, contracts, flows, errs []string) SignatureHit {
	var b strings.Builder
	b.WriteString(head)
	b.WriteByte('(')
	params := make([]SignatureParam, len(specs))
	for i, sp := range specs {
		if i > 0 {
			b.WriteString(", ")
		}
		start := b.Len()
		lbl := sp.typ
		if sp.name != "" {
			lbl = sp.name + ": " + sp.typ
		}
		b.WriteString(lbl)
		end := b.Len()
		params[i] = SignatureParam{
			Label:    lbl,
			Start:    start,
			End:      end,
			Name:     strings.TrimPrefix(strings.TrimPrefix(sp.name, "const "), "var "),
			TypeText: sp.typ,
		}
	}
	b.WriteByte(')')
	if ret != "" {
		b.WriteString(": ")
		b.WriteString(ret)
	}
	if active < 0 {
		active = 0
	}
	if len(params) > 0 && active >= len(params) {
		active = len(params) - 1
	}
	return SignatureHit{
		Label:       b.String(),
		Params:      params,
		ActiveParam: active,
		DocLines:    docs,
		Contracts:   contracts,
		Flows:       flows,
		Errors:      errs,
	}
}

func (s *Session) isStaticTypeCall(fi *resolve.FileInfo, b *checker.Body, ce *ast.CallExpr) bool {
	fun := ce.Fun
	if ix, ok := fun.(*ast.IndexExpr); ok {
		fun = ix.X
	}
	if fe, ok := fun.(*ast.FieldExpr); ok && fe.X != nil {
		if _, ok := s.typeHeadOf(fi, b, fe.X); ok {
			return true
		}
	}
	return false
}

func (s *Session) callItemFor(fi *resolve.FileInfo, b *checker.Body, ce *ast.CallExpr) (*types.Item, bool) {
	if b != nil {
		_, cu, _ := s.bodyLookup(b, ce.ID())
		if (cu.Kind == checker.UseItem || cu.Kind == checker.UseMethod) && cu.Item != types.NoItem {
			return s.w.items.Get(cu.Item), true
		}
		if cu.Kind == checker.UseIfaceMethod && cu.Item != types.NoItem {
			return s.w.items.Get(cu.Item), true
		}
	}
	fun := ce.Fun
	if ix, ok := fun.(*ast.IndexExpr); ok {
		fun = ix.X
	}
	if r := s.refOf(fi, fun.ID()); r.Kind == resolve.RefItem && types.ItemID(r.A) != types.NoItem {
		return s.w.items.Get(types.ItemID(r.A)), true
	}
	return nil, false
}

// callSignatureFor resolves the Signature, substituted generic arguments, and
// receiver Self type for ce even when missing/incomplete arguments caused check
// to skip setting Use on ce.
func (s *Session) callSignatureFor(fi *resolve.FileInfo, b *checker.Body, ce *ast.CallExpr) (*types.Signature, []types.GenericArg, types.TypeID, bool) {
	var instArgs []types.GenericArg
	var selfT types.TypeID
	if b != nil {
		_, cu, _ := s.bodyLookup(b, ce.ID())
		if cu.Inst > 0 && int(cu.Inst) < len(b.Generic) {
			instArgs = b.Generic[cu.Inst]
		}
		switch cu.Kind {
		case checker.UseMethod, checker.UseItem:
			if cu.Item != types.NoItem {
				it := s.w.items.Get(cu.Item)
				if fd, ok := it.Decl.(*types.FuncDecl); ok {
					selfT = s.callReceiverType(fi, b, ce)
					return &fd.Sig, instArgs, selfT, true
				}
			}
		case checker.UseIfaceMethod:
			if cu.Item != types.NoItem {
				it := s.w.items.Get(cu.Item)
				if id, ok := it.Decl.(*types.InterfaceDecl); ok && int(cu.Index) < len(id.Methods) {
					selfT = s.callReceiverType(fi, b, ce)
					return &id.Methods[cu.Index], instArgs, selfT, true
				}
			}
		}
	}

	// Fallback when call failed type-checking due to missing/partial args.
	fun := ce.Fun
	var explicitArgs []types.GenericArg
	if ix, ok := fun.(*ast.IndexExpr); ok {
		for _, a := range ix.Args {
			if t := s.evalTypeArgExpr(fi, b, a); t != types.NoType {
				explicitArgs = append(explicitArgs, types.TypeArg(t))
			}
		}
		fun = ix.X
	}
	if r := s.refOf(fi, fun.ID()); r.Kind == resolve.RefItem && types.ItemID(r.A) != types.NoItem {
		it := s.w.items.Get(types.ItemID(r.A))
		if fd, ok := it.Decl.(*types.FuncDecl); ok {
			return &fd.Sig, explicitArgs, types.NoType, true
		}
	}
	if fe, ok := fun.(*ast.FieldExpr); ok && fe.Name != nil {
		// Static method `Map[str, int].New(` or `Arena.Slice[u8](`.
		if th, ok := s.typeHeadOf(fi, b, fe.X); ok {
			for _, mb := range s.w.sem5.chk.Members(th.typ) {
				if mb.Name == fe.Name.Name && mb.Item != types.NoItem {
					if fd, ok := s.w.items.Get(mb.Item).Decl.(*types.FuncDecl); ok {
						allArgs := append(append([]types.GenericArg(nil), th.args...), explicitArgs...)
						return &fd.Sig, allArgs, th.typ, true
					}
				}
			}
		}
		// Value receiver method `a.b.F(`, `f().Push(`, `s.Area(`, generic `x.Cmp(`.
		if b != nil && fe.X != nil {
			if rt, _, _ := s.bodyLookup(b, fe.X.ID()); rt != types.NoType && rt != types.Poison {
				dt := s.derefType(rt)
				if s.w.tab.Kind(dt) == types.KParam {
					pidx := int(s.w.tab.Get(dt).Index)
					if pidx >= 0 && pidx < len(b.Generics) {
						for _, bd := range b.Generics[pidx].Bounds {
							if bd.Kind == types.BoundInterface && bd.Item != types.NoItem {
								if id, ok := s.w.items.Get(bd.Item).Decl.(*types.InterfaceDecl); ok {
									for i := range id.Methods {
										if id.Methods[i].Name == fe.Name.Name {
											allArgs := append(append([]types.GenericArg(nil), bd.Args...), explicitArgs...)
											return &id.Methods[i], allArgs, dt, true
										}
									}
								}
							}
						}
					}
				}
				if s.w.tab.Kind(dt) == types.KNamed {
					ty := s.w.tab.Get(dt)
					it := s.w.items.Get(ty.Item)
					if id, ok := it.Decl.(*types.InterfaceDecl); ok {
						for i := range id.Methods {
							if id.Methods[i].Name == fe.Name.Name {
								allArgs := append(append([]types.GenericArg(nil), ty.Args...), explicitArgs...)
								return &id.Methods[i], allArgs, dt, true
							}
						}
					}
					for _, mb := range s.w.sem5.chk.Members(dt) {
						if mb.Name == fe.Name.Name && mb.Item != types.NoItem {
							if fd, ok := s.w.items.Get(mb.Item).Decl.(*types.FuncDecl); ok {
								allArgs := append(append([]types.GenericArg(nil), ty.Args...), explicitArgs...)
								return &fd.Sig, allArgs, dt, true
							}
						}
					}
				}
				for _, mb := range s.w.sem5.chk.Members(dt) {
					if mb.Name == fe.Name.Name && mb.Item != types.NoItem {
						if fd, ok := s.w.items.Get(mb.Item).Decl.(*types.FuncDecl); ok {
							return &fd.Sig, explicitArgs, dt, true
						}
					}
				}
			}
		}
	}
	return nil, nil, types.NoType, false
}

func (s *Session) callReceiverType(fi *resolve.FileInfo, b *checker.Body, ce *ast.CallExpr) types.TypeID {
	fun := ce.Fun
	if ix, ok := fun.(*ast.IndexExpr); ok {
		fun = ix.X
	}
	fe, ok := fun.(*ast.FieldExpr)
	if !ok || fe.X == nil {
		return types.NoType
	}
	if th, ok := s.typeHeadOf(fi, b, fe.X); ok {
		return th.typ
	}
	if b != nil {
		if t, _, _ := s.bodyLookup(b, fe.X.ID()); t != types.NoType && t != types.Poison {
			return s.derefType(t)
		}
	}
	return types.NoType
}
