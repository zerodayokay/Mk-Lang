// Why: an array where a slice is expected, and a `mut []T` where a `[]T` is,
// each need one short edit, but the right one depends on what the expression
// is: a place can be viewed, a temporary has to live somewhere first, and a
// local cannot be viewed past the end of its function.
//
// What: arrayViewHint, constViewFix, arrayViewFix and sliceViewFix (the next
// step E0301 names), mutPlace (whether a place can be borrowed `mut`), leaves
// and localBytes (whether the value goes straight out in a `return`), and
// shortText (an expression as a message quotes it).
//
// How: everything is read from the types and uses the unit already recorded.
// An edit is offered only for a place, never repeats an operand, and is
// recompiled by the driver before it is shown as `compiles`. Where check
// can already tell that the edit would be refused later, or cannot tell
// whether it would, there is a try line or nothing.

package check

import (
	"strings"

	"mk/internal/ast"
	"mk/internal/diag"
	"mk/internal/resolve"
	"mk/internal/source"
	"mk/internal/types"
)

// maxQuoted is the longest expression text a message quotes.
const maxQuoted = 40

// shortText is e as written with single blanks, when it is one line of at
// most maxQuoted bytes that exprText spells in full.
func (u *unit) shortText(e ast.Expr) (string, bool) {
	whole := true
	ast.Inspect(e, func(n ast.Node) bool {
		// exprText joins a unary operator to its operand, which is no
		// spelling of `mut x` and `try F()`.
		if x, ok := n.(*ast.UnaryExpr); ok && (x.Op == ast.TokMut || x.Op == ast.TokTry) {
			whole = false
		}
		return whole
	})
	if !whole {
		return "", false
	}
	var b strings.Builder
	u.c.exprText(&b, e)
	s := b.String()
	if s == "" || len(s) > maxQuoted || strings.Contains(s, "...") || strings.ContainsAny(s, "\n`") {
		return "", false
	}
	return s, true
}

// arrayViewHint completes E0301 for an array e of []elem's or mut []elem's
// own element type where that slice is expected (mut says which). A place
// gets the edit that views it, one that no `mut` can reach gets none, and a
// value is bound to a local first.
func (u *unit) arrayViewHint(d *diag.Diagnostic, e ast.Expr, mut bool) {
	if _, ok := e.(*ast.ParenExpr); ok {
		return // the expression inside is reported too, and carries the hint
	}
	if isName(e) && u.b.use(e.ID()).Kind == UseConst {
		if !mut { // a const has no other view
			u.constViewFix(d, e)
		}
		return
	}
	leaves := u.returnAt != nil && u.leaves(u.returnAt, e)
	if !u.isPlace(e) {
		switch {
		case isName(e):
		case leaves:
			d.Alt("return the array itself, or fill a slice the caller passes in: a view of an array made here ends with this function")
		case mut:
			d.Alt("bind the array to a `var` local first and use `mut x[..]` of that local `x`: the view lasts as long as the local")
		default:
			d.Alt("bind the array to a local first and use `x[..]` of that local `x`: the view lasts as long as the local")
		}
		return
	}
	if name, ok := u.localBytes(e); ok && leaves {
		d.Alt("return the array itself, or fill a slice the caller passes in: a view of the local `" + name + "` ends with this function")
		return
	}
	if mut {
		switch can, name := u.mutPlace(e); can {
		case mutNeedsCopy:
			t, ok := u.shortText(e)
			rest, after := strings.CutPrefix(t, name)
			if !ok || !after {
				rest = ""
			}
			d.Alt("`" + name + "` has no `var` form here: copy it to a `var` local `y` first, then write `mut y" + rest + "[..]`, which changes the copy")
			return
		case mutNeedsVar:
			t, ok := u.shortText(e)
			if !ok {
				t = name
			}
			d.Alt("declare `" + name + "` with `var`, then write `mut " + t + "[..]`")
			return
		case mutNo, mutUnknown:
			return
		}
	}
	u.arrayViewFix(d, e, mut)
}

// isName reports whether e is a name or a dotted path.
func isName(e ast.Expr) bool {
	switch e.(type) {
	case *ast.Ident, *ast.FieldExpr:
		return true
	}
	return false
}

