// Why: gpuir is the single lowered IR feeding both SPIR-V 1.6 and HLSL SM 6.0+;
// its lowering, helper inlining, structurization, uniformity checking (E1305),
// capability inference, and deterministic hashing must be verified end-to-end
// from real Mk shader source.
//
// What: tests compiling compute, const-generic compute, vertex, fragment (MRT +
// FragDepth), wave reduction, inline ray query, F16, storage textures, precise
// ops, and divergent barrier rejection (E1305) from Mk source through mono into
// gpuir.Module.
//
// How: builds a tiny test harness running syntax -> resolve -> check -> lower
// -> mono -> gpuir.Compile against a stub std.gpu module.

package gpuir

import (
	"encoding/binary"
	"math"
	"strings"
	"testing"

	"mk/internal/ast"
	"mk/internal/check"
	"mk/internal/diag"
	"mk/internal/iface"
	"mk/internal/lower"
	"mk/internal/mir"
	"mk/internal/mono"
	"mk/internal/resolve"
	"mk/internal/source"
	"mk/internal/syntax"
	"mk/internal/types"
)

const testStdGPU = `
export struct Vec2f { export x: f32; export y: f32 }
export struct Vec3f { export x: f32; export y: f32; export z: f32 }
export struct Vec4f { export x: f32; export y: f32; export z: f32; export w: f32 }
export struct Vec2i { export x: i32; export y: i32 }
export struct Vec3i { export x: i32; export y: i32; export z: i32 }
export struct Vec2u { export x: u32; export y: u32 }
export struct Vec3u { export x: u32; export y: u32; export z: u32 }
export struct Vec4u { export x: u32; export y: u32; export z: u32; export w: u32 }
export struct F16 { export bits: u16 }
export struct Vec4h { export x: F16; export y: F16; export z: F16; export w: F16 }
export struct Mat3x4f { export r0: Vec4f; export r1: Vec4f; export r2: Vec4f }
export struct CompiledShader { sealed: u8 }
export ShaderOf[F](entry: F): CompiledShader

export struct When[const Enabled: bool, T] { val: T }
export gpu When[Enabled, T].Some(v: T): When[Enabled, T] from v
export gpu When[Enabled, T].None(): When[Enabled, T]
export gpu When[Enabled, T].Get(&self): T from self
export gpu When[Enabled, T].Set(mut self, v: T into self)
export gpu When[Enabled, T].IsPresent(&self): bool

export gpu F16.FromF32(x: f32): F16 { _ = x; Panic("dev") }
export gpu F16.ToF32(self): f32 { _ = self; Panic("dev") }
export gpu F16.FromBits(bits: u16): F16 { return F16(bits) }
export gpu F16.ToBits(self): u16 { return self.bits }
export gpu F16.Abs(self): F16 { return F16(bits: self.bits & 0x7FFF) }
export gpu F16.Add(self, o: F16): F16 { _ = self; _ = o; Panic("dev") }
export gpu F16.Fma(self, b: F16, c: F16): F16 { _ = self; _ = b; _ = c; Panic("dev") }
export gpu Vec4f.Add(self, o: Vec4f): Vec4f { return Vec4f(x: self.x + o.x, y: self.y + o.y, z: self.z + o.z, w: self.w + o.w) }
export gpu Vec4f.Scale(self, s: f32): Vec4f { return Vec4f(x: self.x * s, y: self.y * s, z: self.z * s, w: self.w * s) }
export gpu Vec4f.MulScalar(self, s: f32): Vec4f { return Vec4f(x: self.x * s, y: self.y * s, z: self.z * s, w: self.w * s) }
export gpu PreciseFma(a: f32, b: f32, c: f32): f32 { return a * b + c }

export struct GlobalId { export xyz: Vec3u }
export struct WorkgroupId { export xyz: Vec3u }
export struct LocalIndex { export value: u32 }
export struct VertexId { export value: u32 }
export struct FragCoord { export xyzw: Vec4f }
export struct ComputeCtx { sealed: u8 }
export struct WaveCtx { sealed: u8 }
export struct IeeeFloatCtx { sealed: u8 }

export gpu ComputeCtx.WorkgroupBarrier(self) { _ = self }
export gpu WaveCtx.IsFirst(self): bool { _ = self; Panic("dev") }
export gpu WaveCtx.AddF32(self, v: f32): f32 { _ = self; _ = v; Panic("dev") }

export struct Uniform[const G: int, const B: int, T: Plain] { sealed: u8 }
export gpu Uniform[G, B, T].Get(&self): T { _ = self; Panic("dev") }
export struct Storage[const G: int, const B: int, T: Plain] { sealed: u8 }
export gpu Storage[G, B, T].Len(&self): u32 { _ = self; return 0 }
export gpu Storage[G, B, T].Get(&self, idx: u32): T { _ = self; _ = idx; Panic("dev") }
export struct StorageMut[const G: int, const B: int, T: Plain] { sealed: u8 }
export gpu StorageMut[G, B, T].Len(&self): u32 { _ = self; return 0 }
export gpu StorageMut[G, B, T].Get(&self, idx: u32): T { _ = self; _ = idx; Panic("dev") }
export gpu StorageMut[G, B, T].Set(self, idx: u32, val: T) { _ = self; _ = idx; _ = val }
export struct Immediate[T: Plain] { sealed: u8 }
export gpu Immediate[T].Get(&self): T { _ = self; Panic("dev") }
export struct Workgroup[T: Plain] { sealed: u8 }
export gpu Workgroup[T].Get(&self): T { _ = self; Panic("dev") }
export gpu Workgroup[T].Set(mut self, val: T) { _ = self; _ = val }
export gpu Workgroup[T].GetAt[E: Plain](&self, idx: u32): E { _ = self; _ = idx; Panic("dev") }
export gpu Workgroup[T].SetAt[E: Plain](mut self, idx: u32, val: E) { _ = self; _ = idx; _ = val }
export gpu Workgroup[T].GetAt2[E: Plain](&self, i: u32, j: u32): E { _ = self; _ = i; _ = j; Panic("dev") }
export gpu Workgroup[T].SetAt2[E: Plain](mut self, i: u32, j: u32, val: E) { _ = self; _ = i; _ = j; _ = val }
export gpu Workgroup[T].AtomicAdd(mut self, val: T): T { _ = self; _ = val; Panic("dev") }

export struct RayDesc { export origin: Vec3f; export t_min: f32; export direction: Vec3f; export t_max: f32 }
export struct RayHit {
	export found: bool
	export instance: u32
	export instance_index: u32
	export geometry: u32
	export primitive: u32
	export t: f32
	export barycentrics: Vec2f
	export front_face: bool
	export object_to_world: Mat3x4f
	export world_to_object: Mat3x4f
}
export struct AccelStruct[const G: int, const B: int] { sealed: u8 }
export gpu AccelStruct[G, B].TraceNearest(self, ray: RayDesc, mask: u32, flags: u32): RayHit { _ = self; _ = ray; _ = mask; _ = flags; Panic("dev") }
export struct RayQuery { sealed: u8 }
export gpu RayQuery.Proceed(mut self): bool { _ = self; Panic("dev") }

export struct FmtRgba8Unorm { sealed: u8 }
export struct Texture2D[const G: int, const B: int, T] { sealed: u8 }
export gpu Texture2D[G, B, T].Load(self, coord: Vec2i, mip: i32): Vec4f { _ = self; _ = coord; _ = mip; Panic("dev") }
export struct StorageTex3DMut[const G: int, const B: int, Fmt] { sealed: u8 }
export gpu StorageTex3DMut[G, B, Fmt].Store(self, coord: Vec3i, val: Vec4f) { _ = self; _ = coord; _ = val }

export struct Vertex[const Slot: int, V] { export val: V }
export struct Attr[const Loc: int, T] { export val: T }
export struct ClipPos { export xyzw: Vec4f }
export struct VertexOut[V] { export pos: Vec4f; export out: V }
export struct Flat[T] { export val: T }
export struct FragDepth { export val: f32 }
`

