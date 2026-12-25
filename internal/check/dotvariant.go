// Why: `.Red` names a variant whose enum the expected type gives. It means
// exactly `Color.Red`, so it must take the long form's path wherever a type
// is known, wait for one where another part of the expression decides it,
// and otherwise say what to write.
//
// What: dotVariant (`.Red`, `.Circle(r: 2)`), enumOf and dotFunc, awaitsEnum
// and hintEnums (what waits, and the enum an open type already names),
// enumOperands (`==` and `!=`), dotUnknown (E0711), the constant fold's
// dotBinary and dotValue, dotArg (a bracket argument), and VariantGiven, the
// record of a `Color.Red` that could be `.Red`.
//
// How: the head comes from the expected type instead of a name; the rest is
// variantValue and construct, as for `T.Name`. An expected type is looked
// through `&`, `mut`, `?` and `E!` to find the enum, which converts nothing:
// the value is still the enum's, and expr judges it as it judges the long
// form. Arguments, arms, elements and operands that need a type are checked
// after those that give one.

package check

import (
	"sort"

	"mk/internal/ast"
	"mk/internal/diag"
	"mk/internal/resolve"
	"mk/internal/source"
	"mk/internal/types"
)

// VariantGiven reports whether the FieldExpr id, a `T.Variant` value or the
// callee of its construction, stands where the expected type is that enum,
// so that `.Variant` there means the same. It says nothing of layout: a
// value alone on its line keeps its full name (no statement starts with a
// dot). A place that only another part would decide after the rewrite (`F`'s
// first argument in `F(Color.Red, c)`) is not marked, nor is one in a contract
// clause or a fields loop (markGiven). Ask the Body of the unit that holds the
// node.
func (b *Body) VariantGiven(id ast.NodeID) bool { return b.variantGiven.Has(id, b.Base) }

// markGiven records fe, a variant of the enum of t written `T.Name`, when
// want is that same type (VariantGiven). A fields-loop copy marks nothing:
// its types differ from copy to copy. Nor does a contract clause: a caller
// that passes its own const parameter on restates the clause as it is spelled.
func (u *unit) markGiven(fe ast.Expr, t, want types.TypeID) {
	if want == types.NoType || t != want || u.copyAt >= 0 || u.inContract {
		return
	}
	if h, _, ok := u.enumOf(want); !ok || u.tab.Get(t).Item != h.it.ID {
		return
	}
	b := u.b
	b.slot(fe.ID())
	if b.variantGiven.w == nil {
		b.variantGiven = newBits(len(b.Types))
	}
	b.variantGiven.set(fe.ID(), b.Base)
}

// longVariant is the FieldExpr of e when e, already typed, is `T.Name` or
// `T.Name(..)`, a variant written in full.
func (u *unit) longVariant(e ast.Expr) *ast.FieldExpr {
	e = unparenExpr(e)
	k := u.useOf(e.ID()).Kind
	if ce, ok := e.(*ast.CallExpr); ok && k == UseConstruct {
		e = ce.Fun
	} else if k != UseVariant {
		return nil
	}
	fe, ok := e.(*ast.FieldExpr)
	if !ok || u.ref(fe).Kind == resolve.RefItem { // `lib.S(..)`, a struct's
		return nil
	}
	return fe
}

// enumOf is the enum that expected type t names, through references,
// optionals and error unions, as a head whose generic arguments are still to
// infer, and the enum's type itself.
func (u *unit) enumOf(t types.TypeID) (head, types.TypeID, bool) {
	for {
		switch ty := u.tab.Get(t); ty.Kind {
		case types.KRef, types.KMut, types.KOptional, types.KErrorUnion:
			t = ty.Elem
			continue
		case types.KNamed:
			it := u.c.cfg.Items.Get(ty.Item)
			if it.Kind != types.KindEnum {
				break
			}
			u.x.rec.shape(it.Key)
			return head{t: u.tab.Named(it.ID, nil), it: it, open: len(u.c.genericsOf(it)) > 0}, t, true
		}
		return head{}, types.NoType, false
	}
}

