// Why: Compiler-backed LSP features eliminate lexical guesswork on stdlib and
// user code, handling generics, impl/interface dispatch, field shorthand,
// ..zero, ?T / E!T members, flows, and exact scoping cleanly without importing
// internal syntax/ast/resolve/check packages.
//
// What: Bridge helpers translating driver.Session's AST-free DTOs (SymbolAt,
// ImplementationsAt, ReferencesAt, CompletionsAtWithText, SignatureAtWithText,
// SemanticTokensForFile) into LSP responses.
//
// How: Queries r.exact / r.full (kept hot for open buffers via openRootKeep)
// with toChecked / fromChecked offset mapping, and falls back to lexical
// handlers only when a file has no retained compiler semantics.

package lsp

import (
	"fmt"
	"path/filepath"
	"sort"
	"strings"

	"mk/internal/driver"
	"mk/internal/source"
)

// Additional LSP 3.17 CompletionItemKind values beyond protocol.go's core set.
const (
	complFunction   = 3
	complVariable   = 6
	complInterface  = 8
	complEnum       = 13
	complEnumMember = 20
	complConstant   = 21
	complTypeParam  = 25
)

// symbolAtCursor resolves the compiler-exact symbol at editor byte offset off.
func (s *Server) symbolAtCursor(r *root, f srcFile, off int) (driver.SymbolHit, *exact, bool) {
	for _, x := range []*exact{r.exact, r.full} {
		sf := x.fileOfKey(f.path)
		if sf == nil {
			continue
		}
		coff, ok := toChecked(sf.Text, f.text.s, off)
		if !ok {
			continue
		}
		if hit, ok := x.sess.SymbolAt(sf.Path, uint32(coff)); ok {
			return hit, x, true
		}
	}
	return driver.SymbolHit{}, nil, false
}

// exactSpanLoc converts a driver source.Position pair to an LSP Location.
func (s *Server) exactSpanLoc(r *root, x *exact, start, end source.Position) (Location, bool) {
	if !start.IsValid() {
		return Location{}, false
	}
	if x != nil && x.sm != nil {
		if loc, ok := s.exactLoc(r, x, start, end, 0); ok {
			return loc, true
		}
	}
	path := s.absPath(r, start.Path)
	if path == "" {
		return Location{}, false
	}
	f, ok := s.fileOf(path)
	if !ok {
		return Location{}, false
	}
	u8 := s.utf8.Load()
	// Compiler source.Position is already BOM-stripped (1-based line, 1-based UTF-8 byte col).
	a := f.text.normOff(max(0, int(start.Line)-1), max(0, int(start.Col)-1))
	b := a
	if end.IsValid() && end.Path == start.Path {
		b = f.text.normOff(max(0, int(end.Line)-1), max(0, int(end.Col)-1))
	}
	if b < a {
		b = a
	}
	return Location{URI: s.uriOf(path), Range: f.text.span(a, b, u8)}, true
}

