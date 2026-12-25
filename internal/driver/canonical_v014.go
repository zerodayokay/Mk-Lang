// Why: Mk v0.14.0 adds field shorthand, bare else jumps, expected-type-directed
// reborrow deref elision, `for x := opt` optional-binding loops, and the
// universe `Zero[T]()` builtin; `mk fix --canonical` rewrites older forms to
// these canonical shapes only when the compiler proves meaning is preserved.
//
// What: the five v0.14.0 canonical rounds wired into canonicalRounds:
// fieldShorthands (`field-shorthand`), reborrowElisions (`reborrow`),
// zeroInits (`zero-init`), forBinds (`for-bind`), and elseJumps (`else-jump`).
//
// How: each round inspects typed bodies (skipping nested fn literals so each
// literal is inspected under its own Body), preserves all comments and
// format.MaxLineWidth, strictly gates reborrow elision on
// Body.CanElideReborrowDeref, and relies on applyProven to prove the package
// still checks clean.

package driver

import (
	"sort"
	"strings"
	"unicode/utf8"

	"mk/internal/ast"
	checker "mk/internal/check"
	"mk/internal/diag"
	"mk/internal/format"
	"mk/internal/resolve"
	"mk/internal/source"
	"mk/internal/types"
)

// fieldShorthands is the field-shorthand round: `name: name` becomes `name`
// inside struct/variant/error CallExprs (where Use(arg.ID()).Kind == UseField)
// and anonymous RecordLits, when no comment lies between the name and value.
func (s *Session) fieldShorthands(res Result, ov *overlay) []fixCand {
	if s.w == nil || s.w.tab == nil {
		return nil
	}
	var out []fixCand
	s.unitBodies(ov, res, func(b *checker.Body, path, text string) {
		inspectBodyOwn(b, func(n ast.Node) bool {
			switch x := n.(type) {
			case *ast.CallExpr:
				for _, arg := range x.Args {
					if arg == nil || arg.Name == nil || arg.Value == nil {
						continue
					}
					if bodyUse(b, arg.ID()).Kind != checker.UseField {
						continue
					}
					id, ok := arg.Value.(*ast.Ident)
					if !ok || id.Name != arg.Name.Name {
						continue
					}
					nsp, vsp := arg.Name.Span(), id.Span()
					if !validSubSpan(text, nsp.Start, vsp.End) || nsp.File != vsp.File || nsp.End > vsp.Start {
						continue
					}
					if hasCommentSpan(b.File, nsp.Start, vsp.End) {
						continue
					}
					out = append(out, fixCand{
						path: path,
						edits: []diag.Edit{{
							Span: source.Span{File: nsp.File, Start: nsp.Start, End: vsp.End},
							Text: text[nsp.Start:nsp.End],
						}},
						applied: AppliedFix{At: posText(res, nsp), Why: "a field whose value has the same name uses shorthand"},
					})
				}
			case *ast.RecordLit:
				t := bodyType(b, x.ID())
				if t == types.NoType || t == types.Poison || s.w.tab.Kind(t) != types.KRecord {
					return true
				}
				for _, f := range x.Fields {
					if f == nil || f.Name == nil || f.Value == nil {
						continue
					}
					id, ok := f.Value.(*ast.Ident)
					if !ok || id.Name != f.Name.Name {
						continue
					}
					nsp, vsp := f.Name.Span(), id.Span()
					if !validSubSpan(text, nsp.Start, vsp.End) || nsp.File != vsp.File || nsp.End > vsp.Start {
						continue
					}
					if hasCommentSpan(b.File, nsp.Start, vsp.End) {
						continue
					}
					out = append(out, fixCand{
						path: path,
						edits: []diag.Edit{{
							Span: source.Span{File: nsp.File, Start: nsp.Start, End: vsp.End},
							Text: text[nsp.Start:nsp.End],
						}},
						applied: AppliedFix{At: posText(res, nsp), Why: "a record field whose value has the same name uses shorthand"},
					})
				}
			}
			return true
		})
	})
	sortCands(out)
	return out
}