// dotVariant types `.Name` (call nil) or `.Name(..)` against want.
func (u *unit) dotVariant(e *ast.VariantExpr, call *ast.CallExpr, want types.TypeID) types.TypeID {
	fail := func() types.TypeID {
		if call != nil {
			u.walkArgs(call)
		}
		return types.Poison
	}
	if e.Name == nil || want == types.Poison {
		return fail()
	}
	h, t := head{}, types.NoType
	if want == types.NoType {
		it, ok := u.dotHints[e.ID()]
		if !ok {
			u.dotUnknown(e, call)
			return fail()
		}
		u.x.rec.shape(it.Key)
		h = head{t: u.tab.Named(it.ID, nil), it: it, open: len(u.c.genericsOf(it)) > 0}
	} else {
		var ok bool
		if h, t, ok = u.enumOf(want); !ok {
			u.err(diag.E0301, e.Span(), "`."+u.c.cfg.Interner.Str(e.Name.Name)+"` names a variant of the expected type, and `"+u.str(want)+"` is no enum").
				Text("expected", u.str(want)).Text("found", "a variant")
			return fail()
		}
	}
	if !u.enumVisible(e, h.it) {
		return fail()
	}
	mb, ok := u.memberOf(h.t, e.Name)
	if ok && mb.Kind != MemberVariant {
		u.dotFunc(e, h)
		ok = false
	}
	if !ok {
		fail()
		if t == want {
			return t // the type is known, and completion after the dot reads it
		}
		return types.Poison
	}
	if call != nil {
		return u.construct(call, h, int(mb.Field), e, t)
	}
	return u.variantValue(e, e.Name, h, mb.Field, t)
}

// enumVisible is E0204 for a variant of an enum this module may not name:
// an exported signature or field can hold one, and `lib.Hidden.A` is refused
// where it stands.
func (u *unit) enumVisible(e *ast.VariantExpr, it *types.Item) bool {
	u.x.rec.signature(it.Key)
	access := u.c.canSee(u.accessFrom(), it)
	if access == accessAllowed {
		return true
	}
	name := u.c.cfg.Interner.Str(it.Name)
	if access == accessSealed {
		u.sealedName(e.Span(), it, name)
		return false
	}
	mod := u.c.cfg.Items.Module(it.Module).Path
	u.err(diag.E0204, e.Span(), "`"+name+"` is not exported by `"+mod+"`").In(diag.PhaseTypes).
		Text("item", name).Loc("declared_at", it.Span).Text("module", mod).
		Alt("export `" + name + "` from `" + mod + "`")
	return false
}

// dotFunc is E0203 for `.New` where New is a function of the enum: the short
// form names variants only.
func (u *unit) dotFunc(e *ast.VariantExpr, h head) {
	nm := u.c.cfg.Interner.Str(e.Name.Name)
	spell, ok := u.spellEnum(h.it)
	if !ok {
		spell = u.c.cfg.Interner.Str(h.it.Name)
	}
	u.err(diag.E0203, e.Name.Span(), "`"+nm+"` is a function of `"+u.str(h.t)+"`, not a variant; write `"+spell+"."+nm+"`").
		Text("type", u.str(h.t)).Fact("members", diag.TextList(nm)).
		Alt("write `" + spell + "." + nm + "`")
}

// dotUnknown is E0711 for a variant with no expected type. It names the
// enums in scope that have the variant; with exactly one, the fix writes it.
func (u *unit) dotUnknown(e *ast.VariantExpr, call *ast.CallExpr) {
	nm := u.c.cfg.Interner.Str(e.Name.Name)
	names := u.enumsWith(e.Name.Name, call != nil)
	msg := "nothing here gives the enum of `." + nm + "`"
	if len(names) == 1 {
		msg += "; write `" + names[0] + "." + nm + "`"
	}
	d := u.err(diag.E0711, e.Span(), msg).Text("param", "T")
	if len(names) == 1 {
		at := e.Span()
		// Compiles, not proven: a generic callee's bound may still refuse it.
		d.Fix(diag.Fix{Class: diag.Compiles, Edits: []diag.Edit{{Span: source.Span{File: at.File, Start: at.Start, End: at.Start}, Text: names[0]}},
			Why: "`" + names[0] + "` is the one enum in scope with this variant"})
		return
	}
	for i, n := range names {
		if i == 3 {
			break
		}
		d.Alt("write `" + n + "." + nm + "`")
	}
	if len(names) == 0 {
		d.Alt("write the enum's name before the dot")
	}
}