// compilerHover renders clean Markdown hover from driver.SymbolAt: code
// signature inside ```mk``` (with zero /// comments) and untruncated doc prose
// plus kind/facts, loans, flows, errors, layout, and members outside the fence.
func (s *Server) compilerHover(r *root, c cursor, off int) (hover, bool) {
	hit, x, ok := s.symbolAtCursor(r, c.f, off)
	if !ok {
		return hover{}, false
	}
	// Let keywordHover + keywordContext own universe keywords/primitives when not
	// a user/std symbol, except Zero (which we show rich hover for!).
	if hit.Kind == driver.SymBuiltin && hit.ItemKind == "prim" {
		return hover{}, false
	}
	if hit.Kind == driver.SymBuiltin && hit.ItemKind == "universe" && hit.Name != "Zero" {
		return hover{}, false
	}
	// Let importHover handle module imports if SymbolAt gave a minimal module hit.
	if hit.Kind == driver.SymModule && hit.SigText == "" {
		return hover{}, false
	}

	u8 := s.utf8.Load()
	t := c.ct[c.i]
	rng := c.f.text.span(t.Start, t.End, u8)

	var codeLines []string
	sig := strings.TrimSpace(hit.SigText)
	if sig != "" {
		codeLines = append(codeLines, sig)
	}
	for _, ct := range hit.Contracts {
		codeLines = append(codeLines, ct)
	}
	if hit.IsProvided && hit.ImplIface != "" && hit.Owner != "" {
		codeLines = append(codeLines, fmt.Sprintf("impl %s for %s (provided by the compiler)", hit.ImplIface, hit.Owner))
	}
	isType := hit.ItemKind == "struct" || hit.ItemKind == "enum" || hit.ItemKind == "error" || hit.ItemKind == "interface" || hit.ItemKind == "alias"
	isRef := strings.HasPrefix(hit.TypeText, "&") || strings.HasPrefix(hit.TypeText, "mut ")
	if isType && hit.KindFact != "" {
		codeLines = append(codeLines, hit.Name+" is "+hit.KindFact)
		codeLines = append(codeLines, hit.KindWhy...)
	} else if (hit.Kind == driver.SymLocal || hit.Kind == driver.SymParam) && !isRef && hit.KindFact != "" {
		if base := baseType(hit.TypeText); base != "" && !primTypes[base] {
			codeLines = append(codeLines, base+" is "+hit.KindFact)
			codeLines = append(codeLines, hit.KindWhy...)
		}
	}

	var b strings.Builder
	if len(codeLines) > 0 {
		code := strings.Join(codeLines, "\n")
		fence := markdownFence(code)
		b.WriteString(fence + "mk\n")
		b.WriteString(code)
		b.WriteString("\n" + fence)
	}

	addPara := func(p string) {
		p = strings.TrimSpace(p)
		if p == "" {
			return
		}
		if b.Len() > 0 {
			b.WriteString("\n\n")
		}
		b.WriteString(p)
	}

	// Clean Markdown prose documentation outside the code fence (never truncated!).
	if len(hit.DocLines) > 0 {
		addPara(strings.Join(hit.DocLines, "\n"))
	}

	// Field shorthand note (`Point(x)` initializes field `Point.x` from local `x`).
	if hit.IsFieldShorthand && hit.OwnerType != "" {
		ft := hit.FieldType
		if ft == "" {
			ft = hit.TypeText
		}
		addPara(fmt.Sprintf("Initializes field `%s.%s: %s` (field shorthand).", hit.OwnerType, hit.Name, ft))
	}

	// Field owner context (matching probe_named_test expectations).
	if hit.Kind == driver.SymField && hit.Owner != "" {
		if hit.DeclPos.IsValid() {
			if p := s.absPath(r, hit.DeclPos.Path); p != "" {
				if df, ok := s.fileOf(p); ok {
					line := df.text.line(max(0, int(hit.DeclPos.Line)-1))
					if strings.Contains(line, "error ") {
						addPara("Payload of `error " + hit.Owner + "`")
					} else {
						ownerLbl := hit.OwnerType
						if ownerLbl == "" {
							ownerLbl = hit.Owner
						}
						addPara("In `struct " + ownerLbl + "`")
					}
				}
			}
		} else {
			addPara("In `" + hit.Owner + "`")
		}
	}

	// Mutability note for `var` bindings/parameters.
	if hit.IsVar {
		addPara("Mutable (`var`).")
	}

	// Type facts summary (Zero, Send, Share, Freeze).
	if hit.Facts != "" && !isRef {
		addPara("**Facts:** `" + hit.Facts + "`")
	}

	// Loan / lifetime note (compiler LifetimeReport + localLoan + mut/ref param notes).
	if hit.LifetimeNote != "" {
		addPara(hit.LifetimeNote)
	} else if hit.Kind == driver.SymLocal && isRef {
		a, b := itemOf(c.f.text.s, c.ct, c.i)
		if at, ok := localDecl(c.f.text.s, c.ct, a, b, c.ct[c.i].End, c.name); ok {
			if src := localLoan(c.f.text.s, c.ct, tokenIndex(c.ct, at), hit.TypeText); src != "" {
				addPara("Holds a loan from `" + src + "`.")
			}
		}
	} else if hit.Kind == driver.SymParam {
		if strings.HasPrefix(hit.TypeText, "mut ") {
			addPara("A `mut` loan the caller passes for the duration of this call.")
		} else if strings.HasPrefix(hit.TypeText, "&") {
			addPara("A shared `&` loan the caller passes for the duration of this call.")
		}
	}

	// Flows (`from` / `into` / `ends`).
	if len(hit.Flows) > 0 {
		addPara("**Flows:** `" + strings.Join(hit.Flows, "; ") + "`")
	}

	// Resolved error set.
	if len(hit.Errors) > 0 {
		addPara("**Errors:** `" + strings.Join(hit.Errors, " | ") + "`")
	}

	// Module line.
	if hit.Module != "" {
		addPara("*module* `" + hit.Module + "`")
	}

	// Layout & members for type declarations.
	if isType {
		if hit.Layout != "" {
			addPara("**Layout:** " + hit.Layout)
		}
		if len(hit.Members) > 0 {
			limit := len(hit.Members)
			if limit > maxMembers {
				limit = maxMembers
			}
			var mb strings.Builder
			memCode := strings.Join(hit.Members[:limit], "\n")
			if len(hit.Members) > limit {
				memCode += fmt.Sprintf("\n// ... and %d more", len(hit.Members)-limit)
			}
			fence := markdownFence(memCode)
			mb.WriteString("**Members**\n\n" + fence + "mk\n")
			mb.WriteString(memCode)
			mb.WriteString("\n" + fence)
			addPara(mb.String())
		}
		if hit.ItemKind == "error" && hit.DeclPos.IsValid() {
			if dp := s.absPath(r, hit.DeclPos.Path); dp != "" {
				if es := s.errorSetsMD(dp, hit.Name); es != "" {
					b.WriteString(es)
				}
			}
		}
	}

	// Type summary for locals, params, and fields whose type is a user/std struct/enum.
	if (hit.Kind == driver.SymLocal || hit.Kind == driver.SymParam || hit.Kind == driver.SymField) && hit.TypeText != "" {
		if sum := s.typeSummary(c, hit.TypeText); sum != "" {
			b.WriteString(sum)
		}
	}

	// Library surface reference & receiver context for items, methods, and builtins.
	if hit.Kind == driver.SymItem || hit.Kind == driver.SymMethod || hit.Kind == driver.SymImplMethod || (hit.Kind == driver.SymBuiltin && afterDot(c)) {
		owner := hit.Owner
		if owner == "" && hit.Kind == driver.SymBuiltin && hit.Name == "Len" {
			if rt, ok := s.recvTypeName(r, c, x); ok {
				owner = rt
			}
		}
		var cands []string
		shortMod := lastSegment(hit.Module)
		if owner != "" {
			// A module can reuse a prelude receiver name. Try the
			// precise reference before its unqualified spelling.
			if shortMod != "" {
				cands = append(cands, shortMod+"."+owner+"."+hit.Name)
			}
			cands = append(cands, owner+"."+hit.Name)
		}
		if shortMod != "" {
			cands = append(cands, shortMod+"."+hit.Name)
		}
		cands = append(cands, hit.Name)
		var d surfaceDoc
		surfaced := false
		for _, cand := range cands {
			if sd, ok := surfaceFor(cand); ok {
				// A short name can belong to a different module when
				// the reference lists only one of two namesakes.
				if sd.Module != "" && hit.Module != "" && sd.Module != hit.Module {
					continue
				}
				d, surfaced = sd, true
				break
			}
		}
		if surfaced {
			addPara(surfaceMarkdown(d))
		}
		if hit.Kind != driver.SymItem && (owner != "" || afterDot(c)) {
			if ctx := s.methodContextOpt(c, owner, hit.Name, !surfaced && hit.Module == ""); ctx != "" {
				b.WriteString(ctx)
			}
		}
	}

	return hover{Contents: markupContent{Kind: "markdown", Value: b.String()}, Range: &rng}, true
}