func normalizeLines(s string) string {
	return strings.ReplaceAll(s, "; ", "\n")
}

type testMonoEnv struct {
	tab    *types.Table
	items  *types.Items
	consts *types.ConstTable
	in     *source.Interner
	c      *check.Checker
	bodies map[types.ItemID]*mir.Body
	h      *iface.Hasher
	insts  *mono.Instances
}

func (e *testMonoEnv) Table() *types.Table                          { return e.tab }
func (e *testMonoEnv) Items() *types.Items                          { return e.items }
func (e *testMonoEnv) Consts() *types.ConstTable                    { return e.consts }
func (e *testMonoEnv) Interner() *source.Interner                   { return e.in }
func (e *testMonoEnv) Body(id types.ItemID) *mir.Body               { return e.bodies[id] }
func (e *testMonoEnv) Layout(t types.TypeID) *types.Layout          { l := e.c.Layout(t); return &l }
func (e *testMonoEnv) OnerrRuns(types.ItemID, mir.BlockID) bool     { return false }
func (e *testMonoEnv) SitePos(source.Span) (string, source.LineCol) { return "", source.LineCol{} }
func (e *testMonoEnv) RuntimeEntry(types.Key) (types.ItemID, bool)  { return types.NoItem, false }
func (e *testMonoEnv) Hasher() *iface.Hasher                        { return e.h }
func (e *testMonoEnv) World() iface.World                           { return e }
func (e *testMonoEnv) Part(types.Read) (source.Hash, bool)          { return source.Hash{}, false }
func (e *testMonoEnv) ImplMethod(types.ItemID, uint32, types.TypeID) (types.ItemID, []types.GenericArg, bool) {
	return types.NoItem, nil, false
}

func (e *testMonoEnv) LookupInstance(item types.ItemID, args []types.GenericArg) (*Instance, bool) {
	idx, ok := e.insts.Find(item, args)
	if !ok {
		return nil, false
	}
	in := &e.insts.List[idx]
	return &Instance{Item: in.Item, Args: in.Args, Body: in.Body, Symbol: in.Symbol, Name: in.Name}, true
}

func compileShaderFromSrc(t *testing.T, src, shaderName string) (*Module, []*diag.Diagnostic) {
	t.Helper()
	return compileShaderFromSrcWithSetup(t, src, shaderName, nil)
}

func compileShaderFromSrcWithSetup(t *testing.T, src, shaderName string, setup func(*types.Items, *types.ConstTable)) (*Module, []*diag.Diagnostic) {
	t.Helper()
	in := source.NewInterner()
	sm := source.NewSourceMap()
	items := types.NewItems()
	consts := types.NewConstTable()
	tab := types.NewTable(in, items, consts)
	bodies := map[types.ItemID]*mir.Body{}
	h := iface.NewHasher(tab, consts, func(id types.ItemID) *mir.Body { return bodies[id] })

	addMod := func(path string, std bool, code string, imports map[string]types.ModuleID, rs *resolve.Session, c *check.Checker) (types.ModuleID, *check.Module) {
		file := sm.Add(path+"/00.mk", []byte(code))
		f, pds := syntax.ParseFile(file, in, syntax.Options{AllowBodiless: std})
		if len(pds) > 0 {
			t.Fatalf("parse %s: %s: %s", path, pds[0].Code, pds[0].Message)
		}
		mid := items.AddModule(&types.Module{Path: path, Files: []source.FileID{file.ID}, Std: std, UnsafePermitted: std})
		rm := rs.Begin(&resolve.ModuleInput{Module: mid, Files: []*ast.File{f}, Imports: imports})
		info := rm.Finish(1)
		if len(info.Diags) > 0 {
			t.Fatalf("resolve %s: %v", path, info.Diags)
		}
		rds, gds := rm.Settle()
		if len(rds)+len(gds) > 0 {
			t.Fatalf("settle %s: %v %v", path, rds, gds)
		}
		cm := c.Signatures(&check.ModuleInput{Module: mid, Files: []*ast.File{f}, Info: info})
		if len(cm.Diags) > 0 {
			t.Fatalf("sig %s: %v", path, cm.Diags)
		}
		lcfg := &lower.Config{Types: tab, Items: items, Consts: consts, Interner: in, Validate: true, Sources: sm, Impls: lower.ImplsOf(c)}
		for _, uid := range cm.Units() {
			cb := c.Check(cm, uid)
			if len(cb.Diags) > 0 {
				t.Fatalf("check %s: %s: %s", path, cb.Diags[0].Code, cb.Diags[0].Message)
			}
			mb := lower.Lower(lcfg, lower.FromCheck(lcfg, c, cb))
			bodies[uid] = mb
		}
		return mid, cm
	}

	rs := resolve.NewSession(&resolve.Config{Interner: in, Sources: sm, Items: items})
	c := check.New(&check.Config{Interner: in, Types: tab, Items: items, Consts: consts, Target: types.X86_64Windows})
	gpuMid, _ := addMod("std.gpu", true, normalizeLines(testStdGPU), map[string]types.ModuleID{}, rs, c)
	_, _ = addMod("m", false, "import std.gpu\n"+src, map[string]types.ModuleID{"std.gpu": gpuMid}, rs, c)
	if setup != nil {
		setup(items, consts)
	}

	hostID, ok := items.ByKey(types.ItemKey("m", "Host"))
	if !ok {
		t.Fatal("missing Host root")
	}
	env := &testMonoEnv{tab: tab, items: items, consts: consts, in: in, c: c, bodies: bodies, h: h}
	insts, mds := mono.Collect(env, []mono.Root{{Kind: mono.RootMain, Item: hostID}}, mono.Options{Target: types.X86_64Windows, SkipContent: true})
	if len(mds) > 0 {
		t.Fatalf("mono: %v", mds)
	}
	env.insts = insts

	for i := range insts.List {
		ins := &insts.List[i]
		if ins.Name == shaderName || strings.HasPrefix(ins.Name, shaderName+"[") {
			return Compile(env, &Instance{Item: ins.Item, Args: ins.Args, Body: ins.Body, Symbol: ins.Symbol, Name: ins.Name})
		}
	}
	t.Fatalf("shader %q not found in mono instances", shaderName)
	return nil, nil
}

