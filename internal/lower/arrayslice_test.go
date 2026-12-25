// Why: borrowed-array-to-slice coercions must lower to MIR RvSlice (or static
// slice AggArray for `&[...]` in const initializers) and evaluate cleanly in
// the compile-time evaluator without copying static const arrays.
//
// What: TestLowerArraySliceCoercion, TestEvalArraySliceConsts.
//
// How: lowers small functions and const initializers, inspects the emitted MIR
// and evaluates the program through internal/eval, checking both runtime values
// and interned const relocations.

package lower

import (
	"strings"
	"testing"

	"mk/internal/eval"
	"mk/internal/types"
)

const arraySliceEvalSrc = `
const Base: [4]u8 = [10, 20, 30, 40]
const FromConst: []u8 = &Base
const FromLit: []u8 = &[1, 2, 3]
const FromEmpty: []u8 = &[]

Sum(xs: []u8): int {
	var s := 0
	for x in xs {
		s += int(x)
	}
	return s
}

const SumConst: int = Sum(&Base) + Sum(&[5, 6, 7]) + Sum(&[2; 3])

Bump(xs: mut []u8) {
	for i in 0..xs.Len() {
		xs[i] += 1
	}
}

Forward(p: &[4]u8): int {
	return Sum(p)
}

ForwardMut(p: mut [4]u8): int {
	Bump(p)
	return int(p[0]) + int(p[3])
}

H(): int {
	var buf: [4]u8 = [1, 2, 3, 4]
	a := Sum(&buf)
	b := ForwardMut(mut buf)
	c := Forward(&buf)
	d := Sum(FromConst) + Sum(FromLit) + FromEmpty.Len() + SumConst
	return a + b + c + d
}
`

func TestLowerArraySliceCoercion(t *testing.T) {
	t.Parallel()
	l := lowerSrc(t, arraySliceEvalSrc)
	fwd := l.print("Forward")
	if !strings.Contains(fwd, "&(*_1)[..]") {
		t.Fatalf("Forward MIR missing &(*_1)[..]:\n%s", fwd)
	}
	fwdMut := l.print("ForwardMut")
	if !strings.Contains(fwdMut, "mut (*_1)[..]") {
		t.Fatalf("ForwardMut MIR missing mut (*_1)[..]:\n%s", fwdMut)
	}
}

func TestEvalArraySliceConsts(t *testing.T) {
	t.Parallel()
	// a = 1+2+3+4 = 10
	// Bump turns buf into [2,3,4,5], so b = 2+5 = 7
	// c = 2+3+4+5 = 14
	// Sum(FromConst) = 100, Sum(FromLit) = 6, FromEmpty.Len() = 0
	// SumConst = 100 + 18 + 6 = 124
	// d = 100 + 6 + 0 + 124 = 230
	// H() = 10 + 7 + 14 + 230 = 261
	if v, err := evalH(t, arraySliceEvalSrc); err != nil || v != 261 {
		t.Fatalf("H() = %d, %v; want 261", v, err)
	}

	l := lowerSrc(t, arraySliceEvalSrc)
	p := &evalProg{l: l, byItem: map[types.ItemID]string{}}
	byName := map[string]types.ItemID{}
	for _, id := range l.b.m.Units() {
		k := l.b.key(id)
		p.byItem[id] = k
		byName[k] = id
	}
	ev := eval.New(eval.Config{Types: l.w.tab, Items: l.w.items, Consts: l.w.consts, Interner: l.w.in, Program: p, Known: *l.w.cfg.Known})
	tab := l.w.tab

	for _, tc := range []struct {
		name      string
		wantPoint string
	}{
		{"FromConst", "[4]u8"},
		{"FromLit", "[3]u8"},
		{"FromEmpty", "[0]u8"},
	} {
		r := ev.Eval(&types.EvalRequest{What: types.EvalConst, Item: byName[tc.name], Fuel: 1 << 20, Stage: types.StageBodies, Module: l.b.id})
		if r.Err != nil {
			t.Fatalf("%s: %v", tc.name, r.Err)
		}
		cv := l.w.consts.Get(r.Value)
		if tab.Kind(cv.Type) != types.KSlice || len(cv.Relocs) != 1 {
			t.Fatalf("%s is %s with %d relocs, want []u8 with 1", tc.name, tab.TypeString(cv.Type, nil), len(cv.Relocs))
		}
		pt := l.w.consts.Get(cv.Relocs[0].Data)
		if got := tab.TypeString(pt.Type, nil); got != tc.wantPoint {
			t.Fatalf("%s pointee is %s, want %s", tc.name, got, tc.wantPoint)
		}
	}
}

// TestEvalStaticRepeat: `[v; n]` as a static slice holds n copies, of
// scalars, structs and slices, in a const read at compile time and by H.
func TestEvalStaticRepeat(t *testing.T) {
	t.Parallel()
	v, err := evalH(t, `struct P {
	a: u8
	b: u32
}
const Bytes: []u8 = [7; 5]
const Structs: []P = &[P(a: 1, b: 9); 3]
const Rows: [][]u8 = [[6; 2]; 3]
const Kept: ?[]u8 = some(([8; 1]))
const Nil: []P = [P(a: 1, b: 9); 0]
const Early: int = int(Bytes[4]) + int(Structs[2].b)
H(): int {
	k := Kept else {
		return 0
	}
	return Early + int(Rows[2][1]) + int(k[0]) + Bytes.Len() + Nil.Len()
}
`)
	if err != nil || v != 16+6+8+5 {
		t.Fatalf("got %d (%+v), want 35", v, err)
	}
}