func (s *Server) recvTypeName(r *root, c cursor, x *exact) (string, bool) {
	if c.i < 2 || word(c.f.text.s, c.ct, c.i-1) != "." {
		return "", false
	}
	if t, ok := s.typeAt(c.f, c.ct[c.i-2].End); ok {
		t = strings.TrimPrefix(strings.TrimPrefix(t, "&"), "mut ")
		if strings.HasPrefix(t, "[]") || strings.HasPrefix(t, "mut []") {
			return "Slice", true
		}
		if t == "str" {
			return "str", true
		}
		return baseType(t), true
	}
	return "", false
}

// compilerDef returns the compiler-exact definition Location for off.
func (s *Server) compilerDef(r *root, f srcFile, off int) ([]Location, bool) {
	hit, x, ok := s.symbolAtCursor(r, f, off)
	if !ok || !hit.DeclPos.IsValid() {
		return nil, false
	}
	// Provided Format on an error has no source method line of its own; jump to
	// the error declaration cleanly.
	loc, ok := s.exactSpanLoc(r, x, hit.DeclPos, hit.DeclEnd)
	if !ok {
		return nil, false
	}
	return []Location{loc}, true
}

// compilerTypeDef returns the compiler-exact type definition Location for off,
// working on for/match/else bindings, chained fields, and instantiated generic
// fields (`Box[Point].val` -> `Point`).
func (s *Server) compilerTypeDef(r *root, f srcFile, off int) ([]Location, bool) {
	hit, x, ok := s.symbolAtCursor(r, f, off)
	if !ok || !hit.TypeDeclPos.IsValid() {
		return nil, false
	}
	loc, ok := s.exactSpanLoc(r, x, hit.TypeDeclPos, hit.TypeDeclEnd)
	if !ok {
		return nil, false
	}
	return []Location{loc}, true
}