func TestGPUIRComputeWaveReduceAndCaps(t *testing.T) {
	t.Parallel()
	src := `
gpu WaveReduce[const MaxWaves: int](
	ctx: gpu.ComputeCtx,
	wave: gpu.WaveCtx,
	partials: mut gpu.Workgroup[[MaxWaves]f32],
	wave_count: mut gpu.Workgroup[u32],
	local_idx: u32,
	val: f32,
): f32 {
	if local_idx == 0 {
		wave_count.Set(0)
	}
	ctx.WorkgroupBarrier()
	ws := wave.AddF32(val)
	if wave.IsFirst() {
		slot := wave_count.AtomicAdd(1)
		partials.SetAt(slot, ws)
	}
	ctx.WorkgroupBarrier()
	var active := wave_count.Get()
	for active > 1 {
		half := active >> 1
		rem := active - half
		if local_idx < half {
			a := partials.GetAt[f32](local_idx)
			b := partials.GetAt[f32](local_idx + rem)
			partials.SetAt(local_idx, a + b)
		}
		ctx.WorkgroupBarrier()
		active = rem
	}
	return partials.GetAt[f32](0)
}

shader compute(N, 1, 1) ReduceKernel[const N: int](
	ctx: gpu.ComputeCtx,
	wave: gpu.WaveCtx,
	gid: gpu.GlobalId,
	lidx: gpu.LocalIndex,
	src: gpu.Storage[0, 0, f32],
	dst: gpu.StorageMut[0, 1, f32],
	partials: mut gpu.Workgroup[[64]f32],
	wcount: mut gpu.Workgroup[u32],
) {
	v := src[gid.xyz.x]
	total := WaveReduce[64](ctx, wave, mut partials, mut wcount, lidx.value, v)
	if lidx.value == 0 {
		dst[0] = total
	}
}

Host() {
	_ = gpu.ShaderOf(ReduceKernel[256])
}
`
	m, ds := compileShaderFromSrc(t, src, "m.ReduceKernel")
	if len(ds) != 0 {
		t.Fatalf("unexpected diagnostics: %v", ds)
	}
	if m.Stage != StageCompute || m.Caps.WorkgroupSize != [3]uint32{256, 1, 1} {
		t.Fatalf("unexpected stage/wg: %v %v", m.Stage, m.Caps.WorkgroupSize)
	}
	wantSG := SubgroupOpBasic | SubgroupOpArithmetic
	if m.Caps.SubgroupOps != wantSG {
		t.Fatalf("SubgroupOps = 0x%x, want 0x%x", m.Caps.SubgroupOps, wantSG)
	}
	if m.Caps.UsesRayQuery || m.Caps.UsesF16Arith || m.Caps.UsesF16Storage || m.Caps.UsesDrawParams || m.Caps.UsesStorageTex || m.Caps.UsesTex3D {
		t.Fatalf("baseline caps polluted: %+v", m.Caps)
	}
	// Deterministic hash check.
	m2, _ := compileShaderFromSrc(t, src, "m.ReduceKernel")
	if m.Hash() != m2.Hash() {
		t.Fatalf("non-deterministic GPUIR hash")
	}
}

func TestGPUIRUniformityRejectsDivergentBarrier(t *testing.T) {
	t.Parallel()
	t.Run("inside_divergent_if", func(t *testing.T) {
		t.Parallel()
		src := `
shader compute(64, 1, 1) BadBarrier(ctx: gpu.ComputeCtx, lidx: gpu.LocalIndex) {
	if lidx.value < 32 {
		ctx.WorkgroupBarrier()
	}
}
Host() {
	_ = gpu.ShaderOf(BadBarrier)
}
`
		_, ds := compileShaderFromSrc(t, src, "m.BadBarrier")
		if len(ds) == 0 || ds[0].Code != diag.E1305 {
			t.Fatalf("expected E1305, got %v", ds)
		}
	})
	t.Run("after_divergent_return", func(t *testing.T) {
		t.Parallel()
		src := `
shader compute(64, 1, 1) BadEarlyRet(ctx: gpu.ComputeCtx, gid: gpu.GlobalId, dst: gpu.StorageMut[0, 0, f32]) {
	if gid.xyz.x >= dst.Len() {
		return
	}
	ctx.WorkgroupBarrier()
	dst[gid.xyz.x] = 1.0
}
Host() {
	_ = gpu.ShaderOf(BadEarlyRet)
}
`
		_, ds := compileShaderFromSrc(t, src, "m.BadEarlyRet")
		if len(ds) == 0 || ds[0].Code != diag.E1305 {
			t.Fatalf("expected E1305 after conditional return, got %v", ds)
		}
	})
}

