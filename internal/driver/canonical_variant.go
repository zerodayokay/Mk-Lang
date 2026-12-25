// Why: from 0.16 on `.Red` stands for `Color.Red` where the enum is known.
// Older code names the enum tens of thousands of times, and one line that
// still does teaches the reader nothing.
//
// What: the round `dot-variant` (dotVariants) of `mk fix --canonical`, and
// opensLine, its rule for the places that keep the full name.
//
// How: the checker marks each `T.Variant` that stands where the expected type
// is that enum (Body.VariantGiven); there the name in front of the dot goes,
// with its module and its generic arguments. A statement cannot start with a
// dot, so a value that opens one keeps its name, and so does one after a dot
// (`a..Color.Red`). In a list whose first element alone says which enum it is
// of, all elements keep the name: `[Color.Red, Color.Blue]`. When every use of an import goes, the import goes too
// (E0208), in one candidate with those uses; when that candidate is refused,
// its uses are tried without the import. The middle form is the same.

package driver

import (
	"sort"

	"mk/internal/ast"
	checker "mk/internal/check"
	"mk/internal/diag"
	"mk/internal/source"
	"mk/internal/types"
)

func (s *Session) dotVariants(res Result, ov *overlay) []fixCand {
	type site struct {
		cand fixCand
		by   fileAlias // the import it names the enum through, if any
	}
	var sites []site
	uses := map[fileAlias]int{}
	texts := map[fileAlias][2]string{} // the file's path and text
	seen := map[source.Span]bool{}     // a const is read by its own body and by its unit's
	s.unitBodies(ov, res, func(b *checker.Body, path, text string) {
		inList := map[*ast.FieldExpr]bool{}
		inspectBodyOwn(b, func(n ast.Node) bool {
			if l, ok := n.(*ast.ArrayLit); ok && len(l.Elems) > 1 {
				// The first element keeps its name when only it says which enum
				// the list is of; then the others keep theirs, to look alike.
				if first := variantHead(l.Elems[0]); first != nil && !b.VariantGiven(first.ID()) {
					for _, e := range l.Elems[1:] {
						if fe := variantHead(e); fe != nil {
							inList[fe] = true
						}
					}
				}
			}
			fe, ok := n.(*ast.FieldExpr)
			if !ok || inList[fe] || fe.X == nil || fe.Name == nil || !b.VariantGiven(fe.ID()) {
				return true
			}
			sp, name := fe.X.Span(), fe.Name.Span().Start
			sp.End = name - 1 // up to the dot
			if seen[sp] || !validSubSpan(text, sp.Start, sp.End) || text[sp.End] != '.' ||
				opensLine(b.File, text, sp.Start) || hasCommentSpan(b.File, sp.Start, name) {
				return true
			}
			seen[sp] = true
			st := site{cand: fixCand{path: path, edits: []diag.Edit{{Span: sp}},
				applied: AppliedFix{At: posText(res, sp), Why: "the enum is known here"}}}
			x := fe.X
			if ix, ok := x.(*ast.IndexExpr); ok {
				x = ix.X
			}
			if q, ok := x.(*ast.FieldExpr); ok {
				if id, ok := q.X.(*ast.Ident); ok {
					st.by = fileAlias{b.File, id.Name}
					uses[st.by]++
					texts[st.by] = [2]string{path, text}
				}
			}
			sites = append(sites, st)
			return true
		})
	})
	groups := map[fileAlias]*fixCand{}
	leave := map[fileAlias]bool{}
	for fa, n := range uses {
		im, mod := s.importOf(fa)
		if im == nil || s.countModuleAliasUses(fa.file, mod, fa.alias) > n {
			continue
		}
		path, text := texts[fa][0], texts[fa][1]
		line := wholeLine(text, im.Span())
		if hasCommentSpan(fa.file, line.Start, line.End) {
			leave[fa] = true // the comment speaks of the import: it stays, with its uses
			continue
		}
		groups[fa] = &fixCand{path: path, edits: []diag.Edit{{Span: line}},
			applied: AppliedFix{At: posText(res, im.Span()), Why: "the enums are known where the file names them through this import"}}
	}
	var out []fixCand
	for _, st := range sites {
		if leave[st.by] {
			continue
		}
		if g := groups[st.by]; g != nil {
			g.edits = append(g.edits, st.cand.edits...)
			g.parts = append(g.parts, st.cand)
			continue
		}
		out = append(out, st.cand)
	}
	for _, g := range groups {
		sortCands(g.parts)
		out = append(out, *g)
	}
	sortCands(out)
	return apart(out)
}

