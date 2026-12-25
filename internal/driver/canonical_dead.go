// Why: three spellings from Mk's first releases say nothing the short one does
// not: `(*p).f`, `xs[int(i)]` and `_ = p` for a parameter nobody reads. They
// are common in old code and in the standard library, and new code copies them.
//
// What: the rounds `deref-field` (derefFields), `index-cast` (indexCasts) and
// `unused-param` (paramDiscards) of `mk fix --canonical`, and
// derefRawPointers, which says whether the first also rewrites raw pointers.
//
// How: each matcher reads the types of the checked body, and each round is
// kept only where the middle form of the body stays the same
// (canonicalRound.same), so what a matcher overlooks is refused there.
//
// deref-field: a field access dereferences by itself, so `(*p).f` is `p.f`
// where p is a reference, read, assigned or borrowed alike: the place is the
// same. `(*p).M()` is `p.M()` where p is a reference, since a method call looks
// the name up behind every reference; `p` is passed as it is, or borrowed
// again, which is the borrow the long form writes. On a raw pointer a method
// is found only behind the written `*`, so that call stays. A field through
// one raw pointer is the same place too; see derefRawPointers.
//
// index-cast: an array, a slice, a container that implements Slice, and the
// bounds of a slice expression take any integer type. `int(x)` is written only
// where no value of x's type is lost (E0303 refuses `int` of a u64 or a uint),
// so it never traps, and the index is compared with the length as an unsigned
// 64-bit number either way: a negative one fails the same check, with the same
// panic. `int.Cast(x)` and `Cast[int](x)` can trap, and stay. A method that
// takes an `int`, as `m.At(int(i))`, is a call and no index.
//
// unused-param: a parameter needs no use, so a statement `_ = p` only copies or
// moves p to nowhere. A linear parameter must be used, and one the function
// uses after it could not have been moved; the recheck refuses the first and
// the second did not check before. A captured variable and any other local
// stay: the discard is a use there (E0208), or a capture. So does a discard
// with a comment beside it or right above it, which says something about it.

package driver

import (
	"strings"

	"mk/internal/ast"
	checker "mk/internal/check"
	"mk/internal/diag"
	"mk/internal/source"
	"mk/internal/types"
)

// derefRawPointers makes deref-field rewrite `(*p).f` where p is a raw
// pointer. The middle form is the same, but the written `*` is all that shows
// an unsafe read inside an unsafe block.
const derefRawPointers = false

// derefFields is the deref-field round.
func (s *Session) derefFields(res Result, ov *overlay) []fixCand {
	if s.w == nil || s.w.tab == nil {
		return nil
	}
	var out []fixCand
	s.unitBodies(ov, res, func(b *checker.Body, path, text string) {
		// The callees of method calls: their field node has no use of its own.
		method := map[*ast.FieldExpr]bool{}
		inspectBodyOwn(b, func(n ast.Node) bool {
			if c, ok := n.(*ast.CallExpr); ok {
				fun := c.Fun
				if ix, ok := fun.(*ast.IndexExpr); ok {
					fun = ix.X
				}
				if fe, ok := fun.(*ast.FieldExpr); ok {
					switch bodyUse(b, c.ID()).Kind {
					case checker.UseMethod, checker.UseIfaceMethod, checker.UseBuiltin:
						method[fe] = true
					}
				}
				return true
			}
			fe, ok := n.(*ast.FieldExpr)
			if !ok || fe.Name == nil {
				return true
			}
			par, ok := fe.X.(*ast.ParenExpr)
			if !ok {
				return true
			}
			star, ok := par.X.(*ast.UnaryExpr)
			if !ok || star.Op != ast.TokStar || !postfixExpr(star.X) {
				return true
			}
			field := bodyUse(b, fe.ID()).Kind == checker.UseField
			if !field && !method[fe] {
				return true
			}
			switch s.w.tab.Kind(bodyType(b, star.X.ID())) {
			case types.KRef, types.KMut:
			case types.KRawPtr:
				if !field || !derefRawPointers {
					return true
				}
			default:
				return true
			}
			psp, xsp := par.Span(), star.X.Span()
			if !validSubSpan(text, psp.Start, psp.End) || psp.File != xsp.File || psp.Start > xsp.Start || xsp.End > psp.End ||
				hasCommentSpan(b.File, psp.Start, xsp.Start) || hasCommentSpan(b.File, xsp.End, psp.End) {
				return true
			}
			out = append(out, fixCand{
				path:    path,
				edits:   []diag.Edit{{Span: psp, Text: text[xsp.Start:xsp.End]}},
				applied: AppliedFix{At: posText(res, psp), Why: "a member access dereferences by itself"},
			})
			return true
		})
	})
	sortCands(out)
	return out
}

// postfixExpr reports whether `.f` after e's text applies to all of e.
func postfixExpr(e ast.Expr) bool {
	switch e.(type) {
	case *ast.Ident, *ast.FieldExpr, *ast.IndexExpr, *ast.SliceExpr, *ast.CallExpr, *ast.ParenExpr:
		return true
	}
	return false
}