func TestGPUIRRayQueryF16StorageTex3DAndPrecise(t *testing.T) {
	t.Parallel()
	src := `
shader compute(8, 8, 1) Advanced(
	gid: gpu.GlobalId,
	accel: gpu.AccelStruct[0, 0],
	halfs: gpu.Storage[0, 1, gpu.Vec4h],
	tex3: gpu.StorageTex3DMut[0, 2, gpu.FmtRgba8Unorm],
	out: gpu.StorageMut[0, 3, f32],
	ieee: gpu.IeeeFloatCtx,
) {
	_ = ieee
	ray := gpu.RayDesc(
		origin: gpu.Vec3f(x: 0.0, y: 0.0, z: 0.0),
		t_min: 0.001,
		direction: gpu.Vec3f(x: 0.0, y: 0.0, z: 1.0),
		t_max: 100.0,
	)
	hit := accel.TraceNearest(ray, 255, 0)
	h := halfs[gid.xyz.x].x
	f := gpu.PreciseFma(h.ToF32(), hit.t, 1.0)
	if hit.found {
		out[gid.xyz.x] = f
	}
	tex3.Store(gpu.Vec3i(x: 0, y: 0, z: 0), gpu.Vec4f(x: f, y: 0.0, z: 0.0, w: 1.0))
}

Host() {
	_ = gpu.ShaderOf(Advanced)
}
`
	m, ds := compileShaderFromSrc(t, src, "m.Advanced")
	if len(ds) != 0 {
		t.Fatalf("unexpected diagnostics: %v", ds)
	}
	if !m.Caps.UsesRayQuery || !m.Caps.UsesF16Storage || !m.Caps.UsesF16Arith || m.Caps.UsesF16Uniform ||
		!m.Caps.UsesStorageTex || !m.Caps.UsesTex3D || !m.Caps.UsesInfNan {
		t.Fatalf("unexpected inferred caps: %+v", m.Caps)
	}
	dump := m.String()
	if !strings.Contains(dump, "rq_init") || !strings.Contains(dump, "precise(") || !strings.Contains(dump, "tex_store") {
		t.Fatalf("missing expected IR ops in dump:\n%s", dump)
	}
}

func TestGPUIRVertexAndFragmentStageIO(t *testing.T) {
	t.Parallel()
	src := `
struct Vert {
	pos: gpu.Attr[0, gpu.Vec3f]
	uv: gpu.Attr[1, gpu.Vec2f]
}
struct Varyings {
	uv: gpu.Vec2f
	id: gpu.Flat[u32]
}
struct FragOut {
	color: gpu.Vec4f
	ids: gpu.Vec2u
	depth: gpu.FragDepth
}
shader vertex VMain(v: gpu.Vertex[0, Vert], vid: gpu.VertexId): gpu.VertexOut[Varyings] {
	p := v.val.pos.val
	return gpu.VertexOut[Varyings](
		pos: gpu.Vec4f(x: p.x, y: p.y, z: p.z, w: 1.0),
		out: Varyings(uv: v.val.uv.val, id: gpu.Flat[u32](val: vid.value)),
	)
}
shader vertex VNoDrawParams(v: gpu.Vertex[0, Vert]): gpu.ClipPos {
	p := v.val.pos.val
	return gpu.ClipPos(xyzw: gpu.Vec4f(x: p.x, y: p.y, z: p.z, w: 1.0))
}
shader fragment FMain(v: Varyings, fc: gpu.FragCoord): FragOut {
	_ = fc
	return FragOut(
		color: gpu.Vec4f(x: v.uv.x, y: v.uv.y, z: 0.0, w: 1.0),
		ids: gpu.Vec2u(x: v.id.val, y: 1),
		depth: gpu.FragDepth(val: 0.25),
	)
}
Host() {
	_ = gpu.ShaderOf(VMain)
	_ = gpu.ShaderOf(VNoDrawParams)
	_ = gpu.ShaderOf(FMain)
}
`
	vm, ds := compileShaderFromSrc(t, src, "m.VMain")
	if len(ds) != 0 {
		t.Fatalf("VMain diags: %v", ds)
	}
	if !vm.Caps.UsesDrawParams || len(vm.Inputs) != 3 || len(vm.Outputs) != 3 {
		t.Fatalf("VMain caps/io: draw=%v in=%d out=%d", vm.Caps.UsesDrawParams, len(vm.Inputs), len(vm.Outputs))
	}
	v2, ds := compileShaderFromSrc(t, src, "m.VNoDrawParams")
	if len(ds) != 0 {
		t.Fatalf("VNoDrawParams diags: %v", ds)
	}
	if v2.Caps.UsesDrawParams {
		t.Fatalf("VNoDrawParams should not require DrawParameters")
	}
	fm, ds := compileShaderFromSrc(t, src, "m.FMain")
	if len(ds) != 0 {
		t.Fatalf("FMain diags: %v", ds)
	}
	if len(fm.Outputs) != 3 || fm.Outputs[2].Builtin != BuiltinFragDepth {
		t.Fatalf("FMain outputs: %+v", fm.Outputs)
	}
}