// compilerImplementations returns compiler-exact interface <-> impl targets,
// including interface method call sites like `s.Area()`.
func (s *Server) compilerImplementations(r *root, f srcFile, off int) ([]Location, bool) {
	var tried []*exact
	if fx := s.fullExact(r); fx != nil {
		tried = append(tried, fx)
	}
	for _, x := range []*exact{r.exact, r.full} {
		if x != nil && (len(tried) == 0 || tried[0] != x) {
			tried = append(tried, x)
		}
	}
	for _, x := range tried {
		sf := x.fileOfKey(f.path)
		if sf == nil {
			continue
		}
		coff, ok := toChecked(sf.Text, f.text.s, off)
		if !ok {
			continue
		}
		hits, ok := x.sess.ImplementationsAt(sf.Path, uint32(coff))
		if !ok {
			continue
		}
		out := make([]Location, 0, len(hits))
		seen := map[Location]bool{}
		for _, h := range hits {
			if loc, ok := s.exactSpanLoc(r, x, h.DeclPos, h.DeclEnd); ok && !seen[loc] {
				seen[loc] = true
				out = append(out, loc)
			}
		}
		return out, true
	}
	return nil, false
}

// compilerRefs returns compiler-exact RefHits and the target SymbolHit.
// Local/single-file queries use r.exact (zero extra checks); cross-file queries
// use fullExact so every package module's syntax is searched.
func (s *Server) compilerRefs(r *root, f srcFile, off int, includeDecl, singleFile bool) ([]driver.RefHit, driver.SymbolHit, *exact, bool) {
	hit, x, ok := s.symbolAtCursor(r, f, off)
	if !ok {
		return nil, driver.SymbolHit{}, nil, false
	}
	isLocalScoped := hit.IsLocal || hit.Kind == driver.SymLabel || hit.Kind == driver.SymTypeParam || hit.Kind == driver.SymModule
	if !singleFile && !isLocalScoped {
		if fx := s.fullExact(r); fx != nil {
			x = fx
		}
	}
	sf := x.fileOfKey(f.path)
	if sf == nil {
		return nil, driver.SymbolHit{}, nil, false
	}
	coff, ok := toChecked(sf.Text, f.text.s, off)
	if !ok {
		return nil, driver.SymbolHit{}, nil, false
	}
	refs, ok := x.sess.ReferencesAt(sf.Path, uint32(coff), includeDecl)
	if !ok {
		return nil, driver.SymbolHit{}, nil, false
	}
	return refs, hit, x, true
}

// compilerHighlights returns Read/Write document highlights for the symbol at off.
func (s *Server) compilerHighlights(r *root, f srcFile, off int, docURI string) ([]documentHighlight, bool) {
	refs, _, x, ok := s.compilerRefs(r, f, off, true, true)
	if !ok || len(refs) == 0 {
		return nil, false
	}
	out := make([]documentHighlight, 0, len(refs))
	for _, rh := range refs {
		loc, ok := s.exactSpanLoc(r, x, rh.Pos, rh.End)
		if !ok || !sameURI(loc.URI, docURI) {
			continue
		}
		kind := int(rh.Access)
		if kind < 1 || kind > 3 {
			kind = 1
		}
		out = append(out, documentHighlight{Range: loc.Range, Kind: kind})
	}
	return out, true
}

// compilerPrepareRename validates whether the symbol at c can be renamed
// using compiler resolution.
func (s *Server) compilerPrepareRename(r *root, c cursor) (map[string]any, bool, error) {
	hit, x, ok := s.symbolAtCursor(r, c.f, c.ct[c.i].Start)
	if !ok {
		return nil, false, nil
	}
	if hit.Kind == driver.SymNone || hit.Kind == driver.SymBuiltin || hit.Kind == driver.SymModule {
		return nil, false, nil
	}
	if hit.DeclPos.IsValid() && strings.HasPrefix(hit.DeclPos.Path, "std/") && !s.isStdRoot(r) {
		return nil, true, fmt.Errorf("cannot rename %s: it is declared outside the package (std)", c.name)
	}
	owner := r
	var declLoc Location
	hasDeclLoc := false
	if hit.DeclPos.IsValid() && !hit.IsLocal {
		if loc, ok := s.exactSpanLoc(r, x, hit.DeclPos, hit.DeclEnd); ok {
			declLoc, hasDeclLoc = loc, true
			if !s.inRoot(r, loc.URI) {
				o, ok := s.pathDepRoot(r, loc.URI)
				if !ok {
					return nil, true, fmt.Errorf("cannot rename %s: it is declared outside the package (std, or a fetched or vendored dependency)", c.name)
				}
				owner = o
			}
		}
	}
	if hit.IsExported && !hit.IsLocal && hasDeclLoc {
		t := renameTarget{c: c, owner: owner, member: hit.Kind == driver.SymField || hit.Kind == driver.SymVariant || hit.Kind == driver.SymMethod || hit.Kind == driver.SymImplMethod}
		if err := s.renameDependants(&t, declLoc); err != nil {
			return nil, true, err
		}
	}
	tok := c.ct[c.i]
	return map[string]any{"range": c.f.text.span(tok.Start, tok.End, s.utf8.Load()), "placeholder": c.name}, true, nil
}

