// Why: `==` on a slice, an error or an enum with payloads is what other
// languages write; the message names the Mk form.
//
// What: noEqual, errorOperand and equalText.
//
// How: E0308 as for any operand without the operator, with one alternative:
// the pattern test `e is Bad` where a side names an error or a variant, and
// std.simd's compare for bytes. Alternatives only: neither is an edit that
// was checked.

package check

import (
	"strings"

	"mk/internal/ast"
	"mk/internal/resolve"
	"mk/internal/types"
)

// noEqual is E0308 for `==` or `!=` on operands of type t.
func (u *unit) noEqual(e *ast.BinaryExpr, t types.TypeID) {
	n := len(u.b.Diags)
	u.noOperator(e.Span(), e.Op, t)
	if len(u.b.Diags) == n || u.tab.Kind(t) == types.KParam {
		return
	}
	if text := u.equalText(e, t); text != "" {
		if e.Op == ast.TokNotEq {
			text = "!" + text
		}
		note := ""
		switch {
		case strings.Contains(text, "simd."):
			note = ", with `import std.simd`"
		case u.withFields(e.X) || u.withFields(e.Y):
			note = ", which does not compare the fields"
		}
		u.b.Diags[n].Alt("`" + text + "`" + note)
	}
}

// equalText is the expression that tests what e's `==` meant, or "".
func (u *unit) equalText(e *ast.BinaryExpr, t types.TypeID) string {
	x, okX := u.shortText(e.X)
	y, okY := u.shortText(e.Y)
	ty := u.tab.Get(t)
	view := ""
	switch ty.Kind {
	case types.KErrorSet, types.KNamed:
		of := func(v ast.Expr, x string, okX bool, pat ast.Expr) string {
			p, ok := u.memberName(pat)
			if !ok || !okX || !u.mayHold(v, pat) {
				return ""
			}
			if e.Op == ast.TokNotEq {
				return "(" + x + " is " + p + ")"
			}
			return x + " is " + p
		}
		if s := of(e.X, x, okX, e.Y); s != "" {
			return s
		}
		return of(e.Y, y, okY, e.X)
	case types.KArray:
		view = "[..]"
	case types.KSlice, types.KMutSlice:
	default:
		return ""
	}
	fn := ""
	switch ty.Elem {
	case types.U8:
		fn = "simd.Equal"
	case types.U16:
		fn = "simd.Equal16"
	}
	if fn == "" || !okX || !okY {
		return ""
	}
	if view != "" {
		x, y = viewable(e.X, x), viewable(e.Y, y)
	}
	return fn + "(" + x + view + ", " + y + view + ")"
}

// viewable is x's text s as `[..]` may follow it: a prefix operator would
// take the view for its operand.
func viewable(x ast.Expr, s string) string {
	switch x.(type) {
	case *ast.UnaryExpr, *ast.BinaryExpr:
		return "(" + s + ")"
	}
	return s
}

// withFields reports whether e makes an error with its fields.
func (u *unit) withFields(e ast.Expr) bool {
	_, ok := unparenExpr(e).(*ast.CallExpr)
	return ok && u.isErrorCall(e)
}

// mayHold reports whether v's error set has the error that pat names; a
// test for another one is E0301. An enum's variant always passes.
func (u *unit) mayHold(v, pat ast.Expr) bool {
	of, in := u.tab.Get(u.b.TypeOf(pat.ID())), u.tab.Get(u.b.TypeOf(v.ID()))
	if of.Kind != types.KErrorSet {
		return true
	}
	return in.Kind == types.KErrorSet && u.tab.Subset(of.Errors, in.Errors)
}

// memberName is the pattern text of an error, with or without its fields, or
// of a payload-free variant that e names.
func (u *unit) memberName(e ast.Expr) (string, bool) {
	e = unparenExpr(e)
	if call, ok := e.(*ast.CallExpr); ok {
		if !u.isErrorCall(e) {
			return "", false
		}
		return u.shortText(call.Fun)
	}
	switch u.b.use(e.ID()).Kind {
	case UseError:
	case UseVariant:
		if s, ok := e.(*ast.FieldExpr); ok {
			if _, generic := s.X.(*ast.IndexExpr); generic {
				// A pattern takes no type arguments: G[int].None is .None.
				return "." + u.c.cfg.Interner.Str(s.Name.Name), true
			}
		}
	default:
		return "", false
	}
	return u.shortText(e)
}

// isErrorCall reports whether e is an error's constructor call.
func (u *unit) isErrorCall(e ast.Expr) bool {
	call, ok := unparenExpr(e).(*ast.CallExpr)
	if !ok {
		return false
	}
	r := u.ref(call.Fun)
	if r.Kind != resolve.RefItem {
		return false
	}
	_, ok = u.c.declOfItem(u.c.cfg.Items.Get(types.ItemID(r.A))).(*types.ErrorDecl)
	return ok
}

// errorOperand reports whether x is an error value and op an equality: the
// other operand is then checked on its own, so an error outside x's exact
// set is E0308 as every `==` on errors is, not a mismatch of two sets.
func (u *unit) errorOperand(op ast.TokenKind, x types.TypeID) bool {
	return (op == ast.TokEqEq || op == ast.TokNotEq) && x != types.NoType && u.tab.Kind(x) == types.KErrorSet
}