// reborrowElisions is the reborrow round: `&*e` becomes `&e` and `mut *e`
// becomes `mut e` strictly when Body.CanElideReborrowDeref(u.ID()) is true,
// the argument is not an inferred generic parameter (so `Swap(mut *a, mut *b)`
// is never half-rewritten), and no comment sits between the operators and e.
func (s *Session) reborrowElisions(res Result, ov *overlay) []fixCand {
	var out []fixCand
	s.unitBodies(ov, res, func(b *checker.Body, path, text string) {
		skip := s.inferredGenericReborrowArgs(b)
		inspectBodyOwn(b, func(n ast.Node) bool {
			u, ok := n.(*ast.UnaryExpr)
			if !ok || (u.Op != ast.TokAmp && u.Op != ast.TokMut) {
				return true
			}
			if skip[u.ID()] || !b.CanElideReborrowDeref(u.ID()) {
				return true
			}
			d, ok := u.X.(*ast.UnaryExpr)
			if !ok || d.Op != ast.TokStar || d.X == nil {
				return true
			}
			usp, xsp := u.Span(), d.X.Span()
			if !validSubSpan(text, usp.Start, xsp.End) || usp.File != xsp.File || usp.Start >= xsp.Start {
				return true
			}
			if hasCommentSpan(b.File, usp.Start, xsp.Start) {
				return true
			}
			rep := "&"
			if u.Op == ast.TokMut {
				rep = "mut "
			} else if text[xsp.Start] == '&' {
				// Avoid fusing `&` with a leading `&` into `&&`.
				rep = "& "
			}
			out = append(out, fixCand{
				path: path,
				edits: []diag.Edit{{
					Span: source.Span{File: usp.File, Start: usp.Start, End: xsp.Start},
					Text: rep,
				}},
				applied: AppliedFix{At: posText(res, usp), Why: "reborrow elides the explicit dereference"},
			})
			return true
		})
	})
	sortCands(out)
	return out
}

// inferredGenericReborrowArgs collects reborrow unary expression IDs inside
// arguments whose parameter or field in an un-instantiated generic call or
// constructor depends on a generic parameter (e.g. `Swap(mut *a, mut *b)` or
// `Pair(b: mut *b, a: mut *a)` where one argument binds T for another).
func (s *Session) inferredGenericReborrowArgs(b *checker.Body) map[ast.NodeID]bool {
	if s.w == nil || s.w.items == nil || s.w.tab == nil {
		return nil
	}
	var skip map[ast.NodeID]bool
	inspectBodyOwn(b, func(n ast.Node) bool {
		call, ok := n.(*ast.CallExpr)
		if !ok || len(call.Args) == 0 {
			return true
		}
		// Calls with explicit `[T]` type arguments have concrete expectations.
		if _, explicit := call.Fun.(*ast.IndexExpr); explicit {
			return true
		}
		u := bodyUse(b, call.ID())
		if u.Inst == 0 || u.Item == types.NoItem {
			return true
		}
		if u.Kind == checker.UseConstruct {
			if fe, ok := call.Fun.(*ast.FieldExpr); ok {
				if _, explicit := fe.X.(*ast.IndexExpr); explicit {
					return true
				}
			}
		}
		type slot struct {
			name source.Symbol
			typ  types.TypeID
		}
		var slots []slot
		switch u.Kind {
		case checker.UseItem, checker.UseMethod:
			fd, ok := s.w.items.Get(u.Item).Decl.(*types.FuncDecl)
			if !ok {
				return true
			}
			params := fd.Sig.Params
			if u.Kind == checker.UseMethod && fd.Sig.Receiver != types.NoReceiver && len(params) > 0 {
				params = params[1:]
			}
			slots = make([]slot, len(params))
			for i, p := range params {
				slots[i] = slot{name: p.Name, typ: p.Type}
			}
		case checker.UseConstruct:
			it := s.w.items.Get(u.Item)
			var fields []types.FieldDecl
			switch d := it.Decl.(type) {
			case *types.StructDecl:
				fields = d.Fields
			case *types.ErrorDecl:
				fields = d.Fields
			case *types.EnumDecl:
				if int(u.Index) < len(d.Variants) {
					fields = d.Variants[u.Index].Fields
				}
			}
			if len(fields) == 0 {
				return true
			}
			slots = make([]slot, len(fields))
			for i, f := range fields {
				slots[i] = slot{name: f.Name, typ: f.Type}
			}
		default:
			return true
		}
		for i, arg := range call.Args {
			if arg == nil || arg.Value == nil {
				continue
			}
			paramType := types.NoType
			if u.Kind == checker.UseConstruct {
				if au := bodyUse(b, arg.ID()); au.Kind == checker.UseField && int(au.Index) < len(slots) {
					paramType = slots[au.Index].typ
				}
			}
			if paramType == types.NoType && arg.Name != nil {
				for _, sl := range slots {
					if sl.name == arg.Name.Name {
						paramType = sl.typ
						break
					}
				}
			}
			if paramType == types.NoType && arg.Name == nil && i < len(slots) {
				paramType = slots[i].typ
			}
			if s.typeHasParam(paramType) {
				ast.Inspect(arg.Value, func(sub ast.Node) bool {
					if sub == nil {
						return false
					}
					if ue, ok := sub.(*ast.UnaryExpr); ok && (ue.Op == ast.TokAmp || ue.Op == ast.TokMut) {
						if skip == nil {
							skip = map[ast.NodeID]bool{}
						}
						skip[ue.ID()] = true
					}
					return true
				})
			}
		}
		return true
	})
	return skip
}

