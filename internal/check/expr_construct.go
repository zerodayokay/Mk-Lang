// Why: constructing a struct, variant or error names every field once and
// may infer the type's generic arguments; its diagnostics need precise
// spans. It lives apart from expr_call.go to keep both files under the
// line limit.
//
// What: construct (E0305 missing, unknown, repeated or positional fields,
// E0204 for another module's private fields), positional (the proven fix
// for `Point(x, y)`), the span helpers between and tail, identityArgs.
//
// How: fields are matched by name against the declaration with the type's
// arguments substituted; arguments not written are inferred from the
// fields' values and the expected type.

package check

import (
	"mk/internal/ast"
	"mk/internal/diag"
	"mk/internal/source"
	"mk/internal/types"
)

// construct checks `S(f: e, ..)`, `E.V(..)` or `Err(..)`: every
// field named once (E0305 `missing`, `unknown`, `repeated`, positional,
// payload-free written with parentheses), private fields of another
// module's struct (E0204), generic arguments inferred.
func (u *unit) construct(e *ast.CallExpr, h head, variant int, name ast.Node, want types.TypeID) types.TypeID {
	c := u.c
	if h.it == nil || h.t == types.Poison {
		u.walkArgs(e)
		return types.Poison
	}
	it := h.it
	var fields []types.FieldDecl
	var gens []types.GenericParam
	switch d := c.declOfItem(it).(type) {
	case *types.StructDecl:
		fields, gens = d.Fields, d.Generics
	case *types.ErrorDecl:
		fields = d.Fields
	case *types.EnumDecl:
		if variant < 0 || variant >= len(d.Variants) {
			u.walkArgs(e)
			return types.Poison
		}
		fields, gens = d.Variants[variant].Fields, d.Generics
	default:
		u.walkArgs(e)
		return types.Poison
	}
	u.x.rec.fields(it.Key, true)
	in := u.newInfer(gens, types.NoType)
	in.item = it.ID
	if ty := u.tab.Get(h.t); !h.open && ty.Kind == types.KNamed {
		in.preset(0, ty.Args)
		for i := range in.bound {
			in.checked = append(in.checked, in.bound[i])
		}
	}
	var self types.TypeID
	if it.Kind == types.KindError {
		self = h.t
	} else {
		self = u.tab.Named(it.ID, identityArgs(u.tab, gens))
	}
	tname := u.c.cfg.Interner.Str(it.Name)
	if variant >= 0 {
		tname += "." + u.c.cfg.Interner.Str(c.declOfItem(it).(*types.EnumDecl).Variants[variant].Name)
	}
	var missing, unknown, repeated []string
	positional := false
	seen := make([]bool, len(fields))
	for _, a := range e.Args {
		if a == nil || a.Value == nil {
			continue
		}
		var fieldName *ast.Ident
		pun := false
		if a.Name != nil {
			fieldName = a.Name
		} else if id, ok := a.Value.(*ast.Ident); ok {
			fieldName = id
			pun = true
		} else {
			positional = true
			u.expr(a.Value, types.Poison)
			continue
		}
		k := -1
		for i, f := range fields {
			if f.Name == fieldName.Name {
				k = i
			}
		}
		an := u.c.cfg.Interner.Str(fieldName.Name)
		switch {
		case k < 0:
			unknown = append(unknown, an)
			u.expr(a.Value, types.Poison)
		case seen[k]:
			repeated = append(repeated, an)
			u.expr(a.Value, types.Poison)
		default:
			seen[k] = true
			*u.b.use(a.ID()) = Use{Kind: UseField, Item: it.ID, Index: uint32(k)}
			if pun {
				savedPun := u.punAt
				u.punAt = a.Value
				in.argOrLater(a.Value, fields[k].Type)
				u.punAt = savedPun
			} else {
				in.argOrLater(a.Value, fields[k].Type)
			}
		}
	}
	if !positional && !e.RestZero {
		for i, f := range fields {
			if !seen[i] {
				missing = append(missing, u.c.cfg.Interner.Str(f.Name))
			}
		}
	}
	switch {
	case len(fields) == 0 && it.Kind != types.KindStruct:
		u.err(diag.E0305, e.Span(), "`"+tname+"` has no fields; write it without parentheses").Text("reason", "payload-free").
			Fix(diag.Fix{Class: diag.Proven, Edits: []diag.Edit{{Span: tail(e.Fun.Span(), e.Span()), Text: ""}}, Why: "a payload-free value is written bare"})
	case positional:
		u.positional(e, tname, fields)
	case len(missing) > 0 || len(unknown) > 0 || len(repeated) > 0:
		d := u.err(diag.E0305, e.Span(), "`"+tname+"` names its fields exactly once each")
		if len(missing) > 0 {
			d.Fact("missing", diag.TextList(missing...))
		}
		if len(unknown) > 0 {
			d.Fact("unknown", diag.TextList(unknown...))
		}
		if len(repeated) > 0 {
			d.Text("reason", "repeated").Fact("repeated", diag.TextList(repeated...))
		}
	}
	if it.Kind == types.KindStruct {
		from := u.accessFrom()
		for _, f := range fields {
			if access := c.canSeeField(from, it, f); access != accessAllowed {
				fn := u.c.cfg.Interner.Str(f.Name)
				if access == accessSealed {
					u.b.Diags = append(u.b.Diags, sealedField(e.Span(), it, fn, tname))
				} else {
					u.err(diag.E0204, e.Span(), "`"+tname+"` has private fields and cannot be constructed outside its module").In(diag.PhaseTypes).
						Text("field", fn).Text("type", tname)
				}
				break
			}
		}
	}
	if it.Kind == types.KindError {
		if e.RestZero && !positional && len(fields) > 0 {
			for i, f := range fields {
				if !seen[i] {
					u.checkRestZeroField(e.RestZeroSpan, u.c.cfg.Interner.Str(f.Name), f.Type)
				}
			}
		}
		*u.b.use(e.ID()) = Use{Kind: UseConstruct, Item: it.ID}
		return self
	}
	if want != types.NoType && want != types.Poison && in.open(in.at(self)) {
		in.unify(in.at(self), want)
	}
	in.lateArgs()
	nameAt := e.Fun.Span()
	if name != nil {
		nameAt = name.Span()
	}
	inst, ok := in.finish(nameAt, e.Span())
	idx := uint32(0)
	if variant >= 0 {
		idx = uint32(variant)
	}
	*u.b.use(e.ID()) = Use{Kind: UseConstruct, Item: it.ID, Index: idx, Inst: inst}
	if !ok {
		return types.Poison
	}
	if e.RestZero && !positional && len(fields) > 0 {
		for i, f := range fields {
			if !seen[i] {
				u.checkRestZeroField(e.RestZeroSpan, u.c.cfg.Interner.Str(f.Name), in.final(f.Type))
			}
		}
	}
	return in.final(self)
}

