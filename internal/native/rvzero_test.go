// Why: the direct x86-64 backend must accept mir.RvZero without falling back
// to LLVM and must zero scalars, <=32B structs, >32B arrays (rep stosb), niche
// optionals, and zero-sized types accurately even when overwriting non-zero
// slots.
//
// What: TestNativeRvZeroEmit (COFF and ELF lowering) and
// TestNativeRvZeroExecWindows (native execution checking every zeroed value).
//
// How: builds one exported function RvZeroCheck that fills scalar, struct,
// 64-byte array, niche optional, and ZST locals with non-zero data, overwrites
// each with mir.RvZero, and folds all read-back checks into 100.

package native

import (
	"os"
	"path/filepath"
	"runtime"
	"testing"

	"mk/internal/mir"
	"mk/internal/types"
)

func buildRvZeroUnit() (*testEnv, *Unit) {
	e := newTestEnv()
	pairT := e.structT("ZPair", types.U8, types.I64, types.Bool)
	zstT := e.structT("ZEmpty")
	c64 := types.ConstArg{Kind: types.CAValue, Value: e.intConst(types.Int, 64)}
	arrT := e.tt.Array(c64, types.U8)
	optRefT := e.tt.Optional(e.tt.Ref(types.I32))

	fnID := e.fn("RvZeroCheck", nil, types.I64, 0)
	e.items.Get(fnID).Decl.(*types.FuncDecl).Sig.Extern = true
	f := e.body(fnID)
	sp := f.at(1, 1)

	// 1. Scalar i64: fill with 77, overwrite with RvZero.
	sc := f.local(types.I64)
	f.assign(place(sc), use(mir.Imm(types.I64, 77)), sp)
	f.assign(place(sc), mir.Rvalue{Kind: mir.RvZero, Type: types.I64}, sp)

	// 2. Struct Pair (24B, <= 32B zeroBytes path): fill non-zero, overwrite with RvZero.
	pr := f.local(pairT)
	f.assign(place(pr), mir.Rvalue{
		Kind: mir.RvAggregate,
		Agg:  mir.AggStruct,
		Item: e.tt.Get(pairT).Item,
		Ops:  f.b.AddOperands(mir.Imm(types.U8, 9), mir.Imm(types.I64, 55), mir.Imm(types.Bool, 1)),
	}, sp)
	f.assign(place(pr), mir.Rvalue{Kind: mir.RvZero, Type: pairT}, sp)

	// 3. Large array [64]u8 (> 32B rep stosb path): fill 0x5a, overwrite with RvZero.
	arr := f.local(arrT)
	f.assign(place(arr), mir.Rvalue{Kind: mir.RvRepeat, A: mir.Imm(types.U8, 0x5a), Len: c64, Type: arrT}, sp)
	f.assign(place(arr), mir.Rvalue{Kind: mir.RvZero, Type: arrT}, sp)

	// 4. Niche optional ?&i32: set to some(&n), overwrite with RvZero, read discriminant.
	n := f.local(types.I32)
	r := f.local(e.tt.Ref(types.I32))
	opt := f.local(optRefT)
	f.assign(place(n), use(mir.Imm(types.I32, 3)), sp)
	f.assign(place(r), mir.Rvalue{Kind: mir.RvRef, Borrow: mir.Shared, Place: place(n)}, sp)
	f.assign(place(opt), mir.Rvalue{Kind: mir.RvAggregate, Agg: mir.AggSome, Type: optRefT, Ops: f.b.AddOperands(mir.Copy(place(r)))}, sp)
	f.assign(place(opt), mir.Rvalue{Kind: mir.RvZero, Type: optRefT}, sp)
	discr := f.local(types.U64)
	f.assign(place(discr), mir.Rvalue{Kind: mir.RvDiscriminant, Place: place(opt)}, sp)

	// 5. ZST Empty: RvZero is a no-op.
	zst := f.local(zstT)
	f.assign(place(zst), mir.Rvalue{Kind: mir.RvZero, Type: zstT}, sp)

	// Accumulate: 100 + sc + pr.0 + pr.1 + pr.2 + arr[0] + arr[31] + arr[63] + discr.
	// Every zeroed value must contribute 0, so the final sum is 100.
	acc := f.local(types.I64)
	f.assign(place(acc), bin(mir.Add, mir.Imm(types.I64, 100), mir.Copy(place(sc))), sp)

	addU8 := func(p mir.Place) {
		w := f.local(types.I64)
		f.assign(place(w), mir.Rvalue{Kind: mir.RvCast, Cast: mir.CastLossless, A: mir.Copy(p), Type: types.I64}, sp)
		f.assign(place(acc), bin(mir.Add, mir.Copy(place(acc)), mir.Copy(place(w))), sp)
	}
	addU8(f.b.Place(pr, mir.Projection{Kind: mir.ProjField, A: 0, Type: types.U8}))
	f.assign(place(acc), bin(mir.Add, mir.Copy(place(acc)),
		mir.Copy(f.b.Place(pr, mir.Projection{Kind: mir.ProjField, A: 1, Type: types.I64}))), sp)
	bCast := f.local(types.I64)
	f.assign(place(bCast), mir.Rvalue{Kind: mir.RvCast, Cast: mir.CastLossless,
		A:    mir.Copy(f.b.Place(pr, mir.Projection{Kind: mir.ProjField, A: 2, Type: types.Bool})),
		Type: types.I64}, sp)
	f.assign(place(acc), bin(mir.Add, mir.Copy(place(acc)), mir.Copy(place(bCast))), sp)

	for _, idx := range []uint32{0, 31, 63} {
		addU8(f.b.Place(arr, mir.Projection{Kind: mir.ProjField, A: idx, Type: types.U8}))
	}
	dCast := f.local(types.I64)
	f.assign(place(dCast), mir.Rvalue{Kind: mir.RvCast, Cast: mir.CastTrunc, A: mir.Copy(place(discr)), Type: types.I64}, sp)
	f.assign(place(0), bin(mir.Add, mir.Copy(place(acc)), mir.Copy(place(dCast))), sp)
	f.ret(sp)

	u := &Unit{
		Packs: [][]int{{0}},
		Funcs: []Func{{Symbol: "RvZeroCheck", Key: "main.RvZeroCheck", Item: fnID, Body: f.b, Pack: 0}},
	}
	return e, u
}

