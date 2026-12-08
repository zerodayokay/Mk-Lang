// Why: borrowed-array-to-slice coercion must produce identical runtime results
// across both LLVM and native x86-64 backends (including zero-length arrays,
// struct arrays, const generics, rvalue literals, and const evaluation) and
// preserve every borrow-checker and mutability invariant end-to-end.
//
// What: TestArraySliceCoercionBackends, TestArraySliceCoercionBorrowReject.
//
// How: builds and runs a complete Mk program exercising all coercion forms on
// BackendLLVM and BackendNative, and checks rejected programs through
// Session.Check verifying exact diagnostic codes.

package driver

import (
	"bytes"
	"os"
	"path/filepath"
	"testing"

	"mk/internal/diag"
)

func TestArraySliceCoercionBackends(t *testing.T) {
	dir := t.TempDir()
	src := `
struct Pair {
	a: i32
	b: i32
}

struct Holder {
	buf: [4]u8
}

error Bad

const Fixed: [4]u8 = [10, 20, 30, 40]
const SliceFromConst: []u8 = &Fixed
const SliceFromLit: []u8 = &[3, 4, 5]
const SliceFromEmpty: []u8 = &[]

CopyWithArena(a: &Arena, src: []u8): OutOfMemory![]u8 from a {
	var out := List[u8].New(a)
	for b in src {
		try out.Push(b + 1)
	}
	return out.Done()[..]
}

const BuiltFromEval: []u8 = CopyWithArena(EvalArena(), &Fixed).Must()

SumBytes(xs: []u8): int {
	var s := 0
	for b in xs {
		s += int(b)
	}
	return s
}

SumPairs(ps: []Pair): i32 {
	var s: i32 = 0
	for p in ps {
		s += p.a + p.b
	}
	return s
}

FillWith(xs: mut []u8, base: u8) {
	for i in 0..xs.Len() {
		xs[i] = base + Cast[u8](i)
	}
}

GenSum[T](xs: []T): int {
	return xs.Len()
}

GenSet[T: Plain](xs: mut []T, v: T) {
	if xs.Len() > 0 {
		xs[0] = v
	}
}

ConstGenSum[const N: int](p: &[N]u8): int {
	return SumBytes(p)
}

ConstGenFill[const N: int](p: mut [N]u8, base: u8) {
	FillWith(p, base)
}

ReturnFromParam(p: &[4]u8): []u8 from p {
	return p
}

ReturnFromField(h: &Holder): []u8 from h {
	return &h.buf
}

ReturnFallible(p: &[4]u8, ok: bool): Bad![]u8 from p {
	if !ok {
		fail Bad
	}
	return p
}

ReturnStatic(): []u8 {
	return &Fixed
}

CallFn(const f: fn()) {
	f()
}

CheckNonEmpty(xs: []u8): bool {
	return xs.Len() > 0
}

WithRequires(p: &[4]u8): int requires CheckNonEmpty(p) {
	return SumBytes(p)
}

export Main(sys: &System): WriteError!void {
	// Zero-length array and niche optional non-null check
	empty: [0]u8 = []
	var mut_empty: [0]u8 = []
	opt_empty: ?[]u8 = some(&empty)
	z_ok := if s := opt_empty { s.Len() == 0 } else { false }
	FillWith(mut mut_empty, 9)
	z_len := ConstGenSum(&empty)

	// 1-byte and 32-byte arrays
	one: [1]u8 = [7]
	var big: [32]u8 = [0; 32]
	ConstGenFill(mut big, 1)
	big_sum := SumBytes(&big)
	one_sum := SumBytes(&one)

	// Struct array
	pairs: [4]Pair = [
		Pair(a: 1, b: 2),
		Pair(a: 3, b: 4),
		Pair(a: 5, b: 6),
		Pair(a: 7, b: 8),
	]
	pair_sum := SumPairs(&pairs)

	// Rvalue array & repeat literals
	lit_sum := SumBytes(&[10, 20, 30]) + SumBytes(&[]) + SumBytes(&[5; 4])

	// Holder field, return from param, fallible return, static const return
	var h := Holder(buf: [1, 2, 3, 4])
	FillWith(mut h.buf, 10)
	// h.buf is now [10, 11, 12, 13] -> sum 46
	rf := SumBytes(ReturnFromField(&h))
	rp := SumBytes(ReturnFromParam(&h.buf))
	rfall := SumBytes(ReturnFallible(&h.buf, true) else { &empty })
	rstat := SumBytes(ReturnStatic())

	// Different lengths in if/match arms
	a2: [2]u8 = [4, 6]
	b3: [3]u8 = [1, 2, 3]
	pick1: []u8 = if z_ok { &a2 } else { &b3 }
	pick2: []u8 = if !z_ok { &a2 } else { &b3 }
	pick_sum := SumBytes(pick1) + SumBytes(pick2)

	// Generic inference + Pass-2 eval order (FillWith(p, p[0])) + closure capture
	var gbuf: [4]u8 = [9, 0, 0, 0]
	FillWith(mut gbuf, gbuf[0])
	// gbuf is [9, 10, 11, 12] -> sum 42
	g_len := GenSum(&gbuf)
	GenSet(mut gbuf, 5)
	// gbuf is [5, 10, 11, 12] -> sum 38
	CallFn(fn() {
		p := mut gbuf
		FillWith(p, p[0])
	})
	// gbuf is [5, 6, 7, 8] -> sum 26
	g_sum := SumBytes(&gbuf)
	req_sum := WithRequires(&gbuf)

	// Const slices
	c_sum := SumBytes(SliceFromConst) + SumBytes(SliceFromLit) + SliceFromEmpty.Len() + SumBytes(BuiltFromEval)

	try sys.Print(
		"{z_ok} {z_len} {one_sum} {big_sum} {pair_sum} {lit_sum} {rf} {rp} {rfall} {rstat} {pick_sum} {g_len} {g_sum} {req_sum} {c_sum}\n",
		(z_ok, z_len, one_sum, big_sum, pair_sum, lit_sum, rf, rp, rfall, rstat, pick_sum, g_len, g_sum, req_sum, c_sum),
	)
}
`
	mainPath := filepath.Join(dir, "main.mk")
	if err := os.WriteFile(mainPath, []byte(src), 0o644); err != nil {
		t.Fatal(err)
	}

	llvmOut, llvmStatus, _ := runDriverProgram(t, mainPath, Config{NoCache: true, Backend: BackendLLVM})
	nativeOut, nativeStatus, events := runDriverProgram(t, mainPath, Config{NoCache: true, Backend: BackendNative})

	// big_sum = 1+2+...+32 = 528
	// pair_sum = 1+2+...+8 = 36
	// lit_sum = 60 + 0 + 20 = 80
	// rf = rp = rfall = 46, rstat = 100
	// pick_sum = 10 + 6 = 16
	// g_len = 4, g_sum = 26, req_sum = 26
	// c_sum = 100 + 12 + 0 + 104 = 216
	want := "true 0 7 528 36 80 46 46 46 100 16 4 26 26 216\n"
	if llvmStatus != 0 || llvmOut != want {
		t.Fatalf("LLVM: status=%d out=%q, want 0 / %q", llvmStatus, llvmOut, want)
	}
	if nativeStatus != 0 || nativeOut != want {
		t.Fatalf("Native: status=%d out=%q, want 0 / %q", nativeStatus, nativeOut, want)
	}
	nativePacks := 0
	for _, ev := range events {
		if ev.Native {
			nativePacks++
		}
	}
	if nativePacks == 0 {
		t.Fatalf("expected at least one natively emitted pack, events=%+v", events)
	}
}

