// Why: mk lsp completion needs compiler-exact member, enum-variant, static,
// constructor, import, and scope completions for both stdlib and user code
// — including substituted generic types, impl/interface/bound methods, ?T and
// E!T members (without stripping ?/!), records, field shorthand, and ..zero.
//
// What: CompletionKind, CompletionHit, Session.CompletionsAt, and
// Session.CompletionsAtWithText.
//
// How: Uses lsp_shadow.go for cursor context classification and memoized
// single-buffer cursor-shadow recovery, then queries types.Table,
// checker.Checker.Members, resolve.FileInfo, and StdModuleList directly.

package driver

import (
	"cmp"
	"slices"
	"strings"

	"mk/internal/ast"
	checker "mk/internal/check"
	"mk/internal/resolve"
	"mk/internal/types"
)

// CompletionKind classifies a compiler-backed completion candidate.
type CompletionKind uint8

const (
	CompField CompletionKind = iota + 1
	CompMethod
	CompFunction
	CompVariant
	CompVariable
	CompParam
	CompType
	CompStruct
	CompEnum
	CompInterface
	CompModule
	CompKeyword
	CompConst
	CompSnippet
	CompTypeParam
)

// CompletionHit is one AST-free completion candidate returned to internal/lsp.
type CompletionHit struct {
	Label            string
	Kind             CompletionKind
	Detail           string
	DocLines         []string
	InsertText       string
	IsSnippet        bool
	SortGroup        int
	Subject          string
	AutoImportModule string
	IsShorthand      bool
}

// CompletionsAt returns compiler-exact completions at byte offset off in path
// using the session's last checked text.
func (s *Session) CompletionsAt(path string, off uint32, trigger string) ([]CompletionHit, bool) {
	f, ok := s.fileAt(path)
	if !ok {
		return nil, false
	}
	return s.CompletionsAtWithText(path, f.Text, off, trigger)
}

// CompletionsAtWithText returns compiler-exact completions at byte offset off
// in the live buffer text, performing fast single-buffer cursor-shadow
// recovery when the buffer is incomplete around the cursor.
func (s *Session) CompletionsAtWithText(path, text string, off uint32, trigger string) ([]CompletionHit, bool) {
	if s.memo() == nil || s.w.sem5 == nil {
		return nil, false
	}
	norm, noff := normCRLF(text, off)
	if inCommentOrString(norm, noff) {
		return nil, false
	}
	ca := analyzeCursor(norm, noff)
	if ca.kind == curImport {
		return s.completeImport(ca.importPref), true
	}

	as, srcPath, probeOff, ok := s.sessionForCursor(path, norm, noff, ca, false)
	if !ok {
		return nil, false
	}
	return as.completeInSession(srcPath, probeOff, ca)
}

func (s *Session) completeInSession(path string, off uint32, ca cursorAnalysis) ([]CompletionHit, bool) {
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
	unitID := s.unitAt(m, fiIdx, off)
	var b *checker.Body
	if unitID != types.NoItem && m.cmod != nil {
		b = s.body(m, unitID)
	}
	chain := s.nodePathAt(fi.File, off)

	col := &compCollector{seen: map[string]int{}}
	switch ca.kind {
	case curDot:
		if !s.completeDot(col, m, fi, b, chain, off) {
			return nil, false
		}
		return col.finish(ca.partial), true

	case curLeadingDot:
		if !s.completeLeadingDot(col, m, fi, b, unitID, chain) {
			return nil, false
		}
		return col.finish(ca.partial), true

	case curConstructOrCall:
		hasCtor := s.completeConstruct(col, m, fi, b, unitID, chain, off, ca.hasDotDot)
		if !ca.hasDotDot {
			s.completeScope(col, m, fi, b, unitID, off, ca.partial, hasCtor)
		}
		if len(col.hits) == 0 {
			return nil, false
		}
		return col.finish(ca.partial), true

	default:
		s.completeScope(col, m, fi, b, unitID, off, ca.partial, false)
		return col.finish(ca.partial), true
	}
}

type compCollector struct {
	hits []CompletionHit
	seen map[string]int
}

func (c *compCollector) add(h CompletionHit) {
	if h.Label == "" || h.Label == compPlaceholder {
		return
	}
	key := h.Label
	if h.IsShorthand {
		key = "shorthand:" + h.Label
	} else if h.AutoImportModule != "" {
		key = "auto:" + h.AutoImportModule + ":" + h.Label
	}
	if prev, ok := c.seen[key]; ok {
		if h.SortGroup < c.hits[prev].SortGroup {
			c.hits[prev] = h
		}
		return
	}
	c.seen[key] = len(c.hits)
	c.hits = append(c.hits, h)
}

