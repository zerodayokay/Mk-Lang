// Why: a fn type's flow clauses are part of its identity, and a type key that
// drops one lets std.dyn hand a fn back as a type whose flows it does not
// have.
//
// What: TestTypeKeyFnFlowClauses and TestTypeKeyFnEncodesEveryPart.
//
// How: fn types that differ in exactly one part (a parameter, an into
// target, the result, a flat source, a per-field clause, a store, an end)
// must get distinct keys, every key is pinned (internal/eval pins the
// same), and the parts' field counts are pinned so a new part of FnType
// is seen here before it can be left out of the encoding.

package codegen

import (
	"reflect"
	"testing"

	"mk/internal/types"
)

// fnFlowCases builds fn(&i32, &i32): Pair in variants that differ in one part
// each; the first is the flat `from a, b`, the second `from (r: a, s: b)`,
// the third `from (r: b, s: a)`.
func fnFlowCases(e *testEnv) []types.TypeID {
	ri := e.tt.Ref(types.I32)
	pair := e.structIn("geo", "Pair", ri, ri)
	params := func() []types.FnParam {
		return []types.FnParam{{Type: ri, Into: types.NoParam}, {Type: ri, Into: types.NoParam}}
	}
	src := func(p types.ParamIndex) types.Source { return types.Source{Param: p} }
	flat := []types.Source{src(1), src(2)}
	fn := func(f types.FnType) types.TypeID {
		if f.Params == nil {
			f.Params = params()
		}
		if f.Result == 0 {
			f.Result = pair
		}
		return e.tt.Fn(f)
	}
	step := []types.FieldStep{{Field: 0, Type: ri}}
	into := params()
	into[0].IntoTargets = []types.IntoTarget{{Param: 2, Path: step}}
	intoBare := params()
	intoBare[0].Into = 2
	return []types.TypeID{
		fn(types.FnType{Sources: flat}),
		fn(types.FnType{Fields: []types.FieldSources{{Field: 0, Sources: []types.Source{src(1)}}, {Field: 1, Sources: []types.Source{src(2)}}}}),
		fn(types.FnType{Fields: []types.FieldSources{{Field: 0, Sources: []types.Source{src(2)}}, {Field: 1, Sources: []types.Source{src(1)}}}}),
		fn(types.FnType{Sources: flat, Fields: []types.FieldSources{{Field: 0, Sources: []types.Source{src(1)}}, {Field: 1, Sources: []types.Source{src(2)}}}}),
		fn(types.FnType{Fields: []types.FieldSources{{Field: 0, Sources: flat}}}),
		fn(types.FnType{Fields: []types.FieldSources{{Field: 1, Sources: flat}}}),
		fn(types.FnType{Fields: []types.FieldSources{{Field: 0, Sources: []types.Source{{Param: 1, Behind: true, Path: step}}}}}),
		fn(types.FnType{Fields: []types.FieldSources{{Field: 0, Sources: []types.Source{{Param: 1, Path: step}}}}}),
		fn(types.FnType{Fields: []types.FieldSources{{Field: 0}}}),
		fn(types.FnType{}),
		fn(types.FnType{Sources: []types.Source{src(1)}}),
		fn(types.FnType{Sources: []types.Source{{Param: 1, Behind: true}}}),
		fn(types.FnType{Sources: flat, Stores: []types.Store{{From: 2, Into: 1}}}),
		fn(types.FnType{Sources: flat, Ends: []types.ParamIndex{1}}),
		fn(types.FnType{Params: into, Sources: flat}),
		fn(types.FnType{Params: intoBare, Sources: flat}),
		fn(types.FnType{Sources: flat, Result: types.I32}),
	}
}

// TestTypeKeyFnFlowClauses: every variant gets its own key, the keys do not
// depend on table order, and the flat and per-field keys are pinned.
func TestTypeKeyFnFlowClauses(t *testing.T) {
	t.Parallel()
	e1 := newTestEnv()
	ts1 := fnFlowCases(e1)
	e2 := newTestEnv()
	e2.tt.Slice(types.Str)
	e2.structIn("pad", "Pad", types.U8)
	ts2 := fnFlowCases(e2)
	seen := map[uint64]int{}
	for i, ty := range ts1 {
		k := typeKey(e1.tt, ty)
		if j, ok := seen[k]; ok {
			t.Errorf("cases %d and %d (%s) share the key %#x", j, i, e1.tt.TypeString(ty, nil), k)
		}
		seen[k] = i
		if k2 := typeKey(e2.tt, ts2[i]); k2 != k {
			t.Errorf("case %d: key %#x in one table, %#x in another", i, k, k2)
		}
	}
	// Pinned values (encoding mk.typekey.v1); internal/eval's
	// TestTypeKey_FnFlowClausesMatchCodegen pins the same.
	if len(fnFlowKeys) != len(ts1) {
		t.Fatalf("%d pinned keys for %d cases", len(fnFlowKeys), len(ts1))
	}
	for i, want := range fnFlowKeys {
		if got := typeKey(e1.tt, ts1[i]); got != want {
			t.Errorf("typeKey(case %d) = %#x, want %#x", i, got, want)
		}
	}
}

// fnFlowKeys are the pinned keys of fnFlowCases, in order.
var fnFlowKeys = []uint64{
	0x538226ff137876f5, 0xbdec498f5696b65e, 0x4973c658a3caccbd, 0x72bd13d9889c94ea,
	0x4226738651d6b6c2, 0x0dc4dce526b2356d, 0x4a8a745b5703be0e, 0x327c14de5427620e,
	0x52850c4232e82bd1, 0xdb9cb25dbc701724, 0xe47bbe1be5e619a3, 0x87fc6b89d9c88a57,
	0x390425d53a1801a8, 0x4801e81a9c259a70, 0x5f357dac9a7b25df, 0x918856f1131965ce,
	0xc5cdf02592046198,
}

func TestTypeKeyFnEffects(t *testing.T) {
	e := newTestEnv()
	seen := map[uint64]types.Effects{}
	for _, effects := range []types.Effects{0, types.NoSuspend, types.NoAlloc, types.NoSuspend | types.NoAlloc} {
		id := e.tt.Fn(types.FnType{Result: types.I32, Effects: effects})
		key := typeKey(e.tt, id)
		if prev, ok := seen[key]; ok {
			t.Fatalf("effects %v and %v share key %#x", prev, effects, key)
		}
		seen[key] = effects
	}
}

// TestTypeKeyFnEncodesEveryPart pins the field counts of FnType and the
// structs that make it up, all written by the shared types.TypeKey encoder.
// Encode a new field before raising its count.
func TestTypeKeyFnEncodesEveryPart(t *testing.T) {
	t.Parallel()
	for _, c := range []struct {
		v    any
		want int
	}{
		{types.FnType{}, 8},
		{types.FnParam{}, 3},
		{types.IntoTarget{}, 2},
		{types.Source{}, 3},
		{types.FieldSources{}, 2},
		{types.Store{}, 3},
		{types.FieldStep{}, 2},
	} {
		ty := reflect.TypeOf(c.v)
		if got := ty.NumField(); got != c.want {
			var names []string
			for i := range got {
				names = append(names, ty.Field(i).Name)
			}
			t.Errorf("%s has %d fields %v, the type key writes %d: encode the new one", ty.Name(), got, names, c.want)
		}
	}
}