// compilerRenameChecked wraps compilerRename with collision safety checks so
// renaming a local or top-level item never silently shadows an existing name.
func (s *Server) compilerRenameChecked(r *root, c cursor, newName string) (workspaceEdit, bool, error) {
	off := c.ct[c.i].Start
	hit, x, ok := s.symbolAtCursor(r, c.f, off)
	if !ok || hit.Kind == driver.SymNone || hit.Kind == driver.SymBuiltin || hit.Kind == driver.SymModule {
		return workspaceEdit{}, false, nil
	}
	if hit.DeclPos.IsValid() && strings.HasPrefix(hit.DeclPos.Path, "std/") && !s.isStdRoot(r) {
		return workspaceEdit{}, true, fmt.Errorf("cannot rename %s: it is declared outside the package (std)", c.name)
	}
	owner := r
	if hit.DeclPos.IsValid() && !hit.IsLocal {
		if declPath := s.absPath(r, hit.DeclPos.Path); declPath != "" {
			declURI := s.uriOf(declPath)
			if !s.inRoot(r, declURI) {
				o, ok := s.pathDepRoot(r, declURI)
				if !ok {
					return workspaceEdit{}, true, fmt.Errorf("cannot rename %s: it is declared outside the package (std, or a fetched or vendored dependency)", c.name)
				}
				owner = o
			}
		}
	}
	text := c.f.text.s
	if hit.IsLocal {
		a, b := itemOf(text, c.ct, c.i)
		for k := a; k <= b; k++ {
			if word(text, c.ct, k) == newName {
				return workspaceEdit{}, true, fmt.Errorf("cannot rename %s to %s: %s is already used in %s", c.name, newName, newName, itemName(text, c.ct, a))
			}
		}
		if holesSpell(text, c.ct[a:b+1], newName) {
			return workspaceEdit{}, true, fmt.Errorf("cannot rename %s to %s: %s is already used in %s", c.name, newName, newName, itemName(text, c.ct, a))
		}
	} else if hit.Kind == driver.SymItem || hit.Kind == driver.SymError {
		if path := s.usesName([]*root{owner}, newName); path != "" {
			return workspaceEdit{}, true, fmt.Errorf("cannot rename %s to %s: %s already uses %s", c.name, newName, filepath.Base(path), newName)
		}
	} else if hit.Kind == driver.SymField || hit.Kind == driver.SymVariant || hit.Kind == driver.SymMethod || hit.Kind == driver.SymImplMethod {
		if msg := s.memberRenameCollision(owner, r, x, c, hit, newName); msg != "" {
			return workspaceEdit{}, true, fmt.Errorf("%s", msg)
		}
	}
	return s.compilerRename(r, c, newName)
}

// memberRenameCollision checks whether renaming a field, variant, method, or
// interface/impl method to newName collides with an existing sibling member
// on the owning type or interface (or any linked implementing type).
func (s *Server) memberRenameCollision(owner, r *root, x *exact, c cursor, hit driver.SymbolHit, newName string) string {
	if fx := s.fullExact(r); fx != nil {
		x = fx
	}
	if x == nil || x.sm == nil {
		return ""
	}
	owners := map[string]bool{}
	if hit.DeclPos.IsValid() {
		for _, it := range x.sess.Items(hit.DeclPos.Path) {
			if it.Def == hit.DeclPos && it.Owner != "" {
				owners[it.Owner] = true
			}
		}
	}
	if hit.Owner != "" && (hit.Kind != driver.SymField || len(owners) == 0) {
		owners[hit.Owner] = true
	}
	if hit.ImplIface != "" {
		owners[hit.ImplIface] = true
	}
	if hit.Kind == driver.SymMethod || hit.Kind == driver.SymImplMethod {
		if sf := x.fileOfKey(c.f.path); sf != nil {
			if coff, ok := toChecked(sf.Text, c.f.text.s, c.ct[c.i].Start); ok {
				if imps, ok := x.sess.ImplementationsAt(sf.Path, uint32(coff)); ok {
					for _, ih := range imps {
						if ih.Owner != "" {
							owners[ih.Owner] = true
						}
						if ih.ImplIface != "" {
							owners[ih.ImplIface] = true
						}
					}
				}
			}
		}
	}
	if len(owners) == 0 {
		return ""
	}
	isStd := s.isStdRoot(owner)
	for _, sf := range x.sm.Files() {
		if !isStd && strings.HasPrefix(sf.Path, "std/") {
			continue
		}
		for _, it := range x.sess.Items(sf.Path) {
			if it.Name == newName && it.Owner != "" && owners[it.Owner] {
				return fmt.Sprintf("cannot rename %s to %s: %s already has a member named %s", hit.Name, newName, it.Owner, newName)
			}
		}
	}
	for _, h := range s.search(owner, func(d decl) bool {
		return owners[d.Name] && (d.Kind == symInterface || d.Kind == symStruct || d.Kind == symEnum || d.Detail == "impl")
	}) {
		for _, ch := range h.decl.Children {
			if ch.Name == newName {
				return fmt.Sprintf("cannot rename %s to %s: %s already has a member named %s", hit.Name, newName, h.decl.Name, newName)
			}
		}
	}
	return ""
}