func (c *compCollector) finish(partial string) []CompletionHit {
	out := c.hits
	if partial != "" {
		low := strings.ToLower(partial)
		filtered := out[:0]
		for _, h := range out {
			lbl := strings.ToLower(h.Label)
			if strings.HasPrefix(lbl, low) || strings.Contains(lbl, low) {
				filtered = append(filtered, h)
			}
		}
		out = filtered
	}
	slices.SortStableFunc(out, func(a, b CompletionHit) int {
		if d := cmp.Compare(a.SortGroup, b.SortGroup); d != 0 {
			return d
		}
		// Keep struct fields in declaration order (e.g. Pair: lo, hi).
		if a.Kind == CompField && b.Kind == CompField {
			return 0
		}
		return cmp.Compare(a.Label, b.Label)
	})
	return out
}

// completeDot resolves member, static, or module completions on the receiver
// of the innermost FieldExpr at off.
func (s *Session) completeDot(col *compCollector, m *modNode, fi *resolve.FileInfo, b *checker.Body, chain []ast.Node, off uint32) bool {
	var fe *ast.FieldExpr
	for i := len(chain) - 1; i >= 0; i-- {
		if f, ok := chain[i].(*ast.FieldExpr); ok {
			fe = f
			break
		}
	}
	if fe == nil || fe.X == nil {
		return false
	}

	// 1. Module receiver (`json.`, `fs.`, `std.json.`).
	if r := s.refOf(fi, fe.X.ID()); r.Kind == resolve.RefModule && types.ModuleID(r.A) != types.NoModule {
		s.completeModuleMembers(col, m, types.ModuleID(r.A))
		return true
	}

	// 2. Type / static namespace receiver (`List[int].`, `Color.`, `Point.`, `Arena.`, `str.`, `MyAlias.`).
	if th, ok := s.typeHeadOf(fi, b, fe.X); ok {
		var ctxGens []types.GenericParam
		if b != nil {
			ctxGens = b.Generics
		}
		s.completeTypeStatic(col, m, th, ctxGens)
		return true
	}

	// 3. Value expression receiver (`f().`, `xs[0].`, `a.b.`, `self.f.`, `(a: 1).`, `?T`, `E!T`, `T: Ord`).
	if b == nil {
		return false
	}
	rt, _, _ := s.bodyLookup(b, fe.X.ID())
	if rt == types.NoType || rt == types.Poison {
		return false
	}
	s.completeValueMembers(col, m, rt, b.Generics)
	return true
}

func (s *Session) completeModuleMembers(col *compCollector, curMod *modNode, modID types.ModuleID) {
	tm := s.w.items.Module(modID)
	if tm == nil {
		return
	}
	modShort := tm.Path
	if dot := strings.LastIndexByte(modShort, '.'); dot >= 0 {
		modShort = modShort[dot+1:]
	}
	sameMod := curMod != nil && curMod.mod != nil && curMod.mod.ID == modID
	for _, id := range tm.Items {
		it := s.w.items.Get(id)
		if !listedItem(s.w, it) || ownedItem(it) {
			continue
		}
		if !sameMod && !it.Exported {
			continue
		}
		h := s.itemCompletion(it, 1, "")
		if modShort != "" {
			h.Subject = modShort + "." + h.Label
		}
		col.add(h)
	}
}

func (s *Session) completeTypeStatic(col *compCollector, curMod *modNode, th typeHeadResult, ctxGens []types.GenericParam) {
	t := th.typ
	var item *types.Item
	var instArgs []types.GenericArg
	if id, args, ok := s.unwrapNamedType(t); ok {
		item = s.w.items.Get(id)
		instArgs = args
	} else if th.item != nil {
		item = th.item
		instArgs = th.args
	}
	if len(instArgs) == 0 {
		instArgs = th.args
	}

	// Enum variants (`Color.Red`, `Shape.Rect`).
	if item != nil && item.Kind == types.KindEnum {
		if ed, ok := item.Decl.(*types.EnumDecl); ok {
			dispGens := ed.Generics
			if len(instArgs) > 0 {
				dispGens = ctxGens
			}
			for _, v := range ed.Variants {
				vname := s.w.in.Str(v.Name)
				detail := s.variantDetail(v, instArgs, dispGens)
				ins := vname
				isSnip := false
				if len(v.Fields) > 0 {
					ins = vname + "($0)"
					isSnip = true
				}
				col.add(CompletionHit{
					Label:      vname,
					Kind:       CompVariant,
					Detail:     detail,
					DocLines:   s.extractDocLines(v.Span, s.isStdItem(item)),
					InsertText: ins,
					IsSnippet:  isSnip,
					SortGroup:  1,
					Subject:    s.w.in.Str(item.Name) + "." + vname,
				})
			}
		}
	}

	// Associated & static methods (and impl methods via UFCS).
	if t != types.NoType && t != types.Poison {
		s.addTypeMethods(col, curMod, t, instArgs, ctxGens, true)
	}
}