func TestGPUIRLoopCtrlResetBeforeLoop(t *testing.T) {
	t.Parallel()
	src := `
gpu EarlyReturnInLoop(n: u32): bool {
	for i in 0..4 {
		if n == Cast[u32](i) {
			return false
		}
	}
	return true
}

shader compute(64, 1, 1) LoopCtrlTest(gid: gpu.GlobalId, dst: gpu.StorageMut[0, 0, u32]) {
	if EarlyReturnInLoop(gid.xyz.x) {
		dst[gid.xyz.x] = 1
	}
}

Host() {
	_ = gpu.ShaderOf(LoopCtrlTest)
}
`
	m, ds := compileShaderFromSrc(t, src, "m.LoopCtrlTest")
	if len(ds) != 0 {
		t.Fatalf("unexpected diags: %v", ds)
	}
	// Verify helper emits explicit _loop_ctrl = 0u32 right before StLoop.
	dump := m.String()
	if !strings.Contains(dump, "_loop_ctrl") {
		t.Fatalf("expected _loop_ctrl in multi-exit loop IR:\n%s", dump)
	}
	foundReset := false
	for _, fn := range m.Funcs {
		for i := 1; i < len(fn.Body); i++ {
			if fn.Body[i].Kind == StLoop && fn.Body[i-1].Kind == StAssign &&
				fn.Body[i-1].RHS != nil && fn.Body[i-1].RHS.Kind == ExConst && fn.Body[i-1].RHS.Bits == 0 {
				if strings.HasPrefix(fn.Locals[fn.Body[i-1].LHS.Local].Name, "_loop_ctrl") {
					foundReset = true
				}
			}
		}
	}
	if !foundReset {
		t.Fatalf("missing explicit _loop_ctrl = 0u32 reset before StLoop:\n%s", dump)
	}
}

func TestGPUIRAdversarialRegressions(t *testing.T) {
	t.Parallel()

	t.Run("optional_and_payload_enum_unwrap", func(t *testing.T) {
		t.Parallel()
		src := `
enum Hit {
	Miss
	Val(x: f32)
}

gpu UnwrapOpt(v: ?f32): f32 {
	return match v {
		some(x) { x }
		none { -1.0 }
	}
}

gpu UnwrapEnum(h: Hit): f32 {
	return match h {
		.Miss { 0.0 }
		.Val(x) { x * 2.0 }
	}
}

shader compute(64, 1, 1) OptEnumCs(gid: gpu.GlobalId, dst: gpu.StorageMut[0, 0, f32]) {
	o: ?f32 = if gid.xyz.x > 0 { some(3.5) } else { none }
	h := if gid.xyz.x > 1 { Hit.Val(x: 4.0) } else { Hit.Miss }
	dst[gid.xyz.x] = UnwrapOpt(o) + UnwrapEnum(h)
}

Host() { _ = gpu.ShaderOf(OptEnumCs) }
`
		m, ds := compileShaderFromSrc(t, src, "m.OptEnumCs")
		if len(ds) != 0 {
			t.Fatalf("unexpected diags: %v", ds)
		}
		if m.Stage != StageCompute {
			t.Fatalf("unexpected stage: %v", m.Stage)
		}
	})

	t.Run("uniform_for_cond_post_loop_barrier", func(t *testing.T) {
		t.Parallel()
		src := `
shader compute(64, 1, 1) ForCondBarrier(ctx: gpu.ComputeCtx, lidx: gpu.LocalIndex, wg: mut gpu.Workgroup[[64]f32], dst: gpu.StorageMut[0, 0, f32]) {
	var n: u32 = 4
	for n > 0 {
		wg.SetAt(lidx.value, 1.0)
		ctx.WorkgroupBarrier()
		n -= 1
	}
	ctx.WorkgroupBarrier()
	dst[lidx.value] = wg.GetAt[f32](lidx.value)
}

Host() { _ = gpu.ShaderOf(ForCondBarrier) }
`
		_, ds := compileShaderFromSrc(t, src, "m.ForCondBarrier")
		if len(ds) != 0 {
			t.Fatalf("uniform post-loop barrier falsely rejected: %v", ds)
		}
	})

	t.Run("workgroup_2d_second_index_divergence", func(t *testing.T) {
		t.Parallel()
		src := `
shader compute(64, 1, 1) BadWg2D(ctx: gpu.ComputeCtx, lidx: gpu.LocalIndex, tile: mut gpu.Workgroup[[4][64]f32]) {
	if tile.GetAt2[f32](0, lidx.value) > 0.0 {
		ctx.WorkgroupBarrier()
	}
}

Host() { _ = gpu.ShaderOf(BadWg2D) }
`
		_, ds := compileShaderFromSrc(t, src, "m.BadWg2D")
		if len(ds) == 0 || ds[0].Code != diag.E1305 {
			t.Fatalf("expected E1305 for 2D Workgroup.GetAt2 divergent 2nd index, got %v", ds)
		}
	})

	t.Run("const_ref_and_bool_const_generic_and_f16_intrinsics", func(t *testing.T) {
		t.Parallel()
		src := `
const LUT: [4]f32 = [1.0, 2.0, 3.0, 4.0]

gpu ReadLut(lut: &[4]f32, i: u32): f32 {
	return (*lut)[Cast[int](i & 3)]
}

gpu NestedEarlyRet(slots: mut [4]f32, k: u32): f32 {
	if k > 0 {
		for i in 0..4 {
			for j in 0..4 {
				if Cast[u32](i + j) == k {
					slots[0] = 99.0
					return 42.0
				}
			}
		}
	}
	return -1.0
}

shader compute(64, 1, 1) FeaturesCs[const ENABLED: bool](
	gid: gpu.GlobalId,
	dst: gpu.StorageMut[0, 0, f32],
) {
	var slots: [4]f32 = [0.0, 0.0, 0.0, 0.0]
	var out: f32 = 0.0
	if ENABLED {
		h := gpu.F16.FromBits(0x3C00)
		ha := h.Abs().Fma(h, h)
		_ = ha.ToBits()
		out = ReadLut(&LUT, gid.xyz.x) + NestedEarlyRet(mut slots, gid.xyz.x) + ha.ToF32()
	}
	dst[gid.xyz.x] = out
}

Host() { _ = gpu.ShaderOf(FeaturesCs[true]) }
`
		m, ds := compileShaderFromSrc(t, src, "m.FeaturesCs")
		if len(ds) != 0 {
			t.Fatalf("unexpected diags: %s: %s", ds[0].Code, ds[0].Message)
		}
		if !m.Caps.UsesF16Arith {
			t.Fatalf("expected UsesF16Arith=true for F16 intrinsics")
		}
	})
}