// markdownFence returns a backtick fence longer than any run of backticks in s
// (at least 3) so code blocks containing backticks never break Markdown rendering.
func markdownFence(s string) string {
	best, cur := 0, 0
	for i := 0; i < len(s); i++ {
		if s[i] == '`' {
			cur++
			if cur > best {
				best = cur
			}
		} else {
			cur = 0
		}
	}
	return strings.Repeat("`", max(3, best+1))
}

// compilerRename computes exact workspace edits for renaming locals, params,
// labels, top-level items, methods + interface/impl families, enum variants,
// and struct/enum/error fields — cleanly expanding field shorthand `Point(x)`
// to `Point(newName: x)` (field rename) or `Point(x: newName)` (local rename).
func (s *Server) compilerRename(r *root, c cursor, newName string) (workspaceEdit, bool, error) {
	off := c.ct[c.i].Start
	refs, hit, x, ok := s.compilerRefs(r, c.f, off, true, false)
	if !ok || len(refs) == 0 {
		return workspaceEdit{}, false, nil
	}
	// Refuse renaming stdlib items unless browsing a writable std tree.
	if hit.DeclPos.IsValid() && strings.HasPrefix(hit.DeclPos.Path, "std/") && !s.isStdRoot(r) {
		return workspaceEdit{}, true, fmt.Errorf("cannot rename standard library symbol %q", hit.Name)
	}
	// Validate newName spelling.
	if !validRenameName(newName) {
		return workspaceEdit{}, true, fmt.Errorf("%q is not a valid Mk name", newName)
	}

	changes := map[string][]textEdit{}
	for _, rh := range refs {
		if rh.IsStd && !s.isStdRoot(r) {
			continue
		}
		loc, ok := s.exactSpanLoc(r, x, rh.Pos, rh.End)
		if !ok {
			continue
		}
		repl := newName
		if rh.IsFieldShorthand {
			switch hit.Kind {
			case driver.SymField:
				// Renaming field `x` -> `nx`: `Point(x)` becomes `Point(nx: x)`.
				local := rh.LocalName
				if local == "" {
					local = hit.Name
				}
				repl = newName + ": " + local
			case driver.SymLocal, driver.SymParam:
				// Renaming local `x` -> `nx`: `Point(x)` becomes `Point(x: nx)`.
				field := rh.FieldName
				if field == "" {
					field = hit.Name
				}
				repl = field + ": " + newName
			}
		}
		changes[loc.URI] = append(changes[loc.URI], textEdit{Range: loc.Range, NewText: repl})
	}
	if len(changes) == 0 {
		return workspaceEdit{}, false, nil
	}
	// Check cross-package dependants for exported non-local declarations.
	if hit.IsExported && !hit.IsLocal && hit.DeclPos.IsValid() {
		if declLoc, ok := s.exactSpanLoc(r, x, hit.DeclPos, hit.DeclEnd); ok {
			owner := r
			if !s.inRoot(r, declLoc.URI) {
				if o, ok := s.pathDepRoot(r, declLoc.URI); ok {
					owner = o
				}
			}
			t := renameTarget{c: c, owner: owner, member: hit.Kind == driver.SymField || hit.Kind == driver.SymVariant || hit.Kind == driver.SymMethod || hit.Kind == driver.SymImplMethod}
			if err := s.renameDependants(&t, declLoc); err != nil {
				return workspaceEdit{}, true, err
			}
			for _, dl := range t.refs {
				if !sameURI(dl.URI, declLoc.URI) {
					changes[dl.URI] = append(changes[dl.URI], textEdit{Range: dl.Range, NewText: newName})
				}
			}
		}
	}
	for u, eds := range changes {
		changes[u] = dedupSortEdits(eds)
	}
	return workspaceEdit{Changes: changes}, true, nil
}