// constViewFix offers `&e` on the const array e. `e[..]` would be a view of a
// copy, which ends with its statement.
func (u *unit) constViewFix(d *diag.Diagnostic, e ast.Expr) {
	sp := e.Span()
	t, ok := u.shortText(e)
	if !ok || sp.File == source.NoFile || sp.End <= sp.Start {
		return
	}
	text := "&"
	if p, ok := u.plainText(e); ok && e == u.punAt {
		text = p + ": &"
	}
	d.Fix(diag.Fix{Class: diag.Compiles, Edits: []diag.Edit{{Span: source.Span{File: sp.File, Start: sp.Start, End: sp.Start}, Text: text}},
		Why: "`" + t + "` is a const array: `&" + t + "` is a shared view of it"})
}

// arrayViewFix offers `e[..]`, or `mut e[..]`, on the array e. The reason
// says how long the view of a local's own bytes lasts: the edit types either
// way, and only the flow check sees where the view goes.
func (u *unit) arrayViewFix(d *diag.Diagnostic, e ast.Expr, mut bool) {
	sp := e.Span()
	if sp.File == source.NoFile || sp.End <= sp.Start {
		return
	}
	open, tail := "", "[..]"
	if star, ok := e.(*ast.UnaryExpr); ok && star.Op == ast.TokStar {
		open, tail = "(", ")[..]" // `*p[..]` would dereference the view
	}
	kind, loan := "a shared view", "&"
	if mut {
		open, kind, loan = "mut "+open, "an exclusive view", "mut "
	}
	why := "an array where a slice is expected: `[..]` after it makes " + kind
	if mut {
		why = "an array where a `mut` slice is expected: `mut` before it and `[..]` after it make " + kind
	}
	if t, ok := u.shortText(e); ok {
		why = "`" + t + "` is an array: `" + open + t + tail + "` is " + kind + " of it"
		if name, ok := u.localBytes(e); ok {
			why += " while `" + name + "` lives"
		}
		why += " (`" + loan + t + "` also works)"
	}
	edits := []diag.Edit{{Span: source.Span{File: sp.File, Start: sp.End, End: sp.End}, Text: tail}}
	if e == u.punAt {
		if t, ok := u.plainText(e); ok {
			open = t + ": " + open // the shorthand `S(n)` is `n: n`
		}
	}
	if open != "" {
		edits = append([]diag.Edit{{Span: source.Span{File: sp.File, Start: sp.Start, End: sp.Start}, Text: open}}, edits...)
	}
	d.Fix(diag.Fix{Class: diag.Compiles, Edits: edits, Why: why})
}

// sliceViewFix offers the shared view `e[..]` of a `mut []T` e where a `[]T`
// is expected.
func (u *unit) sliceViewFix(d *diag.Diagnostic, e ast.Expr) {
	const lead = "a `mut []T` is passed where a `[]T` is expected as its shared "
	sp := e.Span()
	if sp.File == source.NoFile || sp.End <= sp.Start {
		return
	}
	at := source.Span{File: sp.File, Start: sp.Start, End: sp.Start}
	if e == u.punAt {
		if t, ok := u.plainText(e); ok {
			d.Fix(diag.Fix{Class: diag.Compiles, Edits: []diag.Edit{{Span: at, Text: t + ": &"}}, Why: lead + "reborrow `" + t + ": &" + t + "`"})
			return
		}
	}
	end := source.Span{File: sp.File, Start: sp.End, End: sp.End}
	open, tail := "", "[..]"
	edits := []diag.Edit{{Span: end, Text: tail}}
	switch e.(type) {
	case *ast.Ident, *ast.FieldExpr, *ast.IndexExpr, *ast.CallExpr, *ast.ParenExpr:
	default:
		open, tail = "(", ")[..]"
		edits = []diag.Edit{{Span: at, Text: open}, {Span: end, Text: tail}}
	}
	shown := "`[..]` after it"
	if t, ok := u.shortText(e); ok {
		shown = "`" + open + t + tail + "`"
	}
	d.Fix(diag.Fix{Class: diag.Compiles, Edits: edits, Why: lead + "view: " + shown})
}

// mutState is mutPlace's answer.
type mutState uint8

const (
	mutUnknown   mutState = iota
	mutYes                // a var local, or reached through a mut reference or slice
	mutNo                 // reached through a shared reference or slice, or a global
	mutNeedsVar           // part of a local or parameter not declared var
	mutNeedsCopy          // part of a loop variable or pattern binding, which has no var form
)