// typeHasParam reports whether type t contains any generic type or const parameter.
func (s *Session) typeHasParam(t types.TypeID) bool {
	if t == types.NoType || t == types.Poison {
		return false
	}
	ty := s.w.tab.Get(t)
	switch ty.Kind {
	case types.KParam:
		return true
	case types.KRef, types.KMut, types.KSlice, types.KMutSlice, types.KOptional, types.KRawPtr:
		return s.typeHasParam(ty.Elem)
	case types.KArray:
		return s.constArgHasParam(ty.Len) || s.typeHasParam(ty.Elem)
	case types.KErrorUnion:
		return s.typeHasParam(ty.Elem) || s.errorSetHasParam(ty.Errors)
	case types.KErrorSet:
		return s.errorSetHasParam(ty.Errors)
	case types.KNamed:
		for _, a := range ty.Args {
			if a.IsConst {
				if s.constArgHasParam(a.Const) {
					return true
				}
			} else if s.typeHasParam(a.Type) {
				return true
			}
		}
	case types.KRecord:
		for _, f := range ty.Fields {
			if s.typeHasParam(f.Type) {
				return true
			}
		}
	case types.KFn:
		if ty.Fn == nil {
			return false
		}
		for _, p := range ty.Fn.Params {
			if s.typeHasParam(p.Type) {
				return true
			}
		}
		if s.typeHasParam(ty.Fn.Result) {
			return true
		}
		return s.errorSetHasParam(ty.Fn.Errors)
	}
	return false
}

func (s *Session) errorSetHasParam(es types.ErrorSetID) bool {
	if es == types.EmptyErrors {
		return false
	}
	for _, m := range s.w.tab.Members(es) {
		if m.IsParam {
			return true
		}
	}
	return false
}

func (s *Session) constArgHasParam(ca types.ConstArg) bool {
	switch ca.Kind {
	case types.CAParam:
		return true
	case types.CASizeOf:
		return s.typeHasParam(ca.Type)
	}
	return false
}

