// Why: a constructor's fields and a record literal's fields evaluate as a
// call's arguments do: every ordinary field left to right, then the written
// &p and mut p fields, each place with its index expressions and bounds
// checks formed only then. Pair(r: mut n, k: Get(&n)) reads n before the
// exclusive borrow begins, so it is no conflict.
//
// What: construct (struct, variant and error construction, including field
// shorthand and ..zero partial zero-fill), fieldOperands (the operands of
// construct and recordLit, in written order) and fieldBorrow (whether a
// written field is a pass-2 borrow form).
//
// How: two passes over the written fields. Pass 1 lowers each ordinary
// field, reading a place into a slot when a later ordinary field or any
// borrow form is not inert for it (the slot rule of operandsInOrder and of
// a call's pass 1). Pass 2 lowers each borrow form, left to right. When
// ..zero is present, each omitted field is initialized from a fresh RvZero
// temporary after the explicit fields are evaluated.

package lower

import (
	"mk/internal/ast"
	"mk/internal/mir"
	"mk/internal/source"
	"mk/internal/types"
)

// construct is struct, variant and error construction: explicit fields in
// written order, &p and mut p fields last (fieldOperands), omitted fields
// zero-filled via RvZero when RestZero is set, declaration-order operands.
func (bl *builder) construct(x *ast.CallExpr, c Call) mir.Rvalue {
	t := bl.typeOf(x)
	var fields []types.FieldDecl
	var typeArgs []types.GenericArg
	agg := mir.AggStruct
	switch d := bl.cfg.Items.Get(c.Item).Decl.(type) {
	case *types.StructDecl:
		fields = d.Fields
		typeArgs = bl.tab.Get(t).Args
	case *types.EnumDecl:
		agg = mir.AggEnum
		if int(c.Variant) < len(d.Variants) {
			fields = d.Variants[c.Variant].Fields
		}
		typeArgs = bl.tab.Get(t).Args
	case *types.ErrorDecl:
		agg = mir.AggError
		fields = d.Fields
	}
	n := len(fields)
	vals := make([]ast.Expr, len(x.Args))
	for i, a := range x.Args {
		vals[i] = a.Value
	}
	written := bl.fieldOperands(vals)
	ops := make([]mir.Operand, n)
	present := make([]bool, n)
	at := make([]uint32, len(written))
	for i := range written {
		k := uint32(i)
		if i < len(c.Fields) {
			k = c.Fields[i]
		}
		if int(k) >= n {
			source.ICEf(x.Span(), "lower: construction field %d of %d", k, n)
		}
		at[i] = k
		present[k] = true
	}
	bl.keepWrittenOrder(written, at, vals)
	for i, k := range at {
		ops[k] = written[i]
	}
	if x.RestZero {
		at := x.RestZeroSpan
		if at == (source.Span{}) {
			at = x.Span()
		}
		for i := 0; i < n; i++ {
			if present[i] {
				continue
			}
			ft := bl.substArgs(fields[i].Type, typeArgs)
			z := bl.newTemp(ft, at)
			bl.assign(bl.b.Place(z), mir.Rvalue{Kind: mir.RvZero, Type: ft}, at)
			ops[i] = bl.valueOfTemp(z, at)
		}
	}
	return mir.Rvalue{Kind: mir.RvAggregate, Agg: agg, Item: c.Item, Variant: c.Variant, Type: t, Ops: bl.b.AddOperands(ops...)}
}

// fieldOperands lowers the written fields es of a construction or record
// literal and returns their operands in written order: ordinary fields
// first, left to right, then the &p and mut p fields, left to right.
func (bl *builder) fieldOperands(es []ast.Expr) []mir.Operand {
	ops := make([]mir.Operand, len(es))
	late := make([]bool, len(es))
	var borrows []ast.Expr
	for i, e := range es {
		if bl.fieldBorrow(e) {
			late[i] = true
			borrows = append(borrows, e)
		}
	}
	if len(borrows) == 0 {
		return bl.operandsInOrder(es)
	}
	// Pass 1: the ordinary fields. A read runs before every later field
	// and before every borrow form, an earlier one included.
	for i, e := range es {
		if late[i] {
			continue
		}
		op := bl.operand(e)
		if bl.readsLate(op) && (!bl.inertAfter(es[i+1:], op) || !bl.inertAfter(borrows, op)) {
			op = bl.slotAfter(op, e.Span(), i, func(j int) (*mir.Operand, source.Span) {
				if late[j] {
					return nil, source.Span{}
				}
				return &ops[j], es[j].Span()
			})
		}
		ops[i] = op
	}
	// Pass 2: the borrow forms, whole place and all.
	for i, e := range es {
		if late[i] {
			ops[i] = bl.operand(e)
		}
	}
	return ops
}

// fieldBorrow reports whether a written field is a borrow form formed in
// pass 2: &p or mut p, mut xs[a..b] and &xs[a..b] included. &C of a const
// and &name of an extern var (a *T value) are not borrows, as for a call's
// arguments.
func (bl *builder) fieldBorrow(e ast.Expr) bool {
	u, ok := unparen(e).(*ast.UnaryExpr)
	if !ok || (u.Op != ast.TokAmp && u.Op != ast.TokMut) {
		return false
	}
	return bl.in.Use(unparen(u.X).ID()).Kind != UseConst && bl.tab.Kind(bl.typeOf(u)) != types.KRawPtr
}