func (s *Session) completeValueMembers(col *compCollector, curMod *modNode, recvT types.TypeID, ctxGens []types.GenericParam) {
	// Deref ONLY &T and mut T — NEVER strip ?T or E!T!
	dt := s.derefType(recvT)
	ty := s.w.tab.Get(dt)
	switch ty.Kind {
	case types.KOptional:
		elemStr := s.w.tab.TypeString(ty.Elem, ctxGens)
		col.add(CompletionHit{
			Label:      "IsSome",
			Kind:       CompMethod,
			Detail:     "IsSome(): bool",
			DocLines:   []string{"Returns true when the optional holds a value."},
			InsertText: "IsSome()",
			SortGroup:  1,
		})
		col.add(CompletionHit{
			Label:      "IsNone",
			Kind:       CompMethod,
			Detail:     "IsNone(): bool",
			DocLines:   []string{"Returns true when the optional is none."},
			InsertText: "IsNone()",
			SortGroup:  1,
		})
		col.add(CompletionHit{
			Label:      "Must",
			Kind:       CompMethod,
			Detail:     "Must(): " + elemStr,
			DocLines:   []string{"Unwraps the optional value or panics if none."},
			InsertText: "Must()",
			SortGroup:  1,
		})
		return

	case types.KErrorUnion:
		elemStr := s.w.tab.TypeString(ty.Elem, ctxGens)
		col.add(CompletionHit{
			Label:      "Must",
			Kind:       CompMethod,
			Detail:     "Must(): " + elemStr,
			DocLines:   []string{"Unwraps the ok value or panics on error."},
			InsertText: "Must()",
			SortGroup:  1,
		})
		return

	case types.KRecord:
		for _, f := range ty.Fields {
			fname := s.w.in.Str(f.Name)
			col.add(CompletionHit{
				Label:     fname,
				Kind:      CompField,
				Detail:    s.w.tab.TypeString(f.Type, ctxGens),
				SortGroup: 1,
			})
		}
		return

	case types.KParam:
		pidx := int(ty.Index)
		if pidx >= 0 && pidx < len(ctxGens) {
			for _, bd := range ctxGens[pidx].Bounds {
				if bd.Kind == types.BoundInterface && bd.Item != types.NoItem {
					s.addInterfaceMethods(col, s.w.items.Get(bd.Item), bd.Args, dt, ctxGens, 2)
				}
			}
		}
		return

	case types.KErrorSet:
		// Single concrete error type: expose its fields and synthesized Format!
		if eid := singleError(s.w.tab, ty.Errors); eid != types.NoItem {
			it := s.w.items.Get(eid)
			if ed, ok := it.Decl.(*types.ErrorDecl); ok {
				for _, fd := range ed.Fields {
					fname := s.w.in.Str(fd.Name)
					col.add(CompletionHit{
						Label:     fname,
						Kind:      CompField,
						Detail:    s.w.tab.TypeString(fd.Type, ctxGens),
						DocLines:  s.extractDocLines(fd.Span, s.isStdItem(it)),
						SortGroup: 1,
						Subject:   s.w.in.Str(it.Name) + "." + fname,
					})
				}
			}
		}
		col.add(CompletionHit{
			Label:      "Format",
			Kind:       CompMethod,
			Detail:     "Format(&self, w: mut Writer): WriteError!void  (impl Format)",
			DocLines:   []string{"Formats the error into w (provided by the compiler)."},
			InsertText: "Format($0)",
			IsSnippet:  true,
			SortGroup:  3,
		})
		return

	case types.KSlice, types.KMutSlice, types.KArray, types.KStr:
		col.add(CompletionHit{
			Label:      "Len",
			Kind:       CompMethod,
			Detail:     "Len(): int",
			DocLines:   []string{"Returns the number of elements (or bytes for str)."},
			InsertText: "Len()",
			SortGroup:  1,
		})
	}

	// Unwrap named type (including user aliases) for fields, direct methods, and impl methods.
	var instArgs []types.GenericArg
	if id, args, ok := s.unwrapNamedType(dt); ok {
		instArgs = args
		it := s.w.items.Get(id)
		if it.Kind == types.KindInterface {
			s.addInterfaceMethods(col, it, instArgs, dt, ctxGens, 2)
			return
		}
		// Struct/Error fields with substituted generic types.
		sameMod := curMod != nil && curMod.mod != nil && it.Module == curMod.mod.ID
		dispGens := itemGenerics(it)
		if len(instArgs) > 0 {
			dispGens = ctxGens
		}
		for _, fd := range fieldsOfDecl(it, -1) {
			if !sameMod && !fd.Exported {
				continue
			}
			ft := fd.Type
			if len(instArgs) > 0 {
				ft = s.substType(ft, instArgs, types.NoType)
			}
			fname := s.w.in.Str(fd.Name)
			col.add(CompletionHit{
				Label:     fname,
				Kind:      CompField,
				Detail:    s.w.tab.TypeString(ft, dispGens),
				DocLines:  s.extractDocLines(fd.Span, s.isStdItem(it)),
				SortGroup: 1,
				Subject:   s.w.in.Str(it.Name) + "." + fname,
			})
		}
	}

	// Direct methods + impl/interface methods via Checker.Members.
	s.addTypeMethods(col, curMod, dt, instArgs, ctxGens, false)
}