// enumsWith spells the enums this file can name (its module's, and the
// exported ones of its imports) that have variant name, with a payload or
// without one as asked; sorted.
func (u *unit) enumsWith(name source.Symbol, payload bool) []string {
	if u.fx == nil {
		return nil
	}
	mods := []types.ModuleID{u.m.ID}
	for _, b := range u.fx.info.Imports {
		if b.Module != types.NoModule && b.Module != u.m.ID {
			mods = append(mods, b.Module)
		}
	}
	var out []string
	seen := map[types.ItemID]bool{}
	for _, id := range mods {
		om := u.c.module(id)
		if om == nil {
			continue
		}
		u.x.rec.exports(types.ModuleKey(u.c.cfg.Items.Module(id).Path))
		for _, iid := range om.itemIDs() {
			it := u.c.cfg.Items.Get(iid)
			if it.Kind != types.KindEnum || seen[iid] || u.c.canSee(u.accessFrom(), it) != accessAllowed {
				continue
			}
			seen[iid] = true
			u.x.rec.signature(it.Key)
			d, ok := it.Decl.(*types.EnumDecl)
			if !ok {
				continue
			}
			for _, v := range d.Variants {
				if v.Name == name && len(v.Fields) > 0 == payload {
					if s, ok := u.spellEnum(it); ok {
						out = append(out, s)
					}
				}
			}
		}
	}
	sort.Strings(out)
	return out
}

// spellEnum spells enum it as this file names it: `E`, or `lib.E` through
// the file's import; false when the file does not import its module.
func (u *unit) spellEnum(it *types.Item) (string, bool) {
	in := u.c.cfg.Interner
	if it.Module == u.m.ID {
		return in.Str(it.Name), true
	}
	if u.fx != nil {
		for _, b := range u.fx.info.Imports {
			if b.Module == it.Module {
				return in.Str(b.Name) + "." + in.Str(it.Name), true
			}
		}
	}
	return "", false
}

// awaitsEnum reports whether e has no type of its own because of a
// `.Variant` in it: the variant itself, or a form whose every part that
// could decide (a borrow's operand, `some(..)`, the elements, the arms) is
// one.
func (u *unit) awaitsEnum(e ast.Expr) bool {
	switch e := e.(type) {
	case *ast.VariantExpr:
		return true
	case *ast.ParenExpr:
		return u.awaitsEnum(e.X)
	case *ast.UnaryExpr:
		return (e.Op == ast.TokAmp || e.Op == ast.TokMut) && u.awaitsEnum(e.X)
	case *ast.CallExpr:
		if _, ok := e.Fun.(*ast.VariantExpr); ok {
			return true
		}
		x := u.someArg(e)
		return x != nil && u.awaitsEnum(x)
	case *ast.ArrayLit:
		for _, x := range e.Elems {
			if !u.awaitsEnum(x) {
				return false
			}
		}
		return len(e.Elems) > 0
	case *ast.RepeatLit:
		return u.awaitsEnum(e.Value)
	case *ast.RecordLit:
		for _, f := range e.Fields {
			if f != nil && f.Value != nil && u.awaitsEnum(f.Value) {
				return true
			}
		}
	case *ast.IfStmt, *ast.MatchStmt:
		vs := armValues(e, nil)
		for _, x := range vs {
			if !u.awaitsEnum(x) {
				return false
			}
		}
		return len(vs) > 0
	}
	return false
}

// someArg is x of `some(x)`, nil for any other call.
func (u *unit) someArg(e *ast.CallExpr) ast.Expr {
	id, ok := e.Fun.(*ast.Ident)
	if !ok || id.Name != source.SymSome || len(e.Args) != 1 || e.Args[0] == nil {
		return nil
	}
	if r := u.ref(id); r.Kind != resolve.RefUniverse || source.Symbol(r.A) != source.SymSome {
		return nil
	}
	return e.Args[0].Value
}