// checkRestZeroField checks that an omitted field filled by `..zero` is not
// linear and is zero-valid, reporting E0701 at the `..zero` span otherwise.
func (u *unit) checkRestZeroField(at source.Span, fieldName string, ft types.TypeID) {
	if ft == types.Poison || ft == types.NoType {
		return
	}
	u.c.shapeReads(u.env, ft, u.x.rec)
	if u.c.FactsIn(u.env, ft).Kind == types.Linear {
		ts := u.str(ft)
		u.b.Diags = append(u.b.Diags, diag.New(diag.E0701, at, "field `"+fieldName+"` of type `"+ts+"` is linear and cannot be zero-initialized: write `"+fieldName+": ...` explicitly").
			Text("field", fieldName).Text("bound", boundZeroValid).Text("type", ts))
		return
	}
	if !u.c.zeroValid(u.env, ft, u.x.rec, map[types.TypeID]bool{}) {
		ts := u.str(ft)
		u.b.Diags = append(u.b.Diags, diag.New(diag.E0701, at, "field `"+fieldName+"` of type `"+ts+"` is not zero-valid: write `"+fieldName+": ...` explicitly").
			Text("field", fieldName).Text("bound", boundZeroValid).Text("type", ts))
	}
}

// positional is E0305 for `Point(x, y)`: construction names every
// field; the fix is proven when the bare names are the fields in order.
func (u *unit) positional(e *ast.CallExpr, tname string, fields []types.FieldDecl) {
	d := u.err(diag.E0305, e.Span(), "construction names every field: `"+tname+"(f: v, ..)`").Text("reason", "positional")
	if len(e.Args) != len(fields) {
		return
	}
	var edits []diag.Edit
	for i, a := range e.Args {
		id, ok := a.Value.(*ast.Ident)
		if a.Name != nil || !ok || id.Name != fields[i].Name {
			return
		}
		edits = append(edits, diag.Edit{Span: between(id.Span(), id.Span()), Text: u.c.cfg.Interner.Str(id.Name) + ": "})
	}
	d.Fix(diag.Fix{Class: diag.Proven, Edits: edits, Why: "the names are the fields in order"})
}

// between is the span from a's start to b's start: the text before b.
func between(a, b source.Span) source.Span {
	return source.Span{File: a.File, Start: a.Start, End: b.Start}
}

// tail is the span from a's end to b's end: the text after a inside b.
func tail(a, b source.Span) source.Span {
	return source.Span{File: a.File, Start: a.End, End: b.End}
}

// identityArgs are a generic item's own parameters as arguments: the type
// of its values inside its declaration, which infer substitutes.
func identityArgs(tab *types.Table, gens []types.GenericParam) []types.GenericArg {
	out := make([]types.GenericArg, len(gens))
	for i, g := range gens {
		if g.Const {
			out[i] = types.ConstGenericArg(types.ConstArg{Kind: types.CAParam, Param: uint32(i), Type: g.Type})
		} else {
			out[i] = types.TypeArg(tab.Param(uint32(i)))
		}
	}
	return out
}
