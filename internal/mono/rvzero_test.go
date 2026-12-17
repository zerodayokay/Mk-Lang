// Why: generic bodies using mir.RvZero must substitute rv.Type cleanly during
// monomorphization, fold RvZero passed to const parameters, and keep distinct
// concrete types unshared in polymorphic deduplication.
//
// What: TestMonoRvZeroSubstitution and TestMonoRvZeroConstParamAndPoly.
//
// How: instantiates generic MIR bodies containing RvZero{Type: KParam(0)} and
// collects call graphs exercising const-parameter canonicalization and poly
// sharing.

package mono

import (
	"testing"

	"mk/internal/mir"
	"mk/internal/source"
	"mk/internal/types"
)

func TestMonoRvZeroSubstitution(t *testing.T) {
	t.Parallel()
	w := newWorld()
	tab := w.tab
	p0 := tab.Param(0)

	// Zero[T](): T { _0 = RvZero{Type: T}; return }
	zfn := w.fn("Zero", 1, nil, p0)
	zb := w.body(zfn)
	zb.assign(mir.ReturnLocal, mir.Rvalue{Kind: mir.RvZero, Type: p0})
	gb := zb.ret()

	pairItem := w.items.AddItem(&types.Item{
		Module: w.mod,
		Key:    types.ItemKey("m", "Pair"),
		Name:   w.in.Intern("Pair"),
		Kind:   types.KindStruct,
		Decl: &types.StructDecl{Fields: []types.FieldDecl{
			{Name: w.in.Intern("a"), Type: types.I32},
			{Name: w.in.Intern("b"), Type: types.Bool},
		}},
	})
	pairT := tab.Named(pairItem, nil)
	arrT := tab.Array(types.ConstArg{Kind: types.CAValue, Value: intConst(w.consts, 4)}, types.U8)
	optT := tab.Optional(types.I32)

	for _, concrete := range []types.TypeID{types.I32, types.I64, pairT, arrT, optT} {
		var ib *mir.Body
		if ie := source.Guard("t", source.Span{}, func() {
			ib = Instantiate(w, zfn, []types.GenericArg{ty(concrete)}, Options{Validate: true})
		}); ie != nil {
			t.Fatalf("Instantiate(%s): %s", tab.TypeString(concrete, nil), ie)
		}
		rv := ib.Blocks[0].Stmts[0].Rvalue
		if rv.Kind != mir.RvZero || rv.Type != concrete {
			t.Fatalf("instantiated rv = (%v, %s), want (RvZero, %s)",
				rv.Kind, tab.TypeString(rv.Type, nil), tab.TypeString(concrete, nil))
		}
		if ib.Locals[mir.ReturnLocal].Type != concrete {
			t.Fatalf("return local type = %s, want %s",
				tab.TypeString(ib.Locals[mir.ReturnLocal].Type, nil), tab.TypeString(concrete, nil))
		}
	}
	// The generic template body must remain unmodified.
	if grv := gb.Blocks[0].Stmts[0].Rvalue; grv.Kind != mir.RvZero || grv.Type != p0 {
		t.Fatalf("generic body modified: rv = (%v, %s)", grv.Kind, tab.TypeString(grv.Type, nil))
	}
}

func TestMonoRvZeroConstParamAndPoly(t *testing.T) {
	t.Parallel()
	w := newWorld()
	tab := w.tab
	p0 := tab.Param(0)

	// ConstUse(const k: i32): i32 { _0 = k }
	cu := w.fnWith("ConstUse", 0, []types.TypeID{types.I32}, []bool{true}, types.I32)
	cb := w.body(cu)
	cb.assign(mir.ReturnLocal, mir.Rvalue{Kind: mir.RvUse, A: mir.Copy(mir.LocalPlace(1))})
	cb.ret()

	// ZeroRef[T](x: &T): i32 { _t = RvZero{Type: T}; _0 = 0 } — T is used by
	// value via RvZero so poly sharing must keep i32 and i64 instances distinct.
	zr := w.fn("ZeroRef", 1, []types.TypeID{tab.Ref(p0)}, types.I32)
	zrb := w.body(zr)
	zt := zrb.temp(p0)
	zrb.assign(zt, mir.Rvalue{Kind: mir.RvZero, Type: p0})
	zrb.assign(mir.ReturnLocal, mir.Rvalue{Kind: mir.RvUse, A: mir.Imm(types.I32, 0)})
	zrb.ret()

	// Main calls ConstUse(RvZero{i32}) and ZeroRef[i32] / ZeroRef[i64].
	mainFn := w.fn("Main", 0, nil, types.I32)
	mb := w.body(mainFn)
	z32 := mb.temp(types.I32)
	mb.assign(z32, mir.Rvalue{Kind: mir.RvZero, Type: types.I32})
	r1 := mb.temp(types.I32)
	mb.call(cu, nil, r1, arg(mir.Copy(mir.LocalPlace(z32))))

	a32 := mb.temp(types.I32)
	mb.assign(a32, mir.Rvalue{Kind: mir.RvUse, A: mir.Imm(types.I32, 1)})
	p32 := mb.temp(tab.Ref(types.I32))
	mb.assign(p32, mir.Rvalue{Kind: mir.RvRef, Borrow: mir.Shared, Place: mir.LocalPlace(a32)})
	r2 := mb.temp(types.I32)
	mb.call(zr, []types.GenericArg{ty(types.I32)}, r2, arg(mir.Copy(mir.LocalPlace(p32))))

	a64 := mb.temp(types.I64)
	mb.assign(a64, mir.Rvalue{Kind: mir.RvUse, A: mir.Imm(types.I64, 2)})
	p64 := mb.temp(tab.Ref(types.I64))
	mb.assign(p64, mir.Rvalue{Kind: mir.RvRef, Borrow: mir.Shared, Place: mir.LocalPlace(a64)})
	mb.call(zr, []types.GenericArg{ty(types.I64)}, mir.ReturnLocal, arg(mir.Copy(mir.LocalPlace(p64))))
	mb.ret()

	in, ds := w.collect(t, Options{Validate: true}, mainRoot(mainFn))
	if len(ds) != 0 {
		t.Fatalf("diagnostics: %v", ds)
	}
	var zrCount int
	for _, inst := range in.List {
		if inst.Item == zr {
			zrCount++
			if inst.ShareOf != 0 {
				t.Fatalf("ZeroRef instance %s unexpectedly shared with %d", inst.Key.Text, inst.ShareOf)
			}
		}
	}
	if zrCount != 2 {
		t.Fatalf("got %d ZeroRef instances, want 2", zrCount)
	}
}