func (s *Session) addTypeMethods(col *compCollector, curMod *modNode, t types.TypeID, instArgs []types.GenericArg, ctxGens []types.GenericParam, staticCtx bool) {
	// Unwrap alias if needed before querying Checker.Members.
	targetT := t
	if id, args, ok := s.unwrapNamedType(t); ok {
		targetT = s.w.tab.Named(id, args)
		if len(instArgs) == 0 {
			instArgs = args
		}
	}
	var curModID types.ModuleID
	if curMod != nil && curMod.mod != nil {
		curModID = curMod.mod.ID
	}
	for _, mb := range s.w.sem5.chk.Members(targetT) {
		if mb.Kind != checker.MemberFunc && mb.Kind != checker.MemberImplMethod {
			continue
		}
		if mb.Item == types.NoItem {
			continue
		}
		it := s.w.items.Get(mb.Item)
		fd, ok := it.Decl.(*types.FuncDecl)
		if !ok {
			continue
		}
		if mb.Kind == checker.MemberFunc && curModID != types.NoModule && it.Module != curModID && !it.Exported {
			continue
		}
		hasSelf := fd.Sig.Receiver != types.NoReceiver
		if !staticCtx && !hasSelf {
			continue
		}
		mname := s.w.in.Str(it.Name)
		sigLine := s.substSigLine(mname, &fd.Sig, instArgs, targetT, ctxGens)
		group := 2
		if staticCtx && !hasSelf {
			group = 1
		}
		if mb.Kind == checker.MemberImplMethod {
			group = 3
			if it.Owner != types.NoItem {
				if imd, ok := s.w.items.Get(it.Owner).Decl.(*types.ImplDecl); ok && imd.Bound.Kind == types.BoundInterface && imd.Bound.Item != types.NoItem {
					sigLine += "  (impl " + s.w.in.Str(s.w.items.Get(imd.Bound.Item).Name) + ")"
				}
			}
		}
		ins, isSnip := callInsertText(mname, &fd.Sig, !staticCtx && hasSelf)
		subj := mname
		if own := s.ownerName(it); own != "" {
			subj = own + "." + mname
		}
		col.add(CompletionHit{
			Label:      mname,
			Kind:       CompMethod,
			Detail:     sigLine,
			DocLines:   s.extractDocLines(it.Span, s.isStdItem(it)),
			InsertText: ins,
			IsSnippet:  isSnip,
			SortGroup:  group,
			Subject:    subj,
		})
	}
}