// armValues appends the last-line expressions of a value if's or match's
// arms, nested last-line constructs included.
func armValues(n ast.Node, out []ast.Expr) []ast.Expr {
	switch n := n.(type) {
	case *ast.Block:
		if n == nil || len(n.Stmts) == 0 {
			return out
		}
		switch l := n.Stmts[len(n.Stmts)-1].(type) {
		case *ast.ExprStmt:
			return append(out, l.X)
		case *ast.IfStmt, *ast.MatchStmt:
			return armValues(l, out)
		}
	case *ast.IfStmt:
		out = armValues(n.Then, out)
		if n.Else != nil {
			out = armValues(n.Else, out)
		}
	case *ast.MatchStmt:
		for _, a := range n.Arms {
			if a != nil {
				out = armValues(a.Body, out)
			}
		}
	}
	return out
}

// hintEnums records, for the variants of e, the enums that w names where its
// generic arguments are still open (`Tree[T]` for `.Leaf(v: 1)`). all is
// true when every variant got one, payload when one of them is constructed
// with a field that does not wait itself, which can bind those arguments.
func (u *unit) hintEnums(e ast.Expr, w types.TypeID) (all, payload bool) {
	ty := u.tab.Get(w)
	elem := func(x ast.Expr, kinds ...types.TypeKind) (bool, bool) {
		for _, k := range kinds {
			if ty.Kind == k {
				return u.hintEnums(x, ty.Elem)
			}
		}
		return !u.awaitsEnum(x), false
	}
	switch e := e.(type) {
	case *ast.VariantExpr:
		return u.hintEnum(e, w), false
	case *ast.ParenExpr:
		return u.hintEnums(e.X, w)
	case *ast.UnaryExpr:
		if e.Op == ast.TokAmp {
			return elem(e.X, types.KRef)
		}
		return elem(e.X, types.KMut)
	case *ast.CallExpr:
		if v, ok := e.Fun.(*ast.VariantExpr); ok {
			for _, a := range e.Args {
				payload = payload || a != nil && a.Value != nil && !u.awaitsEnum(a.Value)
			}
			return u.hintEnum(v, w), payload
		}
		if x := u.someArg(e); x != nil {
			return elem(x, types.KOptional)
		}
	case *ast.ArrayLit:
		return u.hintAll(e.Elems, func(x ast.Expr) (bool, bool) { return elem(x, types.KArray) })
	case *ast.RepeatLit:
		return elem(e.Value, types.KArray)
	case *ast.RecordLit:
		all = true
		for _, f := range e.Fields {
			if f == nil || f.Name == nil || f.Value == nil || !u.awaitsEnum(f.Value) {
				continue
			}
			found := false
			for _, x := range ty.Fields {
				if x.Name == f.Name.Name {
					a, p := u.hintEnums(f.Value, x.Type)
					found, payload = a, payload || p
				}
			}
			all = all && found
		}
		return all, payload
	case *ast.IfStmt, *ast.MatchStmt:
		return u.hintAll(armValues(e, nil), func(x ast.Expr) (bool, bool) { return u.hintEnums(x, w) })
	}
	return true, false
}

func (u *unit) hintAll(xs []ast.Expr, hint func(ast.Expr) (bool, bool)) (all, payload bool) {
	all = true
	for _, x := range xs {
		a, p := hint(x)
		all, payload = all && a, payload || p
	}
	return all, payload
}

func (u *unit) hintEnum(e *ast.VariantExpr, w types.TypeID) bool {
	h, _, ok := u.enumOf(w)
	if !ok {
		return false
	}
	if u.dotHints == nil {
		u.dotHints = map[ast.NodeID]*types.Item{}
	}
	u.dotHints[e.ID()] = h.it
	return true
}

// dotLater reports whether argument e, whose parameter type w is open, waits
// for the other arguments and the expected result: it does unless its
// payload can bind what is open, as the long form's does. A record for a
// bare `T` never waits: nothing else gives a record's type.
func (in *infer) dotLater(e ast.Expr, w types.TypeID) bool {
	u := in.u
	if !u.awaitsEnum(e) {
		return false
	}
	if _, ok := unparenExpr(e).(*ast.RecordLit); ok && u.tab.Kind(w) == types.KInfer {
		return false
	}
	all, payload := u.hintEnums(e, w)
	return !(all && payload)
}