func TestNativeRvZeroEmit(t *testing.T) {
	t.Parallel()
	e, u := buildRvZeroUnit()
	if err := u.Funcs[0].Body.Validate(&mir.Env{Types: e.tt}); err != nil {
		t.Fatalf("invalid test MIR: %v", err)
	}
	for _, target := range []types.Target{types.X86_64Windows, types.X86_64Linux} {
		res, err := EmitPack(u, 0, e, Config{Target: target, Profile: types.Dev})
		if err != nil {
			t.Fatalf("%s: EmitPack: %v", target.Name, err)
		}
		if res.FallbackReason != "" {
			t.Fatalf("%s: unexpected fallback %q", target.Name, res.FallbackReason)
		}
		if len(res.Object) == 0 {
			t.Fatalf("%s: empty object", target.Name)
		}
	}
}

func TestNativeRvZeroExecWindows(t *testing.T) {
	t.Parallel()
	if runtime.GOOS != "windows" {
		t.Skip("Windows COFF native execution test")
	}
	tl := needLLVM(t)
	e, u := buildRvZeroUnit()
	if err := u.Funcs[0].Body.Validate(&mir.Env{Types: e.tt}); err != nil {
		t.Fatalf("invalid test MIR: %v", err)
	}
	res, err := EmitPack(u, 0, e, Config{Target: types.X86_64Windows, Profile: types.Dev})
	if err != nil {
		t.Fatalf("EmitPack: %v", err)
	}
	if res.FallbackReason != "" {
		t.Fatalf("unexpected fallback %q", res.FallbackReason)
	}
	dir := t.TempDir()
	obj := filepath.Join(dir, "rvzero.o")
	if err := os.WriteFile(obj, res.Object, 0o644); err != nil {
		t.Fatal(err)
	}
	klib := makeKernel32Lib(t, tl, dir)
	src := nativeHarnessLL + `
declare i64 @RvZeroCheck()
define void @mk_start() noreturn nounwind {
  %r = call i64 @RvZeroCheck()
  call void @h_num(i64 %r)
  call void @h_write(ptr @s.nl, i64 1)
  %ok = icmp eq i64 %r, 100
  %code = select i1 %ok, i32 0, i32 3
  call void @ExitProcess(i32 %code)
  unreachable
}
`
	hobj := compileClang(t, tl, types.X86_64Windows, dir, "rvzero_h", ".ll", src, "-O0")
	exe := filepath.Join(dir, "rvzero.exe")
	runTool(t, tl.LLDLink, "/entry:mk_start", "/subsystem:console", "/nodefaultlib", "/Brepro", "/out:"+exe, obj, hobj, klib)
	out, code := runExeExit(t, exe)
	if code != 0 || out != "100\n" {
		t.Fatalf("RvZeroCheck: exit %d, output %q; want 0, \"100\\n\"", code, out)
	}
}