// zeroInits is the zero-init round: calls resolving to std.mem.Zeroed (`mem.Zeroed[T]()`,
// `Zeroed[T]()`, or inferred `mem.Zeroed()`) become `Zero[T]()` / `Zero()`.
// Qualified calls (`mem.Zeroed`) are skipped when the file has no other
// resolved reference to the import qualifier, so `import std.mem` is never left
// unused (E0208) and a file is never half-rewritten even when a local shadows `mem`.
func (s *Session) zeroInits(res Result, ov *overlay) []fixCand {
	if s.w == nil || s.w.items == nil || s.w.in == nil {
		return nil
	}
	type pending struct {
		cand   fixCand
		file   *ast.File
		alias  source.Symbol // 0 when unqualified (inside std.mem)
		memMod types.ModuleID
	}
	var cands []pending
	aliasCalls := map[fileAlias]int{}
	aliasMod := map[fileAlias]types.ModuleID{}
	s.unitBodies(ov, res, func(b *checker.Body, path, text string) {
		inspectBodyOwn(b, func(n ast.Node) bool {
			call, ok := n.(*ast.CallExpr)
			if !ok || len(call.Args) != 0 || call.RestZero || call.Fun == nil {
				return true
			}
			u := bodyUse(b, call.ID())
			if u.Kind != checker.UseItem || !s.isStdMemZeroed(u.Item) {
				return true
			}
			calleeExpr := call.Fun
			if idx, ok := call.Fun.(*ast.IndexExpr); ok && idx.X != nil {
				calleeExpr = idx.X
			}
			target := calleeExpr.Span()
			if !validSubSpan(text, target.Start, target.End) || hasCommentSpan(b.File, target.Start, target.End) {
				return true
			}
			memMod := s.w.items.Get(u.Item).Module
			var alias source.Symbol
			if fe, ok := calleeExpr.(*ast.FieldExpr); ok {
				if id, ok := fe.X.(*ast.Ident); ok {
					alias = id.Name
					fa := fileAlias{b.File, alias}
					aliasCalls[fa]++
					aliasMod[fa] = memMod
				}
			}
			cands = append(cands, pending{
				cand: fixCand{
					path: path,
					edits: []diag.Edit{{
						Span: target,
						Text: "Zero",
					}},
					applied: AppliedFix{At: posText(res, target), Why: "Zero[T]() is the canonical zero value"},
				},
				file:   b.File,
				alias:  alias,
				memMod: memMod,
			})
			return true
		})
	})
	if len(cands) == 0 {
		return nil
	}
	aliasTotal := map[fileAlias]int{}
	for fa := range aliasCalls {
		aliasTotal[fa] = s.countModuleAliasUses(fa.file, aliasMod[fa], fa.alias)
	}
	var out []fixCand
	for _, p := range cands {
		if p.alias != 0 {
			fa := fileAlias{p.file, p.alias}
			if aliasTotal[fa] <= aliasCalls[fa] {
				continue
			}
		}
		out = append(out, p.cand)
	}
	sortCands(out)
	return out
}

type fileAlias struct {
	file  *ast.File
	alias source.Symbol
}

// countModuleAliasUses counts resolved RefModule references to modID spelled
// with alias in file, ignoring shadowed locals/params and import declarations.
func (s *Session) countModuleAliasUses(file *ast.File, modID types.ModuleID, alias source.Symbol) int {
	if file == nil || modID == types.NoModule || alias == 0 {
		return 0
	}
	m, fiIdx := s.moduleOfFile(file.Span().File)
	if m == nil || m.info == nil || fiIdx < 0 || fiIdx >= len(m.info.Files) {
		return 0
	}
	fi := m.info.Files[fiIdx]
	if fi == nil || fi.File == nil {
		return 0
	}
	mm := s.memo()
	if mm == nil {
		return 0
	}
	nodes := mm.nodesOf(fi.File)
	n := 0
	for nid, r := range s.refs(fi) {
		if r.Kind != resolve.RefModule || types.ModuleID(r.A) != modID || nid >= len(nodes) {
			continue
		}
		if id, ok := nodes[nid].(*ast.Ident); ok && id.Name == alias {
			n++
		}
	}
	return n
}

// isStdMemZeroed reports whether item id is the free function std.mem.Zeroed.
func (s *Session) isStdMemZeroed(id types.ItemID) bool {
	if id == types.NoItem {
		return false
	}
	it := s.w.items.Get(id)
	if it.Kind != types.KindFunc || it.Owner != types.NoItem || it.OwnerPrim != types.NoType || s.w.in.Str(it.Name) != "Zeroed" {
		return false
	}
	mod := s.w.items.Module(it.Module)
	return mod != nil && mod.Std && mod.Path == "std.mem"
}