func validRenameName(name string) bool {
	if name == "" || keywords[name] || universeNames[name] {
		return false
	}
	if !isIdentStart(name[0]) {
		return false
	}
	for i := 1; i < len(name); i++ {
		if !isIdentByte(name[i]) {
			return false
		}
	}
	return true
}

func dedupSortEdits(eds []textEdit) []textEdit {
	sort.Slice(eds, func(i, j int) bool {
		if before(eds[i].Range.Start, eds[j].Range.Start) {
			return true
		}
		if before(eds[j].Range.Start, eds[i].Range.Start) {
			return false
		}
		return before(eds[i].Range.End, eds[j].Range.End)
	})
	out := eds[:0]
	for _, e := range eds {
		if len(out) > 0 && out[len(out)-1].Range == e.Range {
			continue
		}
		out = append(out, e)
	}
	return out
}

// compilerCompletion answers textDocument/completion using driver.CompletionsAtWithText
// (which performs single-buffer cursor-shadow recovery when needed).
func (s *Server) compilerCompletion(r *root, f srcFile, off int, trigger string) (completionList, bool) {
	var sess *driver.Session
	var srcPath string
	for _, x := range []*exact{r.exact, r.full} {
		if sf := x.fileOfKey(f.path); sf != nil {
			sess = x.sess
			srcPath = sf.Path
			break
		}
	}
	if sess == nil {
		return completionList{}, false
	}
	hits, ok := sess.CompletionsAtWithText(srcPath, f.text.s, uint32(off), trigger)
	if !ok {
		return completionList{}, false
	}

	u8 := s.utf8.Load()
	uri := s.uriOf(f.path)
	// Precompute auto-import insertion position once if needed.
	var impPos Position
	impReady := false
	importInsertPos := func() Position {
		if impReady {
			return impPos
		}
		impReady = true
		ct := f.code()
		at := 0
		for _, rng := range items(f.text.s, ct) {
			if word(f.text.s, ct, rng[0]) == "import" {
				at = lineEnd(f.text.s, ct[rng[1]].End)
				if at < len(f.text.s) {
					at++
				}
			}
		}
		impPos = f.text.pos(at, u8)
		return impPos
	}

	items := make([]completionItem, 0, len(hits))
	for _, h := range hits {
		ci := completionItem{
			Label:    h.Label,
			Kind:     mapCompletionKind(h.Kind),
			Detail:   h.Detail,
			SortText: fmt.Sprintf("%d_%s", h.SortGroup, h.Label),
		}
		if h.InsertText != "" && h.InsertText != h.Label {
			ci.InsertText = h.InsertText
		}
		if h.IsSnippet {
			ci.InsertTextFormat = formatSnippet
		}
		if len(h.DocLines) > 0 {
			ci.Documentation = &markupContent{Kind: "markdown", Value: strings.Join(h.DocLines, "\n")}
		}
		if h.Subject != "" {
			ci.Data = &completionData{Subject: h.Subject, URI: uri}
		}
		if h.AutoImportModule != "" {
			pos := importInsertPos()
			ci.AdditionalTextEdits = []textEdit{{
				Range:   Range{Start: pos, End: pos},
				NewText: "import " + h.AutoImportModule + "\n",
			}}
		}
		items = append(items, ci)
	}
	return completionList{Items: items}, true
}

func mapCompletionKind(k driver.CompletionKind) int {
	switch k {
	case driver.CompField:
		return complField
	case driver.CompMethod, driver.CompFunction:
		return complMethod
	case driver.CompVariant:
		return complEnumMember
	case driver.CompVariable, driver.CompParam:
		return complValue
	case driver.CompStruct, driver.CompType:
		return complStruct
	case driver.CompEnum:
		return complEnum
	case driver.CompInterface:
		return complInterface
	case driver.CompModule:
		return complModule
	case driver.CompKeyword:
		return complKeyword
	case driver.CompConst:
		return complConstant
	case driver.CompSnippet:
		return complSnippet
	case driver.CompTypeParam:
		return complTypeParam
	default:
		return complValue
	}
}

