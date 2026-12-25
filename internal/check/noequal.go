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
		from := ""
		if strings.Contains(text, "simd.") {
			from = ", with `import std.simd`"
		}
		u.b.Diags[n].Alt("`" + text + "`" + from)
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
		of := func(x string, okX bool, pat ast.Expr) string {
			p, ok := u.memberName(pat)
			if !ok || !okX {
				return ""
			}
			if e.Op == ast.TokNotEq {
				return "(" + x + " is " + p + ")"
			}
			return x + " is " + p
		}
		if s := of(x, okX, e.Y); s != "" {
			return s
		}
		return of(y, okY, e.X)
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
	return fn + "(" + x + view + ", " + y + view + ")"
}

// memberName is the pattern text of an error, with or without its fields, or
// of a payload-free variant that e names.
func (u *unit) memberName(e ast.Expr) (string, bool) {
	e = unparenExpr(e)
	if call, ok := e.(*ast.CallExpr); ok {
		r := u.ref(call.Fun)
		if r.Kind != resolve.RefItem {
			return "", false
		}
		if _, ok := u.c.declOfItem(u.c.cfg.Items.Get(types.ItemID(r.A))).(*types.ErrorDecl); !ok {
			return "", false
		}
		return u.shortText(call.Fun)
	}
	if k := u.b.use(e.ID()).Kind; k != UseError && k != UseVariant {
		return "", false
	}
	return u.shortText(e)
}

// errorOperand reports whether x is an error value and op an equality: the
// other operand is then checked on its own, so an error outside x's exact
// set is E0308 as every `==` on errors is, not a mismatch of two sets.
func (u *unit) errorOperand(op ast.TokenKind, x types.TypeID) bool {
	return (op == ast.TokEqEq || op == ast.TokNotEq) && x != types.NoType && u.tab.Kind(x) == types.KErrorSet
}