// forBinds is the for-bind round: `for { x := opt else break; ... }` (or with
// `else { break }`), where opt has optional type `?T` (never `E!T`) and break
// is unlabeled, becomes `for x := opt { ... }` when no comments would be lost.
// A loop's head is outside the loop, so opt holding a jump of this loop
// (forBindJumps) is left: in the head it would not compile, or, inside an
// outer loop, would compile and leave or restart the outer loop instead.
func (s *Session) forBinds(res Result, ov *overlay) []fixCand {
	if s.w == nil || s.w.tab == nil {
		return nil
	}
	var out []fixCand
	s.unitBodies(ov, res, func(b *checker.Body, path, text string) {
		inspectBodyOwn(b, func(n ast.Node) bool {
			fs, ok := n.(*ast.ForStmt)
			if !ok || fs.Head != nil || fs.Body == nil || len(fs.Body.Stmts) == 0 {
				return true
			}
			bs, ok := fs.Body.Stmts[0].(*ast.BindStmt)
			if !ok || bs.Var || bs.Type != nil || bs.Name == nil || bs.Value == nil {
				return true
			}
			ee, ok := bs.Value.(*ast.ElseExpr)
			if !ok || ee.X == nil || ee.Name != nil || ee.Handler == nil || len(ee.Handler.Stmts) != 1 {
				return true
			}
			br, ok := ee.Handler.Stmts[0].(*ast.BreakStmt)
			if !ok || br.Label != nil || forBindJumps(ee.X, fs.Label) {
				return true
			}
			xt := bodyType(b, ee.X.ID())
			if xt == types.NoType || xt == types.Poison || s.w.tab.Kind(xt) != types.KOptional {
				return true
			}
			bodySp := fs.Body.Span()
			bsp, nsp, xsp := bs.Span(), bs.Name.Span(), ee.X.Span()
			if !validSubSpan(text, bodySp.Start, bodySp.End) || !validSubSpan(text, bsp.Start, bsp.End) ||
				!validSubSpan(text, nsp.Start, nsp.End) || !validSubSpan(text, xsp.Start, xsp.End) {
				return true
			}
			if bodySp.File != bsp.File || text[bodySp.Start] != '{' || bodySp.Start+1 > bsp.Start {
				return true
			}
			if !onlySpace(text[bodySp.Start+1:bsp.Start]) || hasCommentSpan(b.File, bsp.Start, bsp.End) {
				return true
			}
			optText := text[xsp.Start:xsp.End]
			if strings.Contains(optText, "\n") {
				return true
			}
			lineEnd := int(bsp.End)
			if nl := strings.IndexByte(text[bsp.End:], '\n'); nl >= 0 {
				lineEnd = int(bsp.End) + nl
			} else {
				lineEnd = len(text)
			}
			if strings.Trim(text[bsp.End:lineEnd], " \t") != "" {
				return true // trailing comment or closing brace on bind's ending line
			}
			delEnd := lineEnd
			if delEnd < len(text) && text[delEnd] == '\n' {
				delEnd++
			}
			// Drop any blank lines immediately after the removed bind so the
			// rewritten block never starts with a blank line (mk fmt's rule).
			for delEnd < len(text) {
				nl := strings.IndexByte(text[delEnd:], '\n')
				if nl < 0 {
					break
				}
				if strings.Trim(text[delEnd:delEnd+nl], " \t") != "" {
					break
				}
				delEnd += nl + 1
			}
			head := text[nsp.Start:nsp.End] + " := " + optText + " {"
			if bodySp.Start > 0 && text[bodySp.Start-1] != ' ' && text[bodySp.Start-1] != '\t' && text[bodySp.Start-1] != '\n' {
				head = " " + head
			}
			forLineStart := strings.LastIndexByte(text[:bodySp.Start], '\n') + 1
			if utf8.RuneCountInString(text[forLineStart:bodySp.Start]+head) > format.MaxLineWidth {
				return true
			}
			out = append(out, fixCand{
				path: path,
				edits: []diag.Edit{{
					Span: source.Span{File: bodySp.File, Start: bodySp.Start, End: uint32(delEnd)},
					Text: head + "\n",
				}},
				applied: AppliedFix{At: posText(res, fs.Span()), Why: "an optional loop with else break is for x := opt"},
			})
			return true
		})
	})
	sortCands(out)
	return out
}