// variantHead is the `T.Variant` of `T.Variant` and `T.Variant(..)`.
func variantHead(e ast.Expr) *ast.FieldExpr {
	if c, ok := e.(*ast.CallExpr); ok {
		e = c.Fun
	}
	fe, _ := e.(*ast.FieldExpr)
	return fe
}

// apart leaves out a candidate with an edit inside an earlier one's, as in
// `Box[Color.Red].Empty`: the next pass finds it again if it is still there.
func apart(cands []fixCand) []fixCand {
	type edit struct {
		diag.Edit
		cand int
	}
	byFile := map[string][]edit{}
	for i, c := range cands {
		for _, e := range c.edits {
			byFile[c.path] = append(byFile[c.path], edit{e, i})
		}
	}
	drop := map[int]bool{}
	for _, es := range byFile {
		sort.Slice(es, func(i, j int) bool { return es[i].Span.Start < es[j].Span.Start })
		end := uint32(0)
		for _, e := range es {
			if e.Span.Start < end {
				drop[e.cand] = true
				continue
			}
			end = e.Span.End
		}
	}
	var out []fixCand
	for i, c := range cands {
		if !drop[i] {
			out = append(out, c)
		}
	}
	return out
}

// importOf is the import of fa's file that binds its name, and the module.
func (s *Session) importOf(fa fileAlias) (*ast.Import, types.ModuleID) {
	if fa.file == nil {
		return nil, types.NoModule
	}
	m, i := s.moduleOfFile(fa.file.Span().File)
	if m == nil || m.info == nil || i < 0 || i >= len(m.info.Files) || m.info.Files[i] == nil {
		return nil, types.NoModule
	}
	for _, b := range m.info.Files[i].Imports {
		if b.Name != fa.alias || b.Node == ast.NoNode {
			continue
		}
		for _, it := range fa.file.Items {
			if im, ok := it.(*ast.Import); ok && im.ID() == b.Node {
				return im, b.Module
			}
		}
	}
	return nil, types.NoModule
}

// wholeLine is sp's line or lines, with the newline.
func wholeLine(text string, sp source.Span) source.Span {
	for sp.Start > 0 && text[sp.Start-1] != '\n' {
		sp.Start--
	}
	for int(sp.End) < len(text) && text[sp.End] != '\n' {
		sp.End++
	}
	if int(sp.End) < len(text) {
		sp.End++
	}
	return sp
}

// opensLine reports whether the text at off cannot begin with a dot: it is the
// first on its line after something that can end a statement, or it follows a
// dot. After an open bracket, a comma or an operator the line goes on.
func opensLine(file *ast.File, text string, off uint32) bool {
	if off > 0 && text[off-1] == '.' {
		return true
	}
	toks := file.Tokens
	line := false
	for i := sort.Search(len(toks), func(k int) bool { return toks[k].Start >= off }) - 1; i >= 0; i-- {
		switch toks[i].Kind {
		case ast.TokNewline, ast.TokComment, ast.TokDocComment:
			line = true
		case ast.TokWhitespace:
		case ast.TokTerm, ast.TokLBrace, ast.TokRBrace:
			return line
		default:
			return false
		}
	}
	return true
}