// indexCasts is the index-cast round.
func (s *Session) indexCasts(res Result, ov *overlay) []fixCand {
	if s.w == nil || s.w.tab == nil {
		return nil
	}
	var out []fixCand
	s.unitBodies(ov, res, func(b *checker.Body, path, text string) {
		index := func(e ast.Expr) {
			c, ok := e.(*ast.CallExpr)
			if !ok || len(c.Args) != 1 || c.Args[0] == nil || c.Args[0].Name != nil || c.Args[0].Value == nil {
				return
			}
			if u := bodyUse(b, c.ID()); u.Kind != checker.UseBuiltin || checker.Builtin(u.Index) != checker.BuiltinConvert || bodyType(b, c.ID()) != types.Int {
				return
			}
			x := c.Args[0].Value
			t := bodyType(b, x.ID())
			if t == types.NoType || t == types.Poison || !s.w.tab.Get(t).IsInteger() {
				return
			}
			csp, xsp := c.Span(), x.Span()
			if !validSubSpan(text, csp.Start, csp.End) || csp.File != xsp.File || csp.Start > xsp.Start || xsp.End > csp.End ||
				hasCommentSpan(b.File, csp.Start, xsp.Start) || hasCommentSpan(b.File, xsp.End, csp.End) {
				return
			}
			out = append(out, fixCand{
				path:    path,
				edits:   []diag.Edit{{Span: csp, Text: text[xsp.Start:xsp.End]}},
				applied: AppliedFix{At: posText(res, csp), Why: "an index may be any integer type"},
			})
		}
		inspectBodyOwn(b, func(n ast.Node) bool {
			switch x := n.(type) {
			case *ast.IndexExpr:
				// A bracket of generic arguments has a use; an index has none.
				if len(x.Args) == 1 && bodyUse(b, x.ID()).Kind == checker.UseNone {
					if e, ok := x.Args[0].(ast.Expr); ok && e != nil {
						index(e)
					}
				}
			case *ast.SliceExpr:
				if x.Lo != nil {
					index(x.Lo)
				}
				if x.Hi != nil {
					index(x.Hi)
				}
			}
			return true
		})
	})
	sortCands(out)
	return out
}

// paramDiscards is the unused-param round.
func (s *Session) paramDiscards(res Result, ov *overlay) []fixCand {
	var out []fixCand
	s.unitBodies(ov, res, func(b *checker.Body, path, text string) {
		if b.Sig == nil {
			return
		}
		inspectBodyOwn(b, func(n ast.Node) bool {
			blk, ok := n.(*ast.Block)
			if !ok || blk == nil {
				return true
			}
			for _, st := range blk.Stmts {
				d, ok := st.(*ast.DiscardStmt)
				if !ok {
					continue
				}
				id, ok := d.Value.(*ast.Ident)
				if !ok {
					continue
				}
				u := bodyUse(b, id.ID())
				if u.Kind != checker.UseLocal || u.Local == 0 || int(u.Local) > len(b.Sig.Params) || b.Locals[u.Local].Capture != 0 {
					continue
				}
				at, ok := discardLine(text, d.Span(), blk)
				if !ok {
					continue
				}
				out = append(out, fixCand{
					path:    path,
					edits:   []diag.Edit{{Span: at}},
					applied: AppliedFix{At: posText(res, d.Span()), Why: "a parameter needs no use"},
				})
			}
			return true
		})
	})
	sortCands(out)
	return out
}

// discardLine is what goes with the statement at sp of block blk: its line, or
// the inside of a block it is alone in. False when a comment beside it or right
// above it would be lost or stand over something else.
func discardLine(text string, sp source.Span, blk *ast.Block) (source.Span, bool) {
	if !validSubSpan(text, sp.Start, sp.End) {
		return sp, false
	}
	from := strings.LastIndexByte(text[:sp.Start], '\n') + 1
	to := len(text)
	if i := strings.IndexByte(text[sp.End:], '\n'); i >= 0 {
		to = int(sp.End) + i + 1
	}
	if strings.TrimSpace(text[from:sp.Start]) == "" && strings.TrimSpace(text[sp.End:to]) == "" {
		// A comment above a run of discards speaks of all of them.
		for end := from; end > 0; {
			start := strings.LastIndexByte(text[:end-1], '\n') + 1
			line := strings.TrimSpace(text[start:end])
			if strings.HasPrefix(line, "//") {
				return sp, false
			}
			if !strings.HasPrefix(line, "_ = ") {
				break
			}
			end = start
		}
		return source.Span{File: sp.File, Start: uint32(from), End: uint32(to)}, true
	}
	in := blk.Span()
	if len(blk.Stmts) != 1 || !validSubSpan(text, in.Start, in.End) || in.End-in.Start < 2 || text[in.Start] != '{' ||
		strings.TrimSpace(text[in.Start+1:sp.Start]) != "" || strings.TrimSpace(text[sp.End:in.End-1]) != "" {
		return sp, false
	}
	return source.Span{File: sp.File, Start: in.Start + 1, End: in.End - 1}, true
}