// elseJumps is the else-jump round: `expr else [err] { return|fail|break|continue ... }`
// becomes `expr else [err] <stmt>` when the handler is braced, holds one
// single-line control-transfer statement, contains no comments, introduces no
// parse ambiguity, and fits within format.MaxLineWidth.
func (s *Session) elseJumps(res Result, ov *overlay) []fixCand {
	var out []fixCand
	s.unitBodies(ov, res, func(b *checker.Body, path, text string) {
		inspectBodyOwn(b, func(n ast.Node) bool {
			ee, ok := n.(*ast.ElseExpr)
			if !ok || ee.X == nil || ee.Handler == nil || ee.Handler.Bare || len(ee.Handler.Stmts) != 1 {
				return true
			}
			st := ee.Handler.Stmts[0]
			var bareReturn, bareBreakCont bool
			switch s0 := st.(type) {
			case *ast.ReturnStmt:
				bareReturn = s0.Value == nil
			case *ast.FailStmt:
			case *ast.BreakStmt:
				bareBreakCont = s0.Label == nil
			case *ast.ContinueStmt:
				bareBreakCont = s0.Label == nil
			default:
				return true
			}
			xsp, hsp, ssp := ee.X.Span(), ee.Handler.Span(), st.Span()
			if !validSubSpan(text, xsp.Start, hsp.End) || !validSubSpan(text, hsp.Start, hsp.End) ||
				!validSubSpan(text, ssp.Start, ssp.End) || hsp.Start >= ssp.Start || ssp.End > hsp.End {
				return true
			}
			if xsp.File != hsp.File || strings.Contains(text[xsp.End:hsp.Start], "\n") {
				return true
			}
			if hasCommentSpan(b.File, hsp.Start, hsp.End) {
				return true
			}
			stText := text[ssp.Start:ssp.End]
			if strings.Contains(stText, "\n") {
				return true
			}
			lineStart := strings.LastIndexByte(text[:hsp.Start], '\n') + 1
			lineEnd := len(text)
			if nl := strings.IndexByte(text[hsp.End:], '\n'); nl >= 0 {
				lineEnd = int(hsp.End) + nl
			}
			tail := text[hsp.End:lineEnd]
			if !elseJumpTailSafe(tail, bareReturn, bareBreakCont) {
				return true
			}
			commentAt := firstCommentInSpan(b.File, hsp.End, uint32(lineEnd))
			codeTail := strings.TrimRight(text[hsp.End:commentAt], " \t")
			rep := stText
			if hsp.Start > 0 && text[hsp.Start-1] != ' ' && text[hsp.Start-1] != '\t' {
				rep = " " + rep
			}
			if utf8.RuneCountInString(text[lineStart:hsp.Start]+rep+codeTail) > format.MaxLineWidth {
				return true
			}
			out = append(out, fixCand{
				path: path,
				edits: []diag.Edit{{
					Span: hsp,
					Text: rep,
				}},
				applied: AppliedFix{At: posText(res, hsp), Why: "a single-statement else jump needs no braces"},
			})
			return true
		})
	})
	sortCands(out)
	return out
}