// enumOperands types the operands of e when one side or both wait for an
// enum: the other side first, whose type is the expected one.
func (u *unit) enumOperands(e *ast.BinaryExpr, xWaits, yWaits bool) (x, y types.TypeID) {
	if xWaits && !yWaits {
		y = u.unhandledOperand(e.Y, u.operand(e.Y, types.NoType))
		return u.unhandledOperand(e.X, u.operand(e.X, y)), y
	}
	// Both waiting: the left side's E0711 is the one report.
	x = u.unhandledOperand(e.X, u.operand(e.X, types.NoType))
	return x, u.unhandledOperand(e.Y, u.operand(e.Y, x))
}

// dotName is the variant's name when e is a payload-free `.Name`.
func dotName(e ast.Expr) *ast.VariantExpr {
	v, _ := unparenExpr(e).(*ast.VariantExpr)
	return v
}

// dotBinary folds `==` or `!=` with `.Name` on one side: the other side's
// value gives the enum (folder.enums).
func (f *folder) dotBinary(e *ast.BinaryExpr) (fval, bool, bool) {
	dot, other := dotName(e.X), e.Y
	if dot == nil {
		dot, other = dotName(e.Y), e.X
	}
	o, ok, p := f.fold(other)
	if !ok {
		return o, false, p
	}
	v, ok := f.dotValue(dot, o.t)
	if !ok {
		return f.notConst(dot)
	}
	if other == e.X {
		return f.enumBinary(e, o, v)
	}
	return f.enumBinary(e, v, o)
}

// dotValue folds `.Name` of enum type t.
func (f *folder) dotValue(e *ast.VariantExpr, t types.TypeID) (fval, bool) {
	c := f.m.c
	if !f.enums || e.Name == nil || t == types.NoType || t == types.Poison || !c.plainEnum(t) {
		return fval{}, false
	}
	return f.variantNamed(c.cfg.Items.Get(c.cfg.Types.Get(t).Item), e.Name.Name)
}

// dotArg is `G[.A]`, a const argument whose generic's declared type is the
// enum (variantArg's rule).
func (x *tctx) dotArg(e *ast.VariantExpr, want types.TypeID) (types.ConstArg, bool) {
	c := x.m.c
	if want == types.Poison || e.Name == nil {
		return types.ConstArg{}, false
	}
	nm := c.cfg.Interner.Str(e.Name.Name)
	if want == types.NoType || c.hasHole(want) || x.tab().Kind(want) != types.KNamed || c.cfg.Items.Get(x.tab().Get(want).Item).Kind != types.KindEnum {
		found := "a const argument"
		if want != types.NoType && !c.hasHole(want) {
			found = "`" + x.str(want) + "`"
		}
		paramFact(x.errorf(diag.E0705, e.Span(), "`."+nm+"` names a variant of the expected type, and "+found+" gives no enum here"), x.constParam)
		return types.ConstArg{}, false
	}
	it := c.cfg.Items.Get(x.tab().Get(want).Item)
	f := &folder{m: x.m, fx: x.fx, rec: x.rec, enums: true}
	if v, ok := f.dotValue(e, want); ok {
		return types.ConstArg{Kind: types.CAValue, Value: v.enum}, true
	}
	d, _ := c.declOfItem(it).(*types.EnumDecl)
	x.rec.signature(it.Key)
	if d != nil {
		var names []string
		for _, v := range d.Variants {
			if v.Name == e.Name.Name {
				msg := "a variant is a const argument only of an enum with no payload in any variant"
				if c.plainEnum(want) {
					msg = "a const argument must be a compile-time constant" // its layout is not final yet (variantConst)
				}
				paramFact(x.errorf(diag.E0705, e.Span(), msg), x.constParam)
				return types.ConstArg{}, false
			}
			names = append(names, c.cfg.Interner.Str(v.Name))
		}
		sort.Strings(names)
		x.errorf(diag.E0203, e.Name.Span(), "`"+x.str(want)+"` has no member `"+nm+"`").
			Text("type", x.str(want)).Fact("members", diag.TextList(names...))
	}
	return types.ConstArg{}, false
}