func (s *Session) addInterfaceMethods(col *compCollector, ifaceIt *types.Item, args []types.GenericArg, selfT types.TypeID, ctxGens []types.GenericParam, group int) {
	id, ok := ifaceIt.Decl.(*types.InterfaceDecl)
	if !ok {
		return
	}
	iname := s.w.in.Str(ifaceIt.Name)
	for i := range id.Methods {
		ms := &id.Methods[i]
		mname := s.w.in.Str(ms.Name)
		sigLine := s.substSigLine(mname, ms, args, selfT, ctxGens) + "  (" + iname + ")"
		ins, isSnip := callInsertText(mname, ms, ms.Receiver != types.NoReceiver)
		col.add(CompletionHit{
			Label:      mname,
			Kind:       CompMethod,
			Detail:     sigLine,
			DocLines:   s.extractDocLines(ms.Span, s.isStdItem(ifaceIt)),
			InsertText: ins,
			IsSnippet:  isSnip,
			SortGroup:  group,
			Subject:    iname + "." + mname,
		})
	}
}

func callInsertText(name string, sig *types.Signature, skipSelf bool) (string, bool) {
	params := len(sig.Params)
	if skipSelf && params > 0 {
		params--
	}
	if params == 0 {
		return name + "()", false
	}
	return name + "($0)", true
}

// completeLeadingDot completes enum variants after a leading `.` using the
// expected type at the cursor (match arm, call/ctor arg, bind, assign, return).
func (s *Session) completeLeadingDot(col *compCollector, m *modNode, fi *resolve.FileInfo, b *checker.Body, unitID types.ItemID, chain []ast.Node) bool {
	exp := types.NoType
	for i := len(chain) - 1; i > 0 && b != nil; i-- {
		ve, ok := chain[i].(*ast.VariantExpr)
		if !ok {
			continue
		}
		// check types an unknown variant as the enum its place expects.
		n := ast.Node(ve)
		if ce, ok := chain[i-1].(*ast.CallExpr); ok && ce.Fun == ast.Expr(ve) {
			n = ce
		}
		exp, _, _ = s.bodyLookup(b, n.ID())
		break
	}
	if exp == types.NoType || exp == types.Poison {
		exp = s.expectedTypeAt(m, fi, b, unitID, chain)
	}
	if exp == types.NoType || exp == types.Poison {
		return false
	}
	id, args, ok := s.unwrapNamedType(s.derefType(exp))
	if !ok {
		return false
	}
	it := s.w.items.Get(id)
	ed, ok := it.Decl.(*types.EnumDecl)
	if !ok {
		return false
	}
	var ctxGens []types.GenericParam
	if b != nil {
		ctxGens = b.Generics
	}
	dispGens := ed.Generics
	if len(args) > 0 {
		dispGens = ctxGens
	}
	for _, v := range ed.Variants {
		vname := s.w.in.Str(v.Name)
		ins := vname
		isSnip := false
		if len(v.Fields) > 0 {
			ins = vname + "($0)"
			isSnip = true
		}
		col.add(CompletionHit{
			Label:      vname,
			Kind:       CompVariant,
			Detail:     s.variantDetail(v, args, dispGens),
			DocLines:   s.extractDocLines(v.Span, s.isStdItem(it)),
			InsertText: ins,
			IsSnippet:  isSnip,
			SortGroup:  0,
			Subject:    s.w.in.Str(it.Name) + "." + vname,
		})
	}
	return len(col.hits) > 0
}

func (s *Session) variantDetail(v types.VariantDecl, instArgs []types.GenericArg, dispGens []types.GenericParam) string {
	vname := s.w.in.Str(v.Name)
	if len(v.Fields) == 0 {
		return vname
	}
	parts := make([]string, len(v.Fields))
	for i, f := range v.Fields {
		ft := f.Type
		if len(instArgs) > 0 {
			ft = s.substType(ft, instArgs, types.NoType)
		}
		parts[i] = s.w.in.Str(f.Name) + ": " + s.w.tab.TypeString(ft, dispGens)
	}
	return vname + "(" + strings.Join(parts, ", ") + ")"
}

