// Why: a `match` with one arm that matters and an empty `_` asks a yes-or-no
// question and takes five lines for it; `x is P` asks it in place.
//
// What: the round `one-pattern` (onePatterns) of `mk fix --canonical`, with
// isPattern and bindsName, which say what may stand after `is`.
//
// How: `match x { P { body } _ { } }` becomes `if x is P { body }`, with the
// empty arm first in turn `if !(x is P) { body }`, and a match that is
// `true` for P and `false` for the rest becomes the test itself. The body's text stays, and mk fmt
// lays it out. Both spellings lower to the same middle form, and the round
// keeps only what does (canonicalRound.same). Left alone are:
//   - two arms that both do something, a guard, several subjects, a comment
//     outside the body, and a head that would pass the line limit;
//   - a pattern without names over a place whose value is not copied: the
//     match moves the value, the test reads it;
//   - the tests the language refuses because an older spelling asks the same
//     (`x is none`, `some(v)`, `ok(_)`, `err(e)`), and a lone literal, which
//     `==` asks;
//   - the value `false` for the pattern and `true` for the rest: `!(x is P)`
//     says it, but turns the answer round where the match picks it;
//   - an E!T whose `_` arm has the body: the match lowers that arm once for
//     each side, so the two forms cannot be compared.

package driver

import (
	"strings"
	"unicode"
	"unicode/utf8"

	"mk/internal/ast"
	checker "mk/internal/check"
	"mk/internal/diag"
	"mk/internal/format"
	"mk/internal/resolve"
	"mk/internal/source"
	"mk/internal/types"
)

func (s *Session) onePatterns(res Result, ov *overlay) []fixCand {
	if s.w == nil || s.w.tab == nil || s.w.sem5 == nil {
		return nil
	}
	var out []fixCand
	s.unitBodies(ov, res, func(b *checker.Body, path, text string) {
		inspectBodyOwn(b, func(n ast.Node) bool {
			m, ok := n.(*ast.MatchStmt)
			if !ok || len(m.AllScrutinees()) != 1 || len(m.Arms) != 2 {
				return true
			}
			x, yes, no := m.AllScrutinees()[0], m.Arms[0], m.Arms[1]
			if len(yes.AllPats()) != 1 || len(no.AllPats()) != 1 || yes.Guard != nil || no.Guard != nil || yes.Body == nil || no.Body == nil {
				return true
			}
			if _, ok := no.AllPats()[0].(*ast.WildcardPattern); !ok {
				return true
			}
			p := yes.AllPats()[0]
			binds := s.bindsName(b.File, p)
			sum := s.w.tab.Get(bodyType(b, x.ID())).Kind == types.KErrorUnion
			var not bool
			var keep *ast.Block
			value := false
			switch {
			case len(no.Body.Stmts) == 0 && len(yes.Body.Stmts) > 0:
				keep = yes.Body
			case len(yes.Body.Stmts) == 0 && len(no.Body.Stmts) > 0 && !binds && !sum:
				keep, not = no.Body, true
			default:
				if boolArm(text, yes.Body) != "true" || boolArm(text, no.Body) != "false" || binds || sum {
					return true
				}
				value = true
			}
			if !s.isPattern(b.File, p) || !binds && s.movesPlace(b, x) {
				return true
			}
			sp, xs, ps := m.Span(), x.Span(), p.Span()
			if !validSubSpan(text, sp.Start, sp.End) || !validSubSpan(text, xs.Start, xs.End) || !validSubSpan(text, ps.Start, ps.End) {
				return true
			}
			test, ok := isTest(x, text[xs.Start:xs.End], text[ps.Start:ps.End])
			if !ok {
				return true
			}
			if not {
				test = "!(" + test + ")"
			}
			if value {
				if hasCommentSpan(b.File, sp.Start, sp.End) || !aloneAsValue(b.File, text, sp) || !fits(text, sp.Start, test, sp.End) {
					return true
				}
				out = append(out, fixCand{path: path, edits: []diag.Edit{{Span: sp, Text: test}},
					applied: AppliedFix{At: posText(res, sp), Why: "`is` asks whether one pattern holds"}})
				return false
			}
			ks := keep.Span()
			if hasCommentSpan(b.File, sp.Start, ks.Start) || hasCommentSpan(b.File, ks.End, sp.End) {
				return true
			}
			head := "if " + test + " "
			if !fits(text, sp.Start, head, ks.Start) {
				return true
			}
			before, after := sp, sp
			before.End, after.Start = ks.Start, ks.End
			out = append(out, fixCand{path: path, edits: []diag.Edit{{Span: before, Text: head}, {Span: after}},
				applied: AppliedFix{At: posText(res, sp), Why: "`is` asks whether one pattern holds"}})
			return true
		})
	})
	sortCands(out)
	return out
}

