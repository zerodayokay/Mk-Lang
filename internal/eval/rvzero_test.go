// Why: compile-time evaluation must produce all-zero bit patterns for mir.RvZero
// across scalars, structs, records, arrays, optionals, enums, and zero-sized
// types, on both the fast and slow/tagged paths.
//
// What: TestEvalRvZero.
//
// How: builds MIR functions that initialize non-zero locals, overwrite them
// with mir.RvZero, and return the resulting values, then checks bytes and
// discriminants under flat, noFlat, and tagged evaluation.

package eval

import (
	"testing"

	"mk/internal/mir"
	"mk/internal/types"
)

func TestEvalRvZero(t *testing.T) {
	t.Parallel()
	w := newWorld(t)

	padItem, padT := w.structType("lib", "Pad", types.U8, types.I64, types.Bool)
	_, zstT := w.structType("lib", "Empty")
	recT := w.tab.Record([]types.RecordField{
		{Name: w.in.Intern("x"), Type: types.I32},
		{Name: w.in.Intern("y"), Type: types.U8},
	})
	arrT := w.array(8, types.U32)
	optIntT := w.tab.Optional(types.I32)
	optRefT := w.tab.Optional(w.tab.Ref(types.I32))
	optSlT := w.tab.Optional(w.tab.Slice(types.U8))
	enumItem, enumT := w.enumType("lib", "Color", nil, nil)

	// 1. Scalar i32 overwritten from 42 -> 0 (exercises fast path and slow path).
	fnI32 := w.fn("lib", "ZeroI32", types.I32)
	{
		x := w.body(fnI32, types.I32)
		v := x.local(types.I32)
		x.assign(0, lp(v), use(imm(types.I32, 42)))
		x.assign(0, lp(v), mir.Rvalue{Kind: mir.RvZero, Type: types.I32})
		x.assign(0, lp(0), use(cp(v)))
		x.ret(0)
		x.done()
	}

	// 2. Scalar f64 and bool overwritten from non-zero -> 0.
	fnF64 := w.fn("lib", "ZeroF64", types.F64)
	{
		x := w.body(fnF64, types.F64)
		one := w.consts.Intern(types.ConstValue{Type: types.F64, Align: 8, Bytes: []byte{0, 0, 0, 0, 0, 0, 0xf0, 0x3f}})
		v := x.local(types.F64)
		x.assign(0, lp(v), use(mir.Const(types.F64, one)))
		x.assign(0, lp(v), mir.Rvalue{Kind: mir.RvZero, Type: types.F64})
		x.assign(0, lp(0), use(cp(v)))
		x.ret(0)
		x.done()
	}
	fnBool := w.fn("lib", "ZeroBool", types.Bool)
	{
		x := w.body(fnBool, types.Bool)
		v := x.local(types.Bool)
		x.assign(0, lp(v), use(imm(types.Bool, 1)))
		x.assign(0, lp(v), mir.Rvalue{Kind: mir.RvZero, Type: types.Bool})
		x.assign(0, lp(0), use(cp(v)))
		x.ret(0)
		x.done()
	}

	// 3. Struct with padding overwritten from non-zero -> all-zero bytes.
	fnStruct := w.fn("lib", "ZeroStruct", padT)
	{
		x := w.body(fnStruct, padT)
		s := x.local(padT)
		x.assign(0, lp(s), mir.Rvalue{
			Kind: mir.RvAggregate,
			Agg:  mir.AggStruct,
			Item: padItem,
			Ops:  x.b.AddOperands(imm(types.U8, 7), imm(types.I64, 99), imm(types.Bool, 1)),
		})
		x.assign(0, lp(s), mir.Rvalue{Kind: mir.RvZero, Type: padT})
		x.assign(0, lp(0), use(cp(s)))
		x.ret(0)
		x.done()
	}

	// 4. Record overwritten from non-zero -> all-zero bytes.
	fnRec := w.fn("lib", "ZeroRec", recT)
	{
		x := w.body(fnRec, recT)
		r := x.local(recT)
		x.assign(0, lp(r), mir.Rvalue{
			Kind: mir.RvAggregate,
			Agg:  mir.AggRecord,
			Type: recT,
			Ops:  x.b.AddOperands(imm(types.I32, 123), imm(types.U8, 9)),
		})
		x.assign(0, lp(r), mir.Rvalue{Kind: mir.RvZero, Type: recT})
		x.assign(0, lp(0), use(cp(r)))
		x.ret(0)
		x.done()
	}

	// 5. Array overwritten from non-zero repeat -> all-zero bytes.
	fnArr := w.fn("lib", "ZeroArr", arrT)
	{
		x := w.body(fnArr, arrT)
		a := x.local(arrT)
		x.assign(0, lp(a), mir.Rvalue{
			Kind: mir.RvRepeat,
			A:    imm(types.U32, 0xdeadbeef),
			Len:  types.ConstArg{Kind: types.CAValue, Value: w.intVal(types.Int, 8)},
		})
		x.assign(0, lp(a), mir.Rvalue{Kind: mir.RvZero, Type: arrT})
		x.assign(0, lp(0), use(cp(a)))
		x.ret(0)
		x.done()
	}

	// 6. Optionals (?i32, niche ?&i32, ?[]u8) -> none (discriminant 0, all-zero bytes).
	fnOptInt := w.fn("lib", "ZeroOptInt", optIntT)
	{
		x := w.body(fnOptInt, optIntT)
		o := x.local(optIntT)
		x.assign(0, lp(o), mir.Rvalue{Kind: mir.RvAggregate, Agg: mir.AggSome, Type: optIntT, Ops: x.b.AddOperands(imm(types.I32, 5))})
		x.assign(0, lp(o), mir.Rvalue{Kind: mir.RvZero, Type: optIntT})
		x.assign(0, lp(0), use(cp(o)))
		x.ret(0)
		x.done()
	}
	fnOptRef := w.fn("lib", "ZeroOptRef", types.U64)
	{
		x := w.body(fnOptRef, types.U64)
		n := x.local(types.I32)
		r := x.local(w.tab.Ref(types.I32))
		o := x.local(optRefT)
		x.assign(0, lp(n), use(imm(types.I32, 11)))
		x.assign(0, lp(r), mir.Rvalue{Kind: mir.RvRef, Borrow: mir.Shared, Place: lp(n)})
		x.assign(0, lp(o), mir.Rvalue{Kind: mir.RvAggregate, Agg: mir.AggSome, Type: optRefT, Ops: x.b.AddOperands(cp(r))})
		x.assign(0, lp(o), mir.Rvalue{Kind: mir.RvZero, Type: optRefT})
		x.assign(0, lp(0), mir.Rvalue{Kind: mir.RvDiscriminant, Place: lp(o)})
		x.ret(0)
		x.done()
	}
	fnOptSl := w.fn("lib", "ZeroOptSl", optSlT)
	{
		x := w.body(fnOptSl, optSlT)
		x.assign(0, lp(0), mir.Rvalue{Kind: mir.RvZero, Type: optSlT})
		x.ret(0)
		x.done()
	}

	// 7. Payload-free enum overwritten from variant 1 -> variant 0.
	fnEnum := w.fn("lib", "ZeroEnum", enumT)
	{
		x := w.body(fnEnum, enumT)
		e := x.local(enumT)
		x.assign(0, lp(e), mir.Rvalue{Kind: mir.RvAggregate, Agg: mir.AggEnum, Item: enumItem, Variant: 1})
		x.assign(0, lp(e), mir.Rvalue{Kind: mir.RvZero, Type: enumT})
		x.assign(0, lp(0), use(cp(e)))
		x.ret(0)
		x.done()
	}

	// 8. Zero-sized struct -> size 0, succeeds cleanly.
	fnZst := w.fn("lib", "ZeroZst", zstT)
	{
		x := w.body(fnZst, zstT)
		z := x.local(zstT)
		x.assign(0, lp(z), mir.Rvalue{Kind: mir.RvZero, Type: zstT})
		x.assign(0, lp(0), use(cp(z)))
		x.ret(0)
		x.done()
	}

	cases := []struct {
		name string
		fn   types.ItemID
		size int
	}{
		{"i32", fnI32, 4},
		{"f64", fnF64, 8},
		{"bool", fnBool, 1},
		{"struct", fnStruct, int(w.layoutLocked(padT).Shape.Size)},
		{"record", fnRec, int(w.layoutLocked(recT).Shape.Size)},
		{"array", fnArr, 32},
		{"opt_int", fnOptInt, int(w.layoutLocked(optIntT).Shape.Size)},
		{"opt_ref_discr", fnOptRef, 8},
		{"opt_slice", fnOptSl, int(w.layoutLocked(optSlT).Shape.Size)},
		{"enum", fnEnum, int(w.layoutLocked(enumT).Shape.Size)},
		{"zst", fnZst, 0},
	}

	checkAllZero := func(t *testing.T, label string, r types.EvalResult, wantSize int) {
		t.Helper()
		if r.Err != nil {
			t.Fatalf("%s: eval error %+v", label, r.Err)
		}
		cv := w.consts.Get(r.Value)
		if len(cv.Bytes) != wantSize {
			t.Fatalf("%s: len(Bytes) = %d, want %d", label, len(cv.Bytes), wantSize)
		}
		if len(cv.Relocs) != 0 {
			t.Fatalf("%s: unexpected relocs %+v", label, cv.Relocs)
		}
		for i, b := range cv.Bytes {
			if b != 0 {
				t.Fatalf("%s: byte[%d] = %#x, want 0", label, i, b)
			}
		}
	}

	for _, mode := range []string{"flat", "noFlat", "tagged"} {
		t.Run(mode, func(t *testing.T) {
			ev := w.evaluator(0)
			if mode == "noFlat" {
				ev.noFlat = true
			}
			for _, tc := range cases {
				if mode == "tagged" {
					tr := w.tcall(ev, tc.fn, nil)
					if len(tr.Violations) != 0 {
						t.Fatalf("%s/%s: tagged violations %+v", mode, tc.name, tr.Violations)
					}
					checkAllZero(t, mode+"/"+tc.name, tr.EvalResult, tc.size)
				} else {
					checkAllZero(t, mode+"/"+tc.name, w.call(ev, tc.fn, 0), tc.size)
				}
			}
		})
	}
}
