// Why: LLVM codegen must emit valid, clean IR for mir.RvZero across scalars
// (both SSA temporaries and memory places), aggregates (structs, arrays,
// non-niche optionals), and zero-sized types.
//
// What: TestCodegenRvZero.
//
// How: builds MIR bodies covering scalar, SSA temp, float, bool, niche
// optional, struct, array, and ZST mir.RvZero assignments, checks the emitted
// LLVM IR for each function, and compiles the module with clang IR verification
// at -O0 and -O2.

package codegen

import (
	"strings"
	"testing"

	"mk/internal/mir"
	"mk/internal/types"
)

func TestCodegenRvZero(t *testing.T) {
	t.Parallel()
	e := newTestEnv()

	pairT := e.structT("Pair", types.U8, types.I64, types.Bool)
	zstT := e.structT("Empty")
	arrT := e.tt.Array(types.ConstArg{Kind: types.CAValue, Value: e.intConst(types.Int, 16)}, types.U8)
	optRefT := e.tt.Optional(e.tt.Ref(types.I32))

	// 1. Scalar i32 via SSA temp (promoted in Release when not Debug).
	fScalar := e.body(e.fn("ZeroScalar", nil, types.I32, 0))
	{
		sp := fScalar.at(1, 3)
		tmp := fScalar.local(types.I32)
		fScalar.assign(place(tmp), mir.Rvalue{Kind: mir.RvZero, Type: types.I32}, sp)
		fScalar.assign(place(0), use(mir.Copy(place(tmp))), sp)
		fScalar.ret(sp)
	}

	// 2. Scalar bool and f64 directly into return place.
	fBool := e.body(e.fn("ZeroBool", nil, types.Bool, 0))
	{
		sp := fBool.at(2, 3)
		fBool.assign(place(0), mir.Rvalue{Kind: mir.RvZero, Type: types.Bool}, sp)
		fBool.ret(sp)
	}
	fFloat := e.body(e.fn("ZeroF64", nil, types.F64, 0))
	{
		sp := fFloat.at(3, 3)
		fFloat.assign(place(0), mir.Rvalue{Kind: mir.RvZero, Type: types.F64}, sp)
		fFloat.ret(sp)
	}

	// 3. Niche optional ?&i32 (pointer scalar -> ptr null).
	fOptRef := e.body(e.fn("ZeroOptRef", nil, optRefT, 0))
	{
		sp := fOptRef.at(4, 3)
		fOptRef.assign(place(0), mir.Rvalue{Kind: mir.RvZero, Type: optRefT}, sp)
		fOptRef.ret(sp)
	}

	// 4. Struct Pair (aggregate -> llvm.memset of 24 bytes to 0).
	fStruct := e.body(e.fn("ZeroStruct", nil, pairT, 0))
	{
		sp := fStruct.at(5, 3)
		fStruct.assign(place(0), mir.Rvalue{Kind: mir.RvZero, Type: pairT}, sp)
		fStruct.ret(sp)
	}

	// 5. Array [16]u8 (aggregate -> llvm.memset of 16 bytes to 0).
	fArr := e.body(e.fn("ZeroArr", nil, arrT, 0))
	{
		sp := fArr.at(6, 3)
		fArr.assign(place(0), mir.Rvalue{Kind: mir.RvZero, Type: arrT}, sp)
		fArr.ret(sp)
	}

	// 6. Zero-sized struct Empty (no-op: no store, no memset).
	fZst := e.body(e.fn("ZeroZst", nil, zstT, 0))
	{
		sp := fZst.at(7, 3)
		z := fZst.local(zstT)
		fZst.assign(place(z), mir.Rvalue{Kind: mir.RvZero, Type: zstT}, sp)
		fZst.assign(place(0), mir.Rvalue{Kind: mir.RvZero, Type: zstT}, sp)
		fZst.ret(sp)
	}

	u := unitOf(e, []*mir.Body{
		fScalar.b, fBool.b, fFloat.b, fOptRef.b, fStruct.b, fArr.b, fZst.b,
	})

	for _, prof := range []types.Profile{types.Dev, types.Release} {
		ll := emit(t, e, u, types.X86_64Windows, prof)

		if body := fnText(ll, "mk.main.ZeroScalar"); !strings.Contains(body, "i32 0") {
			t.Errorf("%v ZeroScalar IR missing i32 0:\n%s", prof, body)
		} else if prof == types.Release && strings.Count(body, "alloca ") > 1 {
			t.Errorf("%v ZeroScalar should promote RvZero temp to SSA (got >1 alloca):\n%s", prof, body)
		}
		if body := fnText(ll, "mk.main.ZeroBool"); !strings.Contains(body, "store i8 0") {
			t.Errorf("%v ZeroBool IR missing store i8 0:\n%s", prof, body)
		}
		if body := fnText(ll, "mk.main.ZeroF64"); !strings.Contains(body, "double 0x0000000000000000") {
			t.Errorf("%v ZeroF64 IR missing double 0x0:\n%s", prof, body)
		}
		if body := fnText(ll, "mk.main.ZeroOptRef"); !strings.Contains(body, "ptr null") {
			t.Errorf("%v ZeroOptRef IR missing ptr null:\n%s", prof, body)
		}
		if body := fnText(ll, "mk.main.ZeroStruct"); !strings.Contains(body, "@llvm.memset") || !strings.Contains(body, "i8 0, i64 24") {
			t.Errorf("%v ZeroStruct IR missing 24-byte zero memset:\n%s", prof, body)
		}
		if body := fnText(ll, "mk.main.ZeroArr"); !strings.Contains(body, "@llvm.memset") || !strings.Contains(body, "i8 0, i64 16") {
			t.Errorf("%v ZeroArr IR missing 16-byte zero memset:\n%s", prof, body)
		}
		if body := fnText(ll, "mk.main.ZeroZst"); body == "" || strings.Contains(body, "@llvm.memset") || strings.Contains(body, "store ") {
			t.Errorf("%v ZeroZst IR should be a no-op:\n%s", prof, body)
		}

		dir := t.TempDir()
		clangC(t, types.X86_64Windows, dir, "o0", ll, "-O0")
		clangC(t, types.X86_64Windows, dir, "o2", ll, "-O2")
	}
}