// completeConstruct completes unwritten fields (with shorthand when a matching
// local is in scope) and `..zero` inside a struct/variant/error constructor.
func (s *Session) completeConstruct(col *compCollector, m *modNode, fi *resolve.FileInfo, b *checker.Body, unitID types.ItemID, chain []ast.Node, off uint32, afterDotDot bool) bool {
	var ce *ast.CallExpr
	for i := len(chain) - 1; i >= 0; i-- {
		if c, ok := chain[i].(*ast.CallExpr); ok {
			ce = c
			break
		}
	}
	if ce == nil {
		return false
	}
	itemID, varIdx, instArgs, ok := s.ctorTargetForCall(fi, b, ce)
	if !ok {
		return false
	}
	it := s.w.items.Get(itemID)
	fields := fieldsOfDecl(it, varIdx)
	if len(fields) == 0 {
		return false
	}

	written := map[string]bool{}
	for _, a := range ce.Args {
		if a.Name != nil {
			written[s.w.in.Str(a.Name.Name)] = true
		} else if id, ok := a.Value.(*ast.Ident); ok {
			written[s.w.in.Str(id.Name)] = true
		}
	}

	locals := map[string]bool{}
	for _, l := range s.inScopeLocals(m, fi, b, unitID, off) {
		locals[l.name] = true
	}

	var ctxGens []types.GenericParam
	if b != nil {
		ctxGens = b.Generics
	}
	dispGens := itemGenerics(it)
	if len(instArgs) > 0 {
		dispGens = ctxGens
	}
	sameMod := m != nil && m.mod != nil && it.Module == m.mod.ID
	env := s.w.sem5.chk.NewEnv(dispGens)

	unwrittenCount := 0
	allUnwrittenZero := true
	for _, fd := range fields {
		fname := s.w.in.Str(fd.Name)
		if written[fname] {
			continue
		}
		unwrittenCount++
		ft := fd.Type
		if len(instArgs) > 0 {
			ft = s.substType(ft, instArgs, types.NoType)
		}
		if !s.isZeroValid(env, dispGens, ft, map[types.TypeID]bool{}) {
			allUnwrittenZero = false
		}
		if afterDotDot {
			continue
		}
		if !sameMod && !fd.Exported && varIdx < 0 {
			continue
		}
		ftStr := s.w.tab.TypeString(ft, dispGens)
		docs := s.extractDocLines(fd.Span, s.isStdItem(it))
		if locals[fname] {
			col.add(CompletionHit{
				Label:       fname,
				Kind:        CompField,
				Detail:      fname + ": " + ftStr + "  (shorthand)",
				DocLines:    docs,
				InsertText:  fname,
				SortGroup:   0,
				IsShorthand: true,
			})
			col.add(CompletionHit{
				Label:      fname + ":",
				Kind:       CompField,
				Detail:     fname + ": " + ftStr,
				DocLines:   docs,
				InsertText: fname + ": ",
				SortGroup:  0,
			})
		} else {
			col.add(CompletionHit{
				Label:      fname,
				Kind:       CompField,
				Detail:     fname + ": " + ftStr,
				DocLines:   docs,
				InsertText: fname + ": ",
				SortGroup:  0,
			})
		}
	}

	if unwrittenCount > 0 && allUnwrittenZero && !ce.RestZero {
		ins := "..zero"
		lbl := "..zero"
		if afterDotDot {
			ins = "zero"
			lbl = "zero"
		}
		col.add(CompletionHit{
			Label:      lbl,
			Kind:       CompKeyword,
			Detail:     "zero-initialize omitted fields",
			DocLines:   []string{"Fills all omitted fields with their zero values (all omitted fields are Zero-valid)."},
			InsertText: ins,
			SortGroup:  1,
		})
	}
	return true
}

