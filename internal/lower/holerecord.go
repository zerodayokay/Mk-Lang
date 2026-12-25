// Why: `Print(w, "{name}: {n}", (n: xs.Len()))` means the call with the
// record `(name: name, n: xs.Len())`, so it must lower to that call's MIR.
//
// What: holeRecord, the record of a call whose format has holes that read the
// scope, and holeBorrow, the reference to one that is lent.
//
// How: check gives the values the holes add (Input.FormatArgs) and a record
// type with a field for each, `T` for a copy and `&T` for a loan. They are
// read before the written fields run: the copies first, then the loans, the
// order the fields of a written record have. A loan formed before a written
// field changes what it lends is the borrow checker's error.

package lower

import (
	"mk/internal/ast"
	"mk/internal/check"
	"mk/internal/mir"
	"mk/internal/source"
	"mk/internal/types"
)

// holeRecord is the record of type t with the fields args, from the holes of
// a format, and those of rec, the written record, nil when it is left out.
func (bl *builder) holeRecord(t types.TypeID, args []check.FormatArg, rec *ast.RecordLit) mir.Rvalue {
	rt := bl.tab.Get(t)
	field := func(name source.Symbol) uint32 {
		for k, f := range rt.Fields {
			if f.Name == name {
				return uint32(k)
			}
		}
		return 0
	}
	// es are the values read or computed, lent those borrowed.
	var es, lent []ast.Expr
	var at, lentAt []uint32
	for _, a := range args {
		k := field(a.Name)
		if rt.Fields[k].Type != bl.typeOf(a.X) {
			lent, lentAt = append(lent, a.X), append(lentAt, k)
		} else {
			es, at = append(es, a.X), append(at, k)
		}
	}
	copies := len(es)
	if rec != nil {
		for _, f := range rec.Fields {
			v := f.Value
			if v == nil {
				v = f.Name
			}
			es, at = append(es, v), append(at, field(f.Name.Name))
		}
	}
	var got []mir.Operand
	ops := make([]mir.Operand, len(rt.Fields))
	if len(lent) == 0 {
		got = bl.fieldOperands(es)
	} else {
		for i, e := range es[:copies] {
			op := bl.operand(e)
			if bl.readsLate(op) && (!bl.inertAfter(es[i+1:], op) || bl.lentRead(lent, op)) {
				op = bl.slotAfter(op, e.Span(), i, func(j int) (*mir.Operand, source.Span) { return &got[j], es[j].Span() })
			}
			got = append(got, op)
		}
		for i, e := range lent {
			ops[lentAt[i]] = bl.holeBorrow(e, rt.Fields[lentAt[i]].Type)
		}
		got = append(got, bl.fieldOperands(es[copies:])...)
	}
	bl.keepWrittenOrder(got, at, es)
	for i, k := range at {
		ops[k] = got[i]
	}
	return mir.Rvalue{Kind: mir.RvAggregate, Agg: mir.AggRecord, Type: t, Ops: bl.b.AddOperands(ops...)}
}

// lentRead reports whether lending one of es reads what a loan x keeps could
// cover.
func (bl *builder) lentRead(es []ast.Expr, x mir.Operand) bool {
	if bl.keepsLoans(x) {
		for _, e := range es {
			if bl.readsLent(e, x.Place.Local) {
				return true
			}
		}
	}
	return false
}

// holeBorrow lends the place e as t: `&e`, or `&*e` for a `mut T`.
func (bl *builder) holeBorrow(e ast.Expr, t types.TypeID) mir.Operand {
	var rv mir.Rvalue
	if u := bl.in.Use(e.ID()); u.Kind == UseConst {
		rv = mir.Rvalue{Kind: mir.RvGlobalRef, Item: u.Item, Type: t}
	} else {
		p := bl.place(e)
		if bl.tab.Kind(bl.typeOf(e)) == types.KMut {
			p = bl.deref(p, e.Span())
		}
		rv = bl.ref(mir.Shared, p, t)
	}
	l := bl.newTemp(t, e.Span())
	bl.assign(bl.b.Place(l), rv, e.Span())
	return bl.valueOfTemp(l, e.Span())
}