func TestArraySliceCoercionBorrowReject(t *testing.T) {
	t.Parallel()
	cases := []struct {
		name string
		src  string
		want diag.Code
	}{
		{
			name: "escaping local shared borrow",
			src: `
Escape(): []u8 {
	a: [4]u8 = [1, 2, 3, 4]
	return &a
}
`,
			want: diag.E0603,
		},
		{
			name: "escaping local mut borrow",
			src: `
Escape(): mut []u8 {
	var a: [4]u8 = [1, 2, 3, 4]
	return mut a
}
`,
			want: diag.E0603,
		},
		{
			name: "escaping rvalue array literal temporary",
			src: `
Use(xs: []u8) { _ = xs.Len() }
Bad() {
	s: []u8 = &[1, 2, 3]
	Use(s)
}
`,
			want: diag.E0506,
		},
		{
			name: "conflicting shared then mut borrow in locals",
			src: `
UseMut(xs: mut []u8) { if xs.Len() > 0 { xs[0] = 1 } }
UseShared(xs: []u8) { _ = xs.Len() }
Conflict() {
	var a: [4]u8 = [0; 4]
	r: []u8 = &a
	m: mut []u8 = mut a
	UseShared(r)
	UseMut(m)
}
`,
			want: diag.E0501,
		},
		{
			name: "conflicting mut then shared borrow in locals",
			src: `
UseMut(xs: mut []u8) { if xs.Len() > 0 { xs[0] = 1 } }
UseShared(xs: []u8) { _ = xs.Len() }
Conflict() {
	var a: [4]u8 = [0; 4]
	m: mut []u8 = mut a
	r: []u8 = &a
	UseMut(m)
	UseShared(r)
}
`,
			want: diag.E0504,
		},
		{
			name: "conflicting mut and shared borrow in call args",
			src: `
Both(m: mut []u8, r: []u8) {
	if m.Len() > 0 && r.Len() > 0 {
		m[0] = r[0]
	}
}
Conflict() {
	var a: [4]u8 = [1, 2, 3, 4]
	Both(mut a, &a)
}
`,
			want: diag.E0504,
		},
		{
			name: "conflicting shared then mut borrow in call args",
			src: `
Both(r: []u8, m: mut []u8) {
	if m.Len() > 0 && r.Len() > 0 {
		m[0] = r[0]
	}
}
Conflict() {
	var a: [4]u8 = [1, 2, 3, 4]
	Both(&a, mut a)
}
`,
			want: diag.E0501,
		},
		{
			name: "mut borrow of immutable array",
			src: `
Fill(xs: mut []u8) { if xs.Len() > 0 { xs[0] = 1 } }
Bad() {
	a: [4]u8 = [1, 2, 3, 4]
	Fill(mut a)
}
`,
			want: diag.E0508,
		},
		{
			name: "mut borrow through shared struct ref",
			src: `
struct Holder { buf: [4]u8 }
Fill(xs: mut []u8) { if xs.Len() > 0 { xs[0] = 1 } }
Bad(h: &Holder) {
	Fill(mut h.buf)
}
`,
			want: diag.E0507,
		},
		{
			name: "bare array rejected",
			src: `
Use(xs: []u8) { _ = xs.Len() }
Bad() {
	a: [4]u8 = [1, 2, 3, 4]
	Use(a)
}
`,
			want: diag.E0301,
		},
		{
			name: "mut array to shared slice rejected",
			src: `
Use(xs: []u8) { _ = xs.Len() }
Bad() {
	var a: [4]u8 = [1, 2, 3, 4]
	Use(mut a)
}
`,
			want: diag.E0301,
		},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()
			dir := t.TempDir()
			p := filepath.Join(dir, "main.mk")
			if err := os.WriteFile(p, []byte(tc.src), 0o644); err != nil {
				t.Fatal(err)
			}
			sess, err := NewSession(Config{Root: p, NoCache: true})
			if err != nil {
				t.Fatalf("NewSession: %v", err)
			}
			res := sess.Check()
			found := false
			for _, d := range res.Report.Diags {
				if d.Diag.Code == tc.want {
					found = true
				}
			}
			if !found {
				var buf bytes.Buffer
				_ = res.WriteReport(&buf, false)
				t.Fatalf("expected %s, got:\n%s", tc.want, buf.String())
			}
		})
	}
}
