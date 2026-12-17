// Why: borrowed fixed arrays (`&[N]T` and `mut [N]T`) coerce to matching
// slices (`[]T` and `mut []T`) in every value position while bare `[N]T` and
// mismatched mutability stay E0301.
//
// What: TestArraySliceCoercionAccept, TestArraySliceCoercionReject,
// TestArraySliceCoercionReborrowHint.
//
// How: checks small units covering arguments, generic inference, bindings,
// returns, records, structs, optionals, value arms, captures, contracts and
// const initializers, verifying accepted Adjust records and rejected codes.

package check

import (
	"strings"
	"testing"

	"mk/internal/diag"
)

func TestArraySliceCoercionAccept(t *testing.T) {
	t.Parallel()
	cases := []struct {
		name string
		src  string
	}{
		{
			name: "shared and mut args and params",
			src: `
Sum(xs: []u8): int { return xs.Len() }
Fill(xs: mut []u8) { if xs.Len() > 0 { xs[0] = 1 } }
Forward(p: &[4]u8): int { return Sum(p) }
ForwardMut(p: mut [4]u8) { Fill(p) }
Use() {
	arr: [4]u8 = [1, 2, 3, 4]
	var buf: [4]u8 = [0; 4]
	_ = Sum(&arr)
	_ = Sum(arr[..])
	Fill(mut buf)
	Fill(mut buf[..])
	_ = Forward(&arr)
	ForwardMut(mut buf)
}
`,
		},
		{
			name: "borrowed array and repeat literals",
			src: `
Sum(xs: []u8): int { return xs.Len() }
Fill(xs: mut []u8) { if xs.Len() > 0 { xs[0] = 9 } }
Use() {
	_ = Sum(&[1, 2, 3])
	_ = Sum(&[])
	_ = Sum(&[0; 8])
	Fill(mut [1, 2, 3])
	Fill(mut [0; 4])
	_ = Sum((&[1, 2]))
	_ = Sum(((&[1, 2])))
}
`,
		},
		{
			name: "bindings assignments structs records optionals returns",
			src: `
error Bad
struct Holder { data: []u8 }
struct MutHolder { data: mut []u8 }
struct Owner { buf: [4]u8 }
RetShared(p: &[4]u8): []u8 from p { return p }
RetMut(p: mut [4]u8): mut []u8 from p { return p }
RetField(o: &Owner): []u8 from o { return &o.buf }
RetFieldMut(o: mut Owner): mut []u8 from o { return mut o.buf }
RetFallible(p: &[4]u8, ok: bool): Bad![]u8 from p {
	if !ok { fail Bad }
	return p
}
GetRef(p: &[4]u8): Bad!&[4]u8 from p { return p }
RetTry(p: &[4]u8): Bad![]u8 from p { return try GetRef(p) }
Use(p: &[4]u8, m: mut [4]u8) {
	var s: []u8 = p
	s = &([1, 2, 3])
	_ = s
	ms: mut []u8 = m
	_ = ms
	h := Holder(data: p)
	_ = h
	mh := MutHolder(data: m)
	_ = mh
	rec: (data: []u8) = (data: p)
	_ = rec
	opt: ?[]u8 = some(p)
	_ = opt
	arr_of: [2][]u8 = [p, &[5, 6]]
	_ = arr_of
	rep_of: [3][]u8 = [p; 3]
	_ = rep_of
}
`,
		},
		{
			name: "value if match else arms with distinct lengths",
			src: `
Pick(c: bool, a: &[2]u8, b: &[5]u8): []u8 from a, b {
	s: []u8 = if c { a } else { b }
	return s
}
PickMut(c: bool, a: mut [2]u8, b: mut [5]u8): mut []u8 from a, b {
	return if c { a } else { b }
}
PickMatch(k: int, a: &[2]u8, b: &[5]u8): []u8 from a, b {
	return match k {
		0 { a }
		_ { b }
	}
}
PickElse(o: ?[]u8, a: &[3]u8): []u8 from o, a {
	return o else { a }
}
`,
		},
		{
			name: "generic inference and const generics",
			src: `
struct Wrap[T] { data: []T }
LenOf[T](xs: []T): int { return xs.Len() }
SetZero[T](xs: mut []T, z: T) { if xs.Len() > 0 { xs[0] = z } }
PickFirst[T](xs: []T, fallback: T): T { return fallback }
ConstGen[const N: int](p: &[N]u8): int { return LenOf(p) }
ConstGenMut[const N: int](p: mut [N]u8) { SetZero(p, 0) }
Use() {
	a: [3]u8 = [1, 2, 3]
	var b: [3]u8 = [0; 3]
	_ = LenOf(&a)
	_ = LenOf((&a))
	SetZero(mut b, 7)
	_ = PickFirst(&[], u8(4))
	w := Wrap(data: &a)
	_ = w
	_ = ConstGen(&a)
	ConstGenMut(mut b)
}
`,
		},
		{
			name: "const initializers",
			src: `
const Base: [3]u8 = [1, 2, 3]
const FromConst: []u8 = &Base
const FromLit: []u8 = &[4, 5, 6]
const FromEmpty: []u8 = &[]
struct BoxSlice { xs: []u8 }
const InStruct: BoxSlice = BoxSlice(xs: &[7, 8])
`,
		},
		{
			name: "capturing closure over mut array ref and contract predicate",
			src: `
Call(const f: fn()) { f() }
Write(xs: mut []u8) { if xs.Len() > 0 { xs[0] = 3 } }
NonEmpty(xs: []u8): bool { return xs.Len() > 0 }
Run(p: mut [4]u8) {
	Call(fn() { Write(p) })
}
Checked(p: &[4]u8): int requires NonEmpty(p) {
	return p.Len()
}
`,
		},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()
			w := newWorld(t, true)
			checkBody(t, w, "", tc.src)
		})
	}
}

