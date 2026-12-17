// Why: by-value destructuring and match patterns over non-plain structs,
// records and linear-enum variants may copy only plain fields or skip
// droppable fields via `..` or `_`, leaving no field moved out of the
// scrutinee temporary; borrow sees such a value consumed only when at least
// one move (or StConsume for a fieldless struct) is emitted on it.
//
// What: takeWhole (struct and record whole consumption), takeVariant
// (non-linear non-plain variant consumption on a linear enum),
// takeNonLinearField, fieldless and scalarKind.
//
// How: a fieldless struct emits StConsume on the place itself. Otherwise,
// when no field of the struct, record or variant is linear, one non-linear
// field is moved into a statement temporary, preferring a scalar plain field,
// then any plain field, then any non-linear field.

package lower

import (
	"mk/internal/mir"
	"mk/internal/source"
	"mk/internal/types"
)

// takeWhole ends a by-value struct or record pattern on p when none of its
// fields was already moved out of p. A fieldless struct emits StConsume;
// otherwise one non-linear field (preferring a scalar plain field) is moved
// into a temporary. Returns whether a consume or take was emitted.
func (bl *builder) takeWhole(p mir.Place, at source.Span) bool {
	t := bl.b.PlaceType(p)
	if bl.plain(t, at) {
		return false
	}
	st := bl.tab.Get(t)
	var fields []types.TypeID
	switch st.Kind {
	case types.KNamed:
		d, ok := bl.cfg.Items.Get(st.Item).Decl.(*types.StructDecl)
		if !ok {
			return false
		}
		if len(d.Fields) == 0 {
			bl.emit(mir.Statement{Kind: mir.StConsume, Place: p, Span: bl.span(at)})
			return true
		}
		fields = make([]types.TypeID, len(d.Fields))
		for i, f := range d.Fields {
			fields[i] = bl.substArgs(f.Type, st.Args)
		}
	case types.KRecord:
		if len(st.Fields) == 0 {
			return false
		}
		fields = make([]types.TypeID, len(st.Fields))
		for i, f := range st.Fields {
			fields[i] = f.Type
		}
	case types.KArray:
		if st.Len.Kind == types.CAValue {
			v := bl.cfg.Consts.Get(st.Len.Value)
			if types.LoadUint(v.Bytes, len(v.Bytes)) == 0 {
				return false
			}
		}
		fields = []types.TypeID{st.Elem}
	default:
		return false
	}
	return bl.takeNonLinearField(p, fields, at)
}

// takeVariant ends a by-value enum variant pattern on a linear enum p when
// the matched variant has no linear fields and at least one non-plain
// (unique) field that borrow's switch narrowing does not treat as plain.
func (bl *builder) takeVariant(p, dc mir.Place, pk Pat, at source.Span) bool {
	t := bl.b.PlaceType(p)
	if !bl.linear(t, at) {
		return false
	}
	ed := bl.enumDecl(pk, at)
	v := &ed.Variants[pk.Variant]
	if len(v.Fields) == 0 {
		return false
	}
	st := bl.tab.Get(t)
	fields := make([]types.TypeID, len(v.Fields))
	allPlain := true
	for i, f := range v.Fields {
		ft := bl.substArgs(f.Type, st.Args)
		fields[i] = ft
		if !bl.plain(ft, at) {
			allPlain = false
		}
	}
	if allPlain {
		return false
	}
	return bl.takeNonLinearField(dc, fields, at)
}

// takeNonLinearField consumes p by moving one non-linear field into a
// temporary (preferring a scalar plain field, then any plain field, then any
// non-linear field). Returns false if any field is linear.
func (bl *builder) takeNonLinearField(p mir.Place, fields []types.TypeID, at source.Span) bool {
	plainIdx, plainT := -1, types.NoType
	anyIdx, anyT := -1, types.NoType
	for i, ty := range fields {
		if bl.linear(ty, at) {
			return false
		}
		if bl.plain(ty, at) {
			if plainIdx < 0 || !scalarKind(bl.tab.Kind(plainT)) && scalarKind(bl.tab.Kind(ty)) {
				plainIdx, plainT = i, ty
			}
		} else if anyIdx < 0 {
			anyIdx, anyT = i, ty
		}
	}
	k, ft := plainIdx, plainT
	if k < 0 {
		k, ft = anyIdx, anyT
	}
	if k < 0 {
		return false
	}
	h := bl.newTemp(ft, at)
	bl.assign(bl.b.Place(h), use(mir.Move(bl.field(p, uint32(k), ft))), at)
	return true
}

// fieldless reports whether t is a struct with no fields, the one type a
// StConsume ends.
func (bl *builder) fieldless(t types.TypeID) bool {
	st := bl.tab.Get(t)
	if st.Kind != types.KNamed {
		return false
	}
	d, ok := bl.cfg.Items.Get(st.Item).Decl.(*types.StructDecl)
	return ok && len(d.Fields) == 0
}

// scalarKind reports a kind held in one register: takeNonLinearField moves a
// field of one, where it has one, so the take copies no array or struct.
func scalarKind(k types.TypeKind) bool {
	switch k {
	case types.KInt, types.KIntPtr, types.KFloat, types.KBool, types.KChar, types.KRef, types.KRawPtr:
		return true
	}
	return false
}