// mutPlace says whether place e, already typed, can be borrowed `mut`, and
// for mutNeedsVar and mutNeedsCopy the local it is part of. The innermost reference or
// slice on the path decides, except that nothing behind a shared one can be.
func (u *unit) mutPlace(e ast.Expr) (mutState, string) {
	switch e := e.(type) {
	case *ast.ParenExpr:
		return u.mutPlace(e.X)
	case *ast.Ident:
		switch use := u.b.use(e.ID()); use.Kind {
		case UseLocal:
			if int(use.Local) >= len(u.b.Locals) || u.b.Locals[use.Local].Capture != 0 {
				return mutUnknown, ""
			}
			if u.b.Locals[use.Local].Var {
				return mutYes, ""
			}
			state := mutNeedsVar
			if u.rb != nil && int(use.Local) < len(u.rb.Locals) {
				switch u.rb.Locals[use.Local].Kind {
				case resolve.LocalPattern, resolve.LocalLoop, resolve.LocalElse:
					state = mutNeedsCopy
				}
			}
			return state, u.c.cfg.Interner.Str(e.Name)
		case UseGlobal:
			return mutNo, ""
		}
	case *ast.FieldExpr:
		if u.b.use(e.ID()).Kind == UseField {
			return u.mutBehind(e.X, false)
		}
		return mutNo, "" // a global of another module
	case *ast.IndexExpr:
		return u.mutBehind(e.X, true)
	case *ast.UnaryExpr:
		if e.Op == ast.TokStar && u.tab.Kind(u.b.TypeOf(e.X.ID())) != types.KRawPtr {
			return u.mutBehind(e.X, false)
		}
	}
	return mutUnknown, ""
}

// mutBehind is mutPlace for a part of base: a field, what it refers to, or
// an element.
func (u *unit) mutBehind(base ast.Expr, element bool) (mutState, string) {
	through := false
	t := u.b.TypeOf(base.ID())
	for {
		ty := u.tab.Get(t)
		if ty.Kind == types.KRef {
			return mutNo, ""
		}
		if ty.Kind != types.KMut {
			break
		}
		through, t = true, ty.Elem
	}
	if element {
		switch u.tab.Kind(t) {
		case types.KArray:
		case types.KMutSlice:
			through = true
		case types.KSlice:
			return mutNo, ""
		default:
			return mutUnknown, "" // a type's own Slice impl decides
		}
	}
	inner := base
	for {
		p, ok := inner.(*ast.ParenExpr)
		if !ok {
			break
		}
		inner = p.X
	}
	if !u.isPlace(inner) {
		if through {
			return mutYes, ""
		}
		return mutUnknown, ""
	}
	can, name := u.mutPlace(inner)
	if through && (can == mutNeedsVar || can == mutNeedsCopy) {
		return mutYes, "" // the reference is not written, only what it reaches
	}
	return can, name
}

// localBytes is the local or by-value parameter whose own bytes hold place
// e, reached through no reference, slice or container.
func (u *unit) localBytes(e ast.Expr) (string, bool) {
	for {
		switch x := e.(type) {
		case *ast.ParenExpr:
			e = x.X
			continue
		case *ast.Ident:
			if u.b.use(x.ID()).Kind == UseLocal {
				return u.c.cfg.Interner.Str(x.Name), true
			}
		case *ast.FieldExpr:
			switch u.tab.Kind(u.b.TypeOf(x.X.ID())) {
			case types.KNamed, types.KRecord:
				if u.b.use(x.ID()).Kind == UseField {
					e = x.X
					continue
				}
			}
		case *ast.IndexExpr:
			if u.tab.Kind(u.b.TypeOf(x.X.ID())) == types.KArray {
				e = x.X
				continue
			}
		}
		return "", false
	}
}

// leaves reports whether e is all or part of the value of ret, the operand
// of a `return`: ret itself, a field or element it is built from, or the
// value of one of its arms. A function call's argument is not, since the
// result need not hold it.
func (u *unit) leaves(ret ast.Node, e ast.Expr) bool {
	if ret == ast.Node(e) {
		return true
	}
	switch x := ret.(type) {
	case *ast.ParenExpr, *ast.RecordLit, *ast.RecField, *ast.ArrayLit, *ast.RepeatLit, *ast.Arg,
		*ast.ElseExpr, *ast.IfStmt, *ast.MatchStmt, *ast.Arm, *ast.Block, *ast.ExprStmt:
	case *ast.CallExpr:
		if len(x.Args) == 0 || x.Args[0] == nil || x.Args[0].Name == nil && u.b.use(x.ID()).Kind != UseConstruct {
			return false
		}
	default:
		return false
	}
	found := false
	ast.EachChild(ret, func(n ast.Node) { found = found || u.leaves(n, e) })
	return found
}