// compilerSignatureHelp answers textDocument/signatureHelp using
// driver.SignatureAtWithText (with single-buffer shadow recovery).
func (s *Server) compilerSignatureHelp(r *root, f srcFile, off int) (signatureHelp, bool) {
	var sess *driver.Session
	var srcPath string
	for _, x := range []*exact{r.exact, r.full} {
		if sf := x.fileOfKey(f.path); sf != nil {
			sess = x.sess
			srcPath = sf.Path
			break
		}
	}
	if sess == nil {
		return signatureHelp{}, false
	}
	hit, ok := sess.SignatureAtWithText(srcPath, f.text.s, uint32(off))
	if !ok || hit.Label == "" {
		return signatureHelp{}, false
	}
	params := make([]parameterInformation, len(hit.Params))
	for i, p := range hit.Params {
		params[i] = parameterInformation{Label: p.Label}
	}
	info := signatureInformation{
		Label:      hit.Label,
		Parameters: params,
	}
	var extra []string
	extra = append(extra, hit.Contracts...)
	if len(hit.Flows) > 0 {
		extra = append(extra, "// flows: "+strings.Join(hit.Flows, "; "))
	}
	if len(hit.Errors) > 0 {
		extra = append(extra, "// errors: "+strings.Join(hit.Errors, " | "))
	}
	if md := sigDoc(hit.DocLines, extra); md != "" {
		info.Documentation = &markupContent{Kind: "markdown", Value: md}
	}
	return signatureHelp{
		Signatures:      []signatureInformation{info},
		ActiveSignature: 0,
		ActiveParameter: hit.ActiveParam,
	}, true
}

// compilerNameClasses produces exact identifier token classifications and
// modifiers from driver.Session.SemanticTokensForFile, eliminating flat
// std-name collisions (`Code`/`Header`/`Set`/`Client`), impl-method scope bugs,
// and `.Variant`-as-property misclassifications.
func (s *Server) compilerNameClasses(r *root, f srcFile) (map[int][2]int, bool) {
	for _, x := range []*exact{r.exact, r.full} {
		sf := x.fileOfKey(f.path)
		if sf == nil {
			continue
		}
		toks, ok := x.sess.SemanticTokensForFile(sf.Path)
		if !ok || len(toks) == 0 {
			continue
		}
		out := make(map[int][2]int, len(toks))
		for _, tk := range toks {
			start, ok1 := fromChecked(sf.Text, f.text.s, int(tk.Start))
			end, ok2 := fromChecked(sf.Text, f.text.s, int(tk.End))
			if !ok1 || !ok2 || end <= start || end > len(f.text.s) {
				continue
			}
			// Verify the mapped token spelling still matches the checked text.
			if int(tk.End) <= len(sf.Text) && sf.Text[tk.Start:tk.End] != f.text.s[start:end] {
				continue
			}
			cls := mapSemTokenClass(tk.Kind)
			if cls == classNone {
				continue
			}
			mods := mapSemTokenMods(tk.Mods)
			out[start] = [2]int{int(cls), mods}
		}
		if len(out) > 0 {
			return out, true
		}
	}
	return nil, false
}

func mapSemTokenClass(k driver.SemTokenKind) tokClass {
	switch k {
	case driver.SemLocal, driver.SemVariable:
		return classVariable
	case driver.SemParam:
		return classParameter
	case driver.SemProperty:
		return classProperty
	case driver.SemEnumMember:
		return classEnumMember
	case driver.SemMethod:
		return classMethod
	case driver.SemFunction:
		return classFunction
	case driver.SemType, driver.SemStruct, driver.SemEnum, driver.SemInterface, driver.SemTypeParam:
		return classType
	case driver.SemNamespace:
		return classNamespace
	case driver.SemKeyword:
		return classKeyword
	case driver.SemMacro:
		return classMacro
	default:
		return classNone
	}
}

func mapSemTokenMods(m driver.SemTokenMod) int {
	var out int
	if m&driver.SemModDecl != 0 {
		out |= modDeclaration
	}
	if m&driver.SemModUnsafe != 0 {
		out |= modUnsafe
	}
	if m&driver.SemModLinear != 0 {
		out |= modLinear
	}
	if m&driver.SemModView != 0 {
		out |= modView
	}
	if m&driver.SemModUnique != 0 {
		out |= modUnique
	}
	return out
}

// isCompilerOnlyDot reports whether the text before off is a dot or leading-dot
// expression (e.g. `f().`, `xs[0].`, `List[int].`, `match x { .`) that lexical
// scope completion should not pollute with bare-word snippets/imports.
func isCompilerOnlyDot(text string, off int) bool {
	if off > len(text) {
		off = len(text)
	}
	i := off
	for i > 0 && isIdentByte(text[i-1]) {
		i--
	}
	return i > 0 && text[i-1] == '.' && (i < 2 || text[i-2] != '.')
}

// filepathCleanSlash keeps imports tidy if needed later.
var _ = filepath.ToSlash