func TestGPUIRWhenAndPrivate(t *testing.T) {
	t.Parallel()

	t.Run("when_struct_and_bindings_disabled_vs_enabled", func(t *testing.T) {
		t.Parallel()
		src := `
struct Rec[const Extra: bool] {
	a: gpu.Vec4f
	mid: gpu.When[Extra, gpu.Vec4f]
	b: gpu.Vec4f
}

struct Env {
	gain: gpu.Vec4f
}

struct Imm {
	scale: f32
	pad0: f32
	pad1: f32
	pad2: f32
}

shader compute(64, 1, 1) CondCs[const Full: bool](
	ctx: gpu.ComputeCtx,
	gid: gpu.GlobalId,
	lid: gpu.LocalIndex,
	recs: gpu.Storage[0, 0, Rec[Full]],
	dst: gpu.StorageMut[0, 1, gpu.Vec4f],
	env: gpu.When[Full, gpu.Uniform[0, 2, Env]],
	rt: gpu.When[Full, gpu.AccelStruct[0, 3]],
	shadow: gpu.When[Full, gpu.Texture2D[0, 4, f32]],
	wg: gpu.When[Full, mut gpu.Workgroup[[64]f32]],
	imm: gpu.When[Full, gpu.Immediate[Imm]],
) {
	r := recs[gid.xyz.x]
	var out := r.a + r.b
	if Full {
		var rq: gpu.RayQuery = Zero[gpu.RayQuery]()
		_ = rq
		h := gpu.F16.FromF32(imm.Get().Get().scale)
		e := env.Get().Get()
		sh := shadow.Get().Load(gpu.Vec2i(x: 0, y: 0), 0)
		wg.Get().SetAt[f32](lid.value, h.ToF32())
		ctx.WorkgroupBarrier()
		ray := gpu.RayDesc(
			origin: gpu.Vec3f(x: 0.0, y: 0.0, z: 0.0),
			t_min: 0.01,
			direction: gpu.Vec3f(x: 0.0, y: 0.0, z: 1.0),
			t_max: 100.0,
		)
		hit := rt.Get().TraceNearest(ray, 0xFF, 0)
		bonus := if hit.found { hit.t } else { wg.Get().GetAt[f32](lid.value) }
		out = (out + r.mid.Get() + e.gain + sh) * bonus
	}
	dst[gid.xyz.x] = out
}

Host() {
	_ = gpu.ShaderOf(CondCs[false])
	_ = gpu.ShaderOf(CondCs[true])
}
`
		mOff, ds := compileShaderFromSrc(t, src, "m.CondCs[false]")
		if len(ds) != 0 {
			t.Fatalf("CondCs[false] diags: %v", ds)
		}
		if len(mOff.Bindings) != 2 {
			t.Fatalf("CondCs[false] bindings = %d, want 2", len(mOff.Bindings))
		}
		if len(mOff.Workgroups) != 0 || mOff.Immediate != nil {
			t.Fatalf("CondCs[false] should omit workgroup & immediate: wg=%d imm=%v", len(mOff.Workgroups), mOff.Immediate)
		}
		if mOff.Caps.UsesRayQuery || mOff.Caps.UsesF16Arith {
			t.Fatalf("CondCs[false] leaked dead-branch caps: rq=%v f16=%v", mOff.Caps.UsesRayQuery, mOff.Caps.UsesF16Arith)
		}
		// Verify Rec[false] has 2 fields (a at 0, b at 16) and Size == 32.
		recOff := mOff.Types.Get(mOff.Bindings[0].ElemType)
		if recOff.Kind != TyStruct || len(recOff.Fields) != 2 || recOff.Size != 32 || recOff.Fields[1].Offset != 16 {
			t.Fatalf("Rec[false] lowered struct = kind %v fields %d size %d", recOff.Kind, len(recOff.Fields), recOff.Size)
		}

		mOn, ds2 := compileShaderFromSrc(t, src, "m.CondCs[true]")
		if len(ds2) != 0 {
			t.Fatalf("CondCs[true] diags: %v", ds2)
		}
		if len(mOn.Bindings) != 5 {
			t.Fatalf("CondCs[true] bindings = %d, want 5", len(mOn.Bindings))
		}
		if len(mOn.Workgroups) != 1 || mOn.Immediate == nil {
			t.Fatalf("CondCs[true] should include workgroup & immediate: wg=%d imm=%v", len(mOn.Workgroups), mOn.Immediate)
		}
		if !mOn.Caps.UsesRayQuery || !mOn.Caps.UsesF16Arith {
			t.Fatalf("CondCs[true] missing caps: rq=%v f16=%v", mOn.Caps.UsesRayQuery, mOn.Caps.UsesF16Arith)
		}
		recOn := mOn.Types.Get(mOn.Bindings[0].ElemType)
		if recOn.Kind != TyStruct || len(recOn.Fields) != 3 || recOn.Size != 48 || recOn.Fields[2].Offset != 32 {
			t.Fatalf("Rec[true] lowered struct = kind %v fields %d size %d", recOn.Kind, len(recOn.Fields), recOn.Size)
		}
	})

	t.Run("live_disabled_when_rejected_with_E1301", func(t *testing.T) {
		t.Parallel()
		cases := []struct {
			name string
			body string
		}{
			{"get_false", `w := gpu.When[false, f32].None(); dst[0] = w.Get()`},
			{"set_false", `var w := gpu.When[false, f32].None(); w.Set(1.0); dst[0] = 0.0`},
			{"some_false", `_ = gpu.When[false, f32].Some(1.0); dst[0] = 0.0`},
			{"none_true", `_ = gpu.When[true, f32].None(); dst[0] = 0.0`},
		}
		for _, tc := range cases {
			tc := tc
			t.Run(tc.name, func(t *testing.T) {
				t.Parallel()
				src := `
shader compute(1, 1, 1) BadWhen(dst: gpu.StorageMut[0, 0, f32]) {
` + normalizeLines(tc.body) + `
}
Host() { _ = gpu.ShaderOf(BadWhen) }
`
				_, ds := compileShaderFromSrc(t, src, "m.BadWhen")
				if len(ds) == 0 || ds[0].Code != diag.E1301 {
					t.Fatalf("%s: expected E1301, got %v", tc.name, ds)
				}
			})
		}
	})

	t.Run("gpu_var_privates_and_helpers", func(t *testing.T) {
		t.Parallel()
		src := `
gpu var Slots: [8]f32 = [0.0; 8]
gpu var Weights: [4]f32 = [1.0, 2.0, 4.0, 8.0]
gpu var Counter: u32 = 3

gpu SetSlot(i: u32, v: f32) {
	Slots[Cast[int](i & 7)] = v
}

gpu AddMut(dst: mut f32, v: f32) {
	*dst += v
}

shader compute(64, 1, 1) PrivCs(gid: gpu.GlobalId, dst: gpu.StorageMut[0, 0, f32]) {
	k := gid.xyz.x & 7
	SetSlot(k, Weights[Cast[int](k & 3)])
	Counter += 1
	AddMut(mut Slots[Cast[int](k)], Cast[f32](Counter))
	dst[gid.xyz.x] = Slots[Cast[int](k)]
}

Host() { _ = gpu.ShaderOf(PrivCs) }
`
		m, ds := compileShaderFromSrcWithSetup(t, src, "m.PrivCs", func(items *types.Items, consts *types.ConstTable) {
			if wid, ok := items.ByKey(types.ItemKey("m", "Weights")); ok {
				gd := items.Get(wid).Decl.(*types.GlobalDecl)
				buf := make([]byte, 16)
				for i, fv := range []float32{1.0, 2.0, 4.0, 8.0} {
					binary.LittleEndian.PutUint32(buf[i*4:], math.Float32bits(fv))
				}
				gd.Value = consts.Intern(types.ConstValue{Type: gd.Type, Align: 4, Bytes: buf})
				gd.HasValue = true
			}
			if cid, ok := items.ByKey(types.ItemKey("m", "Counter")); ok {
				gd := items.Get(cid).Decl.(*types.GlobalDecl)
				buf := make([]byte, 4)
				binary.LittleEndian.PutUint32(buf, 3)
				gd.Value = consts.Intern(types.ConstValue{Type: gd.Type, Align: 4, Bytes: buf})
				gd.HasValue = true
			}
		})
		if len(ds) != 0 {
			t.Fatalf("PrivCs diags: %v", ds)
		}
		if len(m.Privates) != 3 {
			t.Fatalf("expected 3 Module.Privates, got %d:\n%s", len(m.Privates), m.String())
		}
		// Verify non-zero initializers were decoded (Weights = ExConstruct, Counter = ExConst(3)).
		foundWeights, foundCounter := false, false
		for _, pv := range m.Privates {
			if pv.Name == "Weights" && pv.Init != nil && pv.Init.Kind == ExConstruct && len(pv.Init.Args) == 4 {
				foundWeights = true
			}
			if pv.Name == "Counter" && pv.Init != nil && pv.Init.Kind == ExConst && pv.Init.Bits == 3 {
				foundCounter = true
			}
		}
		if !foundWeights || !foundCounter {
			t.Fatalf("unexpected private initializers:\n%s", m.String())
		}
	})

	t.Run("non_inlined_helper_gpu_var_uniformity", func(t *testing.T) {
		t.Parallel()
		// #4: Non-inlined helper writing varying value to gpu var must trigger E1305 on barrier.
		srcBad := `
gpu var Flag: u32 = 0

gpu SetFlag(v: u32) {
	var acc: u32 = v
	if v > 1 {
		acc = acc + 2
	} else {
		acc = acc + 3
	}
	if acc > 4 {
		Flag = acc
	} else {
		Flag = 0
	}
}

shader compute(64, 1, 1) DivPrivHelper(ctx: gpu.ComputeCtx, lid: gpu.LocalIndex, dst: gpu.StorageMut[0, 0, u32]) {
	SetFlag(lid.value)
	if Flag == 0 {
		ctx.WorkgroupBarrier()
	}
	dst[lid.value] = Flag
}

Host() { _ = gpu.ShaderOf(DivPrivHelper) }
`
		_, ds := compileShaderFromSrc(t, srcBad, "m.DivPrivHelper")
		if len(ds) == 0 || ds[0].Code != diag.E1305 {
			t.Fatalf("expected E1305 for non-inlined helper writing varying gpu var before barrier, got %v", ds)
		}

		// Positive control: uniform arg (WorkgroupId) to same non-inlined helper stays uniform.
		srcGood := `
gpu var Flag: u32 = 0

gpu SetFlag(v: u32) {
	var acc: u32 = v
	if v > 1 {
		acc = acc + 2
	} else {
		acc = acc + 3
	}
	if acc > 4 {
		Flag = acc
	} else {
		Flag = 0
	}
}

shader compute(64, 1, 1) UnifPrivHelper(ctx: gpu.ComputeCtx, wg: gpu.WorkgroupId, lid: gpu.LocalIndex, dst: gpu.StorageMut[0, 0, u32]) {
	SetFlag(wg.xyz.x)
	if Flag == 0 {
		ctx.WorkgroupBarrier()
	}
	dst[lid.value] = Flag
}

Host() { _ = gpu.ShaderOf(UnifPrivHelper) }
`
		if _, dsGood := compileShaderFromSrc(t, srcGood, "m.UnifPrivHelper"); len(dsGood) != 0 {
			t.Fatalf("uniform helper write to gpu var should not trigger E1305, got %v", dsGood)
		}
	})

	t.Run("zero_sized_when_in_array_opt_enum_and_local_when_rq_and_short_circuit", func(t *testing.T) {
		t.Parallel()
		// #5, #6, #10: [4]When[false, f32], ?When[false, f32], enum with When[false, f32] payload,
		// local When[true, RayQuery], local When[true, StorageMut], and `runtime && Enabled` pruning.
		src := `
struct ZeroArrRec {
	a: u32
	z: [4]gpu.When[false, f32]
}

enum MixedEnum {
	A(v: u32)
	B(w: gpu.When[false, f32])
}

shader compute(64, 1, 1) EdgeCs[const Enabled: bool](
	gid: gpu.GlobalId,
	dst: gpu.StorageMut[0, 0, ZeroArrRec],
	opt_buf: gpu.When[Enabled, gpu.Storage[0, 1, f32]],
) {
	var o: ?gpu.When[false, f32] = some(gpu.When[false, f32].None())
	var tag: u32 = 0
	match o {
		some(_) { tag = 1 }
		none {}
	}
	var e := MixedEnum.B(w: gpu.When[false, f32].None())
	match e {
		MixedEnum.A(v) { tag = tag + v }
		MixedEnum.B(..) { tag = tag + 2 }
	}
	// #10: runtime && Enabled (false) must prune opt_buf.Get().
	if gid.xyz.x == 0 && Enabled {
		b := opt_buf.Get()
		tag = tag + Cast[u32](b[0])
	}
	// #6: local When[true, StorageMut] and local When[true, RayQuery] must not allocate bogus value locals.
	wbuf := gpu.When[true, gpu.StorageMut[0, 0, ZeroArrRec]].Some(dst)
	var rq: gpu.RayQuery = Zero[gpu.RayQuery]()
	wrq := gpu.When[true, gpu.RayQuery].Some(rq)
	var q := wrq.Get()
	if q.Proceed() {
		tag = tag + 1
	}
	wbuf.Get()[gid.xyz.x] = ZeroArrRec(a: tag, z: [gpu.When[false, f32].None(); 4])
}

Host() { _ = gpu.ShaderOf(EdgeCs[false]) }
`
		m, ds := compileShaderFromSrc(t, src, "m.EdgeCs[false]")
		if len(ds) != 0 {
			t.Fatalf("EdgeCs[false] diags: %v", ds)
		}
		// Ensure zero TyVoid fields exist in any lowered struct or array type.
		for ti, ty := range m.Types.List {
			if ty.Kind == TyArray && ty.Elem == m.Types.Void {
				t.Fatalf("type t%d is illegal array of TyVoid:\n%s", ti, m.String())
			}
			if ty.Kind == TyStruct {
				for _, f := range ty.Fields {
					if f.Type == m.Types.Void {
						t.Fatalf("type t%d (%s) has illegal TyVoid field %q:\n%s", ti, ty.Name, f.Name, m.String())
					}
				}
			}
		}
		// Ensure every TyRayQuery local has IsRayQuery == true (no bogus non-RQ local).
		for _, fn := range m.Funcs {
			for li, l := range fn.Locals {
				if l.Type == m.Types.RayQuery && !l.IsRayQuery {
					t.Fatalf("fn %s local l%d has TyRayQuery with IsRayQuery=false:\n%s", fn.Name, li, m.String())
				}
			}
		}
	})

	t.Run("rv_field_count_uses_layout_fields", func(t *testing.T) {
		t.Parallel()
		// #11: RvFieldCount returns len(Layout.Fields) == 0 for When[false, f32] and 1 for When[true, f32].
		src := `
struct Holder {
	a: gpu.When[false, f32]
	b: gpu.When[true, f32]
}
shader compute(1, 1, 1) Dummy(dst: gpu.StorageMut[0, 0, u32]) {
	var h: Holder = Holder(a: gpu.When[false, f32].None(), b: gpu.When[true, f32].Some(1.0))
	dst[0] = Cast[u32](h.b.Get())
}
Host() { _ = gpu.ShaderOf(Dummy) }
`
		in := source.NewInterner()
		sm := source.NewSourceMap()
		items := types.NewItems()
		consts := types.NewConstTable()
		tab := types.NewTable(in, items, consts)
		bodies := map[types.ItemID]*mir.Body{}
		h := iface.NewHasher(tab, consts, func(id types.ItemID) *mir.Body { return bodies[id] })
		rs := resolve.NewSession(&resolve.Config{Interner: in, Sources: sm, Items: items})
		chk := check.New(&check.Config{Interner: in, Types: tab, Items: items, Consts: consts, Target: types.X86_64Windows})
		addM := func(path string, std bool, code string, imps map[string]types.ModuleID) types.ModuleID {
			file := sm.Add(path+"/00.mk", []byte(code))
			f, _ := syntax.ParseFile(file, in, syntax.Options{AllowBodiless: std})
			mid := items.AddModule(&types.Module{Path: path, Files: []source.FileID{file.ID}, Std: std, UnsafePermitted: std})
			rm := rs.Begin(&resolve.ModuleInput{Module: mid, Files: []*ast.File{f}, Imports: imps})
			info := rm.Finish(1)
			rm.Settle()
			cm := chk.Signatures(&check.ModuleInput{Module: mid, Files: []*ast.File{f}, Info: info})
			for _, uid := range cm.Units() {
				chk.Check(cm, uid)
			}
			return mid
		}
		gmid := addM("std.gpu", true, normalizeLines(testStdGPU), map[string]types.ModuleID{})
		addM("m", false, "import std.gpu\n"+src, map[string]types.ModuleID{"std.gpu": gmid})
		whenID, _ := items.ByKey(types.ItemKey("std.gpu", "When"))
		cFalse := consts.Intern(types.ConstValue{Type: types.Bool, Align: 1, Bytes: []byte{0}})
		cTrue := consts.Intern(types.ConstValue{Type: types.Bool, Align: 1, Bytes: []byte{1}})
		wFalse := tab.Named(whenID, []types.GenericArg{
			{IsConst: true, Const: types.ConstArg{Kind: types.CAValue, Value: cFalse}},
			types.TypeArg(types.F32),
		})
		wTrue := tab.Named(whenID, []types.GenericArg{
			{IsConst: true, Const: types.ConstArg{Kind: types.CAValue, Value: cTrue}},
			types.TypeArg(types.F32),
		})
		env := &testMonoEnv{tab: tab, items: items, consts: consts, in: in, c: chk, bodies: bodies, h: h}
		comp := &compiler{env: env, mod: &Module{Types: NewTypeTable()}}
		fl := &funcLower{c: comp, mod: comp.mod}
		ex0 := fl.lowerRvalue(&mir.Rvalue{Kind: mir.RvFieldCount, Type: wFalse}, source.Span{})
		ex1 := fl.lowerRvalue(&mir.Rvalue{Kind: mir.RvFieldCount, Type: wTrue}, source.Span{})
		if ex0.Bits != 0 || ex1.Bits != 1 {
			t.Fatalf("RvFieldCount(When[false])=%d When[true]=%d, want 0 and 1", ex0.Bits, ex1.Bits)
		}
	})
}