// completeScope emits locals, params, self/Self, generic type params, current
// module items, file imports, prelude items, primitives, universe builtins &
// bounds, and auto-importable exports from other modules.
func (s *Session) completeScope(col *compCollector, m *modNode, fi *resolve.FileInfo, b *checker.Body, unitID types.ItemID, off uint32, partial string, afterCtor bool) {
	base := 1
	if afterCtor {
		base = 3
	}

	// 1. In-scope locals & params (including `self`).
	for _, l := range s.inScopeLocals(m, fi, b, unitID, off) {
		k := CompVariable
		if l.isParam {
			k = CompParam
		}
		det := l.typeStr
		if l.isVar && det != "" {
			det = "var " + det
		}
		col.add(CompletionHit{
			Label:     l.name,
			Kind:      k,
			Detail:    det,
			SortGroup: base,
		})
	}

	// 2. Enclosing generic type parameters (`T`, `const N`) and `Self`.
	if b != nil {
		for _, gp := range b.Generics {
			gname := s.w.in.Str(gp.Name)
			det := "type parameter"
			if gp.Const {
				det = "const " + s.w.tab.TypeString(gp.Type, b.Generics)
			}
			col.add(CompletionHit{
				Label:     gname,
				Kind:      CompTypeParam,
				Detail:    det,
				SortGroup: base + 1,
			})
		}
	}
	if unitID != types.NoItem {
		it := s.w.items.Get(unitID)
		if it.Owner != types.NoItem {
			own := s.w.items.Get(it.Owner)
			if own.Kind == types.KindImpl || own.Kind == types.KindInterface {
				col.add(CompletionHit{Label: "Self", Kind: CompType, Detail: "implementing type", SortGroup: base + 1})
			}
		}
	}

	// 3. Current module items.
	if m != nil && m.mod != nil {
		for _, id := range m.mod.Items {
			it := s.w.items.Get(id)
			if !listedItem(s.w, it) || ownedItem(it) {
				continue
			}
			col.add(s.itemCompletion(it, base+2, ""))
		}
	}

	// 4. File imports.
	imported := map[types.ModuleID]bool{}
	if m != nil && m.mod != nil {
		imported[m.mod.ID] = true
	}
	if fi != nil {
		for _, imp := range fi.Imports {
			if imp.Module == types.NoModule {
				continue
			}
			imported[imp.Module] = true
			name := s.w.in.Str(imp.Name)
			modPath := ""
			if tm := s.w.items.Module(imp.Module); tm != nil {
				modPath = tm.Path
			}
			col.add(CompletionHit{
				Label:     name,
				Kind:      CompModule,
				Detail:    "module " + modPath,
				SortGroup: base + 2,
			})
		}
	}

	// 5. Prelude items (`std.core`).
	for _, pm := range s.allMods() {
		if pm.mod == nil || pm.path != "std.core" {
			continue
		}
		imported[pm.mod.ID] = true
		for _, id := range pm.mod.Items {
			it := s.w.items.Get(id)
			if !listedItem(s.w, it) || ownedItem(it) || !it.Exported {
				continue
			}
			col.add(s.itemCompletion(it, base+3, ""))
		}
	}

	// 6. Primitive types.
	for _, prim := range mkPrimitives {
		col.add(CompletionHit{
			Label:     prim,
			Kind:      CompType,
			Detail:    "primitive type",
			SortGroup: base + 4,
		})
	}

	// 7. Universe builtins, bounds, literals, and statement keywords.
	for _, u := range mkUniverseCompletions {
		col.add(CompletionHit{
			Label:      u.label,
			Kind:       u.kind,
			Detail:     u.detail,
			DocLines:   []string{u.doc},
			InsertText: u.insert,
			IsSnippet:  u.snippet,
			SortGroup:  base + 4,
		})
	}
	for _, kw := range mkScopeKeywords {
		col.add(CompletionHit{
			Label:     kw,
			Kind:      CompKeyword,
			Detail:    "keyword",
			SortGroup: base + 5,
		})
	}

	// 8. Auto-importable exports from other workspace & loaded std modules.
	if len(partial) >= 2 {
		low := strings.ToLower(partial)
		for _, om := range s.allMods() {
			if om.mod == nil || imported[om.mod.ID] || isStdInternal(om.path) {
				continue
			}
			for _, id := range om.mod.Items {
				it := s.w.items.Get(id)
				if !listedItem(s.w, it) || ownedItem(it) || !it.Exported {
					continue
				}
				name := s.w.in.Str(it.Name)
				if !strings.HasPrefix(strings.ToLower(name), low) {
					continue
				}
				col.add(s.itemCompletion(it, base+5, om.path))
			}
		}
	}
}

func (s *Session) completeImport(prefix string) []CompletionHit {
	seen := map[string]bool{}
	var out []CompletionHit
	addMod := func(modPath string, isStd bool) {
		if modPath == "" || seen[modPath] {
			return
		}
		if prefix != "" && !strings.HasPrefix(modPath, prefix) {
			return
		}
		seen[modPath] = true
		det := "module"
		if isStd {
			det = "standard library module"
		}
		out = append(out, CompletionHit{
			Label:     modPath,
			Kind:      CompModule,
			Detail:    det,
			SortGroup: 1,
		})
	}
	for _, mod := range StdModuleListFor(s.cfg.Target) {
		addMod(mod, true)
	}
	for _, m := range s.nonStdMods() {
		if m.path != "" && m.path != "main" {
			addMod(m.path, false)
		}
	}
	slices.SortFunc(out, func(a, b CompletionHit) int { return cmp.Compare(a.Label, b.Label) })
	return out
}