// isTest is `x is p`; false when it would take more than one line, or would
// read as the test of a type parameter (`T is u8`).
func isTest(x ast.Expr, subj, pat string) (string, bool) {
	if strings.ContainsRune(subj+pat, '\n') {
		return "", false
	}
	for e, more := x, true; more; {
		switch y := e.(type) {
		case *ast.Ident:
			if r, _ := utf8.DecodeRuneInString(subj); e == x && unicode.IsUpper(r) {
				return "", false
			}
			more = false
		case *ast.FieldExpr, *ast.CallExpr, *ast.IndexExpr, *ast.ParenExpr:
			more = false
		case *ast.UnaryExpr:
			if y.Op != ast.TokAmp && y.Op != ast.TokMut && y.Op != ast.TokStar {
				subj, more = "("+subj+")", false
			}
			e = y.X
		default:
			subj, more = "("+subj+")", false
		}
	}
	return subj + " is " + pat, true
}

// fits reports whether the line at from still fits when repl stands there and
// is followed by the text at next.
func fits(text string, from uint32, repl string, next uint32) bool {
	start := strings.LastIndexByte(text[:from], '\n') + 1
	rest := text[next:]
	if i := strings.IndexByte(rest, '\n'); i >= 0 {
		rest = rest[:i]
	}
	return utf8.RuneCountInString(text[start:from]+repl+rest) <= format.MaxLineWidth
}

// aloneAsValue reports whether the value at sp is no operand, so that a test
// may stand there without parentheses.
func aloneAsValue(file *ast.File, text string, sp source.Span) bool {
	before := strings.TrimRight(text[:sp.Start], " \t")
	for _, w := range []string{":=", " =", "(", "[", ",", "{", ":", "return", "\n"} {
		if strings.HasSuffix(before, w) {
			after := strings.TrimLeft(text[sp.End:], " \t")
			return after == "" || strings.ContainsRune(",)]}\n", rune(after[0])) || strings.HasPrefix(after, "//")
		}
	}
	return false
}

// boolArm is "true" or "false" when that is all the block says.
func boolArm(text string, blk *ast.Block) string {
	if len(blk.Stmts) != 1 {
		return ""
	}
	es, ok := blk.Stmts[0].(*ast.ExprStmt)
	if !ok || es.X == nil {
		return ""
	}
	sp := es.X.Span()
	if !validSubSpan(text, sp.Start, sp.End) {
		return ""
	}
	if t := text[sp.Start:sp.End]; t == "true" || t == "false" {
		return t
	}
	return ""
}

// movesPlace reports whether `match x` takes the value out of x: x is a place
// of a type that is not copied. A type that cannot be judged counts.
func (s *Session) movesPlace(b *checker.Body, x ast.Expr) bool {
	for {
		p, ok := x.(*ast.ParenExpr)
		if !ok {
			break
		}
		x = p.X
	}
	switch x := x.(type) {
	case *ast.CallExpr:
		return false
	case *ast.UnaryExpr:
		if x.Op != ast.TokStar {
			return false
		}
	}
	t := bodyType(b, x.ID())
	return t == types.NoType || t == types.Poison || !s.copied(b, t)
}

// copied reports whether values of type t are plain in unit b; a type that
// cannot be judged is not.
func (s *Session) copied(b *checker.Body, t types.TypeID) bool {
	kind := types.Linear
	ie := source.Guard("canonical facts", source.Span{}, func() {
		kind = s.w.sem5.chk.FactsIn(s.w.sem5.chk.NewEnv(b.Generics), t).Kind
	})
	return ie == nil && kind == types.Plain
}

// bindsName reports whether p gives a name to a part of the value.
func (s *Session) bindsName(file *ast.File, p ast.Pattern) bool {
	m, i := s.moduleOfFile(file.Span().File)
	if m == nil || m.info == nil || i < 0 || i >= len(m.info.Files) || m.info.Files[i] == nil {
		return true
	}
	refs := m.info.Files[i].Refs
	found := false
	ast.Inspect(p, func(n ast.Node) bool {
		switch n := n.(type) {
		case *ast.NamePattern:
			id := int(n.ID())
			found = found || id >= len(refs) || refs[id].Kind == resolve.RefLocal
		case *ast.PatField:
			found = found || n.Pat == nil
		}
		return n != nil && !found
	})
	return found
}

// isPattern reports whether p may stand after `is`, and no plainer test says
// the same. What else the checker refuses, such as a struct pattern that takes
// every value, the recheck finds.
func (s *Session) isPattern(file *ast.File, p ast.Pattern) bool {
	all := func(q ast.Pattern) bool { // q takes every value
		switch q := q.(type) {
		case nil, *ast.WildcardPattern:
			return true
		case *ast.NamePattern:
			return q.Name == nil || q.Name.Name == source.SymUnderscore || s.bindsName(file, q)
		}
		return false
	}
	switch p := p.(type) {
	case *ast.NonePattern, *ast.LiteralPattern, *ast.BadPattern:
		return false
	case *ast.SomePattern:
		return !all(p.Pat)
	case *ast.OkPattern:
		return !all(p.Pat)
	case *ast.ErrPattern:
		return !all(p.Pat)
	}
	return !all(p)
}