// elseJumpTailSafe reports whether the rest of the line after `}` cannot cause
// a bare `return`, `break` or `continue` to consume a following token.
func elseJumpTailSafe(tail string, bareReturn, bareBreakCont bool) bool {
	s := strings.TrimLeft(tail, " \t")
	if s == "" || strings.HasPrefix(s, "//") {
		return true
	}
	if bareReturn {
		switch s[0] {
		case ')', ']', '}', ',', '{', ';':
			return true
		case '.':
			return strings.HasPrefix(s, "..")
		default:
			return strings.HasPrefix(s, "else") && (len(s) == 4 || !isIdentChar(s[4]))
		}
	}
	if bareBreakCont {
		return !isIdentStartChar(s[0])
	}
	return true
}

func isIdentStartChar(c byte) bool {
	return c == '_' || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')
}

func isIdentChar(c byte) bool {
	return isIdentStartChar(c) || (c >= '0' && c <= '9')
}

// forBindJumps reports whether x, the optional of a for-bind candidate whose
// loop has the given label (nil when unlabeled), holds a break or continue
// of that loop: an unlabeled one outside any loop nested in x, or one naming
// the label at any depth. A nested loop's head is outside that loop, so only
// its body shields an unlabeled jump; a function literal's body is its own.
func forBindJumps(x ast.Node, label *ast.Ident) bool {
	return loopJumpIn(x, label, false)
}

// loopJumpIn is forBindJumps over n, nested telling whether n lies in the
// body of a loop nested in the candidate's optional.
func loopJumpIn(n ast.Node, label *ast.Ident, nested bool) bool {
	if n == nil {
		return false
	}
	jumps := func(l *ast.Ident) bool {
		if l == nil {
			return !nested
		}
		return label != nil && l.Name == label.Name
	}
	found := false
	ast.Inspect(n, func(m ast.Node) bool {
		if found || m == nil {
			return false
		}
		switch m := m.(type) {
		case *ast.FnLit:
			return false
		case *ast.ForStmt:
			if m.Head != nil && loopJumpIn(m.Head, label, nested) || m.Body != nil && loopJumpIn(m.Body, label, true) {
				found = true
			}
			return false
		case *ast.BreakStmt:
			found = jumps(m.Label)
		case *ast.ContinueStmt:
			found = jumps(m.Label)
		}
		return !found
	})
	return found
}

// inspectBodyOwn walks b.Node without descending into nested FnLits (each
// FnLit is checked as its own unit body by unitBodies).
func inspectBodyOwn(b *checker.Body, f func(n ast.Node) bool) {
	ast.Inspect(b.Node, func(n ast.Node) bool {
		if n == nil {
			return false
		}
		if fn, ok := n.(*ast.FnLit); ok && fn != b.Node {
			return false
		}
		return f(n)
	})
}

func bodyUse(b *checker.Body, id ast.NodeID) checker.Use {
	i := int(id) - int(b.Base)
	if i < 0 || i >= len(b.Uses) {
		return checker.Use{}
	}
	return b.Uses[i]
}

func bodyType(b *checker.Body, id ast.NodeID) types.TypeID {
	i := int(id) - int(b.Base)
	if i < 0 || i >= len(b.Types) {
		return types.NoType
	}
	return b.Types[i]
}

func validSubSpan(text string, start, end uint32) bool {
	return start < end && int(end) <= len(text)
}

func hasCommentSpan(file *ast.File, start, end uint32) bool {
	if file == nil || start >= end {
		return false
	}
	toks := file.Tokens
	i := sort.Search(len(toks), func(k int) bool {
		return toks[k].Start+toks[k].Len > start
	})
	for ; i < len(toks) && toks[i].Start < end; i++ {
		if toks[i].Kind == ast.TokComment || toks[i].Kind == ast.TokDocComment {
			return true
		}
	}
	return false
}

func firstCommentInSpan(file *ast.File, start, end uint32) uint32 {
	if file == nil || start >= end {
		return end
	}
	toks := file.Tokens
	i := sort.Search(len(toks), func(k int) bool {
		return toks[k].Start+toks[k].Len > start
	})
	for ; i < len(toks) && toks[i].Start < end; i++ {
		if toks[i].Kind == ast.TokComment || toks[i].Kind == ast.TokDocComment {
			if toks[i].Start < start {
				return start
			}
			return toks[i].Start
		}
	}
	return end
}