func (s *Session) itemCompletion(it *types.Item, group int, autoImport string) CompletionHit {
	name := s.w.in.Str(it.Name)
	kind := CompType
	detail := it.Kind.String() + " " + name
	ins := name
	isSnip := false
	switch it.Kind {
	case types.KindStruct:
		kind = CompStruct
	case types.KindEnum:
		kind = CompEnum
	case types.KindError:
		kind = CompStruct
	case types.KindInterface:
		kind = CompInterface
	case types.KindAlias:
		kind = CompType
		if ad, ok := it.Decl.(*types.AliasDecl); ok && ad.Type != types.NoType {
			detail = "type " + name + " = " + s.w.tab.TypeString(ad.Type, ad.Generics)
		}
	case types.KindConst:
		kind = CompConst
		if cd, ok := it.Decl.(*types.ConstDecl); ok && cd.Type != types.NoType {
			detail = "const " + name + ": " + s.w.tab.TypeString(cd.Type, nil)
		}
	case types.KindGlobal:
		kind = CompVariable
		if gd, ok := it.Decl.(*types.GlobalDecl); ok && gd.Type != types.NoType {
			detail = "var " + name + ": " + s.w.tab.TypeString(gd.Type, nil)
		}
	case types.KindFunc:
		kind = CompFunction
		if fd, ok := it.Decl.(*types.FuncDecl); ok {
			detail = strings.TrimPrefix(s.substSigLine(name, &fd.Sig, nil, types.NoType, fd.Sig.Generics), "export ")
			ins, isSnip = callInsertText(name, &fd.Sig, false)
		}
	}
	if autoImport != "" {
		detail += "  (import " + autoImport + ")"
	}
	return CompletionHit{
		Label:            name,
		Kind:             kind,
		Detail:           detail,
		DocLines:         s.extractDocLines(it.Span, s.isStdItem(it)),
		InsertText:       ins,
		IsSnippet:        isSnip,
		SortGroup:        group,
		Subject:          name,
		AutoImportModule: autoImport,
	}
}

var mkScopeKeywords = []string{
	"return", "break", "continue", "var", "const",
	"if", "else", "for", "in", "match",
	"defer", "onerr", "fail", "try", "scope",
	"go", "unsafe", "mut", "fn", "is",
}

var mkPrimitives = []string{
	"bool", "char", "f32", "f64",
	"i8", "i16", "i32", "i64", "int",
	"never", "str",
	"u8", "u16", "u32", "u64", "uint",
	"void",
}

var mkUniverseCompletions = []struct {
	label, detail, doc, insert string
	kind                       CompletionKind
	snippet                    bool
}{
	{"Zero", "Zero[T: Zero](): T  /  bound", "Built-in zero constructor and Zero-validity bound.", "Zero[$1]()", CompFunction, true},
	{"Cast", "Cast[T](x): T", "Lossless numeric or representation conversion.", "Cast[$1]($0)", CompFunction, true},
	{"Trunc", "Trunc[T](x): T", "Truncating numeric conversion.", "Trunc[$1]($0)", CompFunction, true},
	{"SizeOf", "SizeOf[T](): int", "Compile-time byte size of type T.", "SizeOf[$1]()", CompFunction, true},
	{"AlignOf", "AlignOf[T](): int", "Compile-time byte alignment of type T.", "AlignOf[$1]()", CompFunction, true},
	{"Assert", "Assert(cond: bool, msg?: str)", "Panics when cond is false.", "Assert($0)", CompFunction, true},
	{"Panic", "Panic(msg: str): never", "Aborts execution immediately.", "Panic($0)", CompFunction, true},
	{"EvalArena", "EvalArena(): &Arena", "Compile-time evaluation arena.", "EvalArena()", CompFunction, false},
	{"Target", "Target", "Compile-time target descriptor (os, arch, pointer_bytes, ...).", "Target", CompConst, false},
	{"Plain", "bound Plain", "Built-in bound for plain (copyable, no destructor) types.", "Plain", CompInterface, false},
	{"Send", "bound Send", "Built-in bound for types safe to move across threads.", "Send", CompInterface, false},
	{"Share", "bound Share", "Built-in bound for types safe to share across threads via &T.", "Share", CompInterface, false},
	{"Freeze", "bound Freeze", "Built-in bound for types safe to freeze immutably.", "Freeze", CompInterface, false},
	{"Fields", "bound Fields[B]", "Built-in bound requiring every field to satisfy bound B.", "Fields[$0]", CompInterface, true},
	{"some", "some(x): ?T", "Constructs a present optional value.", "some($0)", CompKeyword, true},
	{"none", "none: ?T", "Constructs an absent optional value.", "none", CompKeyword, false},
	{"true", "true: bool", "Boolean true literal.", "true", CompKeyword, false},
	{"false", "false: bool", "Boolean false literal.", "false", CompKeyword, false},
}