func TestArraySliceCoercionReject(t *testing.T) {
	t.Parallel()
	cases := []struct {
		name string
		src  string
		want string
	}{
		{
			name: "bare array to shared slice",
			src:  "F(xs: []u8) {}\nG() {\n\ta: [3]u8 = [1, 2, 3]\n\tF(a)\n}\n",
			want: "E0301@4:4",
		},
		{
			name: "bare array to mut slice",
			src:  "F(xs: mut []u8) {}\nG() {\n\tvar a: [3]u8 = [1, 2, 3]\n\tF(a)\n}\n",
			want: "E0301@4:4",
		},
		{
			name: "mut array to shared slice",
			src:  "F(xs: []u8) {}\nG() {\n\tvar a: [3]u8 = [1, 2, 3]\n\tF(mut a)\n}\n",
			want: "E0301@4:4",
		},
		{
			name: "mut array param to shared slice",
			src:  "F(xs: []u8) {}\nG(p: mut [3]u8) {\n\tF(p)\n}\n",
			want: "E0301@3:4",
		},
		{
			name: "shared array to mut slice",
			src:  "F(xs: mut []u8) {}\nG() {\n\ta: [3]u8 = [1, 2, 3]\n\tF(&a)\n}\n",
			want: "E0301@4:4",
		},
		{
			name: "element type mismatch",
			src:  "F(xs: []u8) {}\nG() {\n\ta: [3]i32 = [1, 2, 3]\n\tF(&a)\n}\n",
			want: "E0301@4:4",
		},
		{
			name: "double ref to slice",
			src:  "F(xs: []u8) {}\nG(pp: &&[3]u8) {\n\tF(pp)\n}\n",
			want: "E0301@3:4",
		},
		{
			name: "generic bare array mismatch",
			src:  "F[T](xs: []T) {}\nG() {\n\ta: [3]u8 = [1, 2, 3]\n\tF(a)\n}\n",
			want: "E0301@4:4 E0711@4:2",
		},
		{
			name: "generic mut array to shared slice mismatch",
			src:  "F[T](xs: []T) {}\nG() {\n\tvar a: [3]u8 = [1, 2, 3]\n\tF(mut a)\n}\n",
			want: "E0301@4:4 E0711@4:2",
		},
		{
			name: "mut borrow of const array to mut slice",
			src:  "const C: [3]u8 = [1, 2, 3]\nF(xs: mut []u8) {}\nG() {\n\tF(mut C)\n}\n",
			want: "E0301@4:8",
		},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()
			w := newWorld(t, true)
			checkBody(t, w, tc.want, tc.src)
		})
	}
}

func TestArraySliceCoercionReborrowHint(t *testing.T) {
	t.Parallel()
	src := `F(xs: []u8) {}
G(p: mut [3]u8) {
	F(p)
}
H() {
	var a: [3]u8 = [1, 2, 3]
	F(mut a)
}
`
	w := newWorld(t, true)
	b := checkBody(t, w, "E0301@3:4 E0301@7:4", src)
	ds := b.bodyDiags(t)
	var foundP, foundMut bool
	for _, d := range ds {
		if d.Code != diag.E0301 {
			continue
		}
		for _, fx := range d.Fixes {
			for _, ed := range fx.Edits {
				if ed.Text == "&" && ed.Span.Start == ed.Span.End && strings.Contains(fx.Why, "`[]T`") {
					foundP = true
				}
				if ed.Text == "&" && ed.Span.Start < ed.Span.End && strings.Contains(fx.Why, "`[]T`") {
					foundMut = true
				}
			}
		}
	}
	if !foundP || !foundMut {
		t.Fatalf("expected reborrow fixes for mut [N]T -> []T: foundP=%v foundMut=%v diags=%+v", foundP, foundMut, ds)
	}
}
