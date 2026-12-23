// Why: GPU programming introduces strict signature, layout, subset, binding,
// recursion, and host-intrinsic rules (E1301..E1304) that must be enforced
// cleanly at type-check time without impacting non-GPU code.
//
// What: unit tests for GPU literal defaulting, operator/index sugar,
// ShaderOf/BytesOf/SliceBytes/VertexLayoutOf validation, and diagnostics
// E1301, E1302, E1303, E1304.
//
// How: builds small modules against a minimal fake std.gpu stub in newWorld
// and checks stage-5 and stage-6 diagnostics.

package check

import (
	"testing"

	"mk/internal/diag"
	"mk/internal/types"
)

const fakeStdGPU = `
export struct Vec2f {
	export x: f32
	export y: f32
}

export struct Vec3f {
	export x: f32
	export y: f32
	export z: f32
}

export struct Vec4f {
	export x: f32
	export y: f32
	export z: f32
	export w: f32
}

export struct Vec2u {
	export x: u32
	export y: u32
}

export struct Vec3u {
	export x: u32
	export y: u32
	export z: u32
}

export struct Vec4u {
	export x: u32
	export y: u32
	export z: u32
	export w: u32
}

export struct F16 {
	export bits: u16
}

export struct Mat4f {
	export c0: Vec4f
	export c1: Vec4f
	export c2: Vec4f
	export c3: Vec4f
}

export struct Mat3x4f {
	export r0: Vec4f
	export r1: Vec4f
	export r2: Vec4f
}

export gpu Vec4f.Add(self, o: Vec4f): Vec4f {
	return Vec4f(x: self.x + o.x, y: self.y + o.y, z: self.z + o.z, w: self.w + o.w)
}

export gpu Vec4f.Scale(self, s: f32): Vec4f {
	return Vec4f(x: self.x * s, y: self.y * s, z: self.z * s, w: self.w * s)
}

export gpu Vec4f.Neg(self): Vec4f {
	return Vec4f(x: -self.x, y: -self.y, z: -self.z, w: -self.w)
}

export struct CompiledShader {
	sealed: u8
}

export enum StepMode {
	Vertex
	Instance
}

export struct VertexLayout {
	sealed: u8
}

export ShaderOf[F](entry: F): CompiledShader
export BytesOf[T: Plain](v: &T): []u8 from v
export SliceBytes[T: Plain](xs: []T): []u8 from xs
export SliceBytesMut[T: Plain](xs: mut []T): mut []u8 from xs
export VertexLayoutOf[V](step: StepMode): VertexLayout

export struct When[const Enabled: bool, T] {
	val: T
}
export gpu When[Enabled, T].Some(v: T): When[Enabled, T] from v
export gpu When[Enabled, T].None(): When[Enabled, T]
export gpu When[Enabled, T].Get(&self): T from self
export gpu When[Enabled, T].Set(mut self, v: T into self)
export gpu When[Enabled, T].IsPresent(&self): bool

export struct GlobalId {
	export xyz: Vec3u
}

export struct LocalIndex {
	export value: u32
}

export struct VertexId {
	export value: u32
}

export struct InstanceId {
	export value: u32
}

export struct FragCoord {
	export xyzw: Vec4f
}

export struct ComputeCtx {
	sealed: u8
}

export struct FragmentCtx {
	sealed: u8
}

export struct WaveCtx {
	sealed: u8
}

export struct IeeeFloatCtx {
	sealed: u8
}

export gpu ComputeCtx.WorkgroupBarrier(self) {
	_ = self
}

export struct Uniform[const G: int, const B: int, T: Plain] {
	sealed: u8
}

export gpu Uniform[G, B, T].Get(&self): T {
	_ = self
	Panic("dev")
}

export struct Storage[const G: int, const B: int, T: Plain] {
	sealed: u8
}

export gpu Storage[G, B, T].Len(&self): u32 {
	_ = self
	return 0
}

export gpu Storage[G, B, T].Get(&self, idx: u32): T {
	_ = self
	_ = idx
	Panic("dev")
}

export struct StorageMut[const G: int, const B: int, T: Plain] {
	sealed: u8
}

export gpu StorageMut[G, B, T].Len(&self): u32 {
	_ = self
	return 0
}

export gpu StorageMut[G, B, T].Get(&self, idx: u32): T {
	_ = self
	_ = idx
	Panic("dev")
}

export gpu StorageMut[G, B, T].Set(self, idx: u32, val: T) {
	_ = self
	_ = idx
	_ = val
}

export gpu StorageMut[G, B, T].AtomicAdd(self, idx: u32, val: T): T {
	_ = self
	_ = idx
	_ = val
	Panic("dev")
}

export struct Immediate[T: Plain] {
	sealed: u8
}

export gpu Immediate[T].Get(&self): T {
	_ = self
	Panic("dev")
}

export struct Workgroup[T: Plain] {
	sealed: u8
}

export gpu Workgroup[T].Get(&self): T {
	_ = self
	Panic("dev")
}

export gpu Workgroup[T].Set(mut self, val: T) {
	_ = self
	_ = val
}

export gpu Workgroup[T].GetAt[E: Plain](&self, idx: u32): E {
	_ = self
	_ = idx
	Panic("dev")
}

export gpu Workgroup[T].SetAt[E: Plain](mut self, idx: u32, val: E) {
	_ = self
	_ = idx
	_ = val
}

export struct AccelStruct[const G: int, const B: int] {
	sealed: u8
}

export struct FmtRgba8Unorm {
	sealed: u8
}

export struct StorageTex2DMut[const G: int, const B: int, Fmt] {
	sealed: u8
}

export struct Vertex[const Slot: int, V] {
	export val: V
}

export struct Attr[const Loc: int, T] {
	export val: T
}

export struct ClipPos {
	export xyzw: Vec4f
}

export struct VertexOut[V] {
	export pos: Vec4f
	export out: V
}

export struct Flat[T] {
	export val: T
}

export struct FragDepth {
	export val: f32
}
`

func checkGPUMod(t *testing.T, src string) (*world, []*diag.Diagnostic) {
	t.Helper()
	w := newWorld(t, true)
	gb := w.add("std.gpu", opt{std: true}, fakeStdGPU)
	if len(gb.rdiags) > 0 || len(gb.m.Diags) > 0 {
		t.Fatalf("fake std.gpu failed: r=%s c=%s", dump(w, gb.rdiags), dump(w, gb.m.Diags))
	}
	b := w.add("m", opt{}, "import std.gpu\n"+src)
	all := append([]*diag.Diagnostic{}, b.rdiags...)
	all = append(all, b.m.Diags...)
	for _, u := range b.m.Units() {
		body := w.c.Check(b.m, u)
		all = append(all, body.Diags...)
	}
	return w, all
}

func hasCode(ds []*diag.Diagnostic, code diag.Code) bool {
	for _, d := range ds {
		if d.Code == code {
			return true
		}
	}
	return false
}

func TestGPUValidPrograms(t *testing.T) {
	t.Parallel()
	src := `
struct Params {
	scale: f32
	pad0: f32
	pad1: f32
	pad2: f32
}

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

gpu Helper(a: gpu.Vec4f, s: f32): gpu.Vec4f {
	var k := 2.0
	var n := 1
	_ = n
	return (a + (-a)) * (s * k)
}

shader compute(64, 1, 1) ComputeKernel(
	ctx: gpu.ComputeCtx,
	gid: gpu.GlobalId,
	lidx: gpu.LocalIndex,
	p: gpu.Uniform[0, 0, Params],
	src: gpu.Storage[0, 1, f32],
	dst: gpu.StorageMut[0, 2, f32],
	shared: mut gpu.Workgroup[[64]f32],
	accel: gpu.AccelStruct[0, 3],
	tex: gpu.StorageTex2DMut[0, 4, gpu.FmtRgba8Unorm],
) {
	_ = accel
	_ = tex
	i := gid.xyz.x
	shared[lidx.value] = src[i] * p.Get().scale
	ctx.WorkgroupBarrier()
	if i < dst.Len() {
		dst[i] = shared[lidx.value]
	}
}

shader compute(N, 1, 1) GenericKernel[const N: int](
	gid: gpu.GlobalId,
	dst: gpu.StorageMut[0, 0, f32],
) {
	i := gid.xyz.x
	if i < dst.Len() {
		dst[i] = 1.0
	}
}

shader vertex VertMain(v: gpu.Vertex[0, Vert], vid: gpu.VertexId): gpu.VertexOut[Varyings] {
	p := v.val.pos.val
	return gpu.VertexOut[Varyings](
		pos: gpu.Vec4f(x: p.x, y: p.y, z: p.z, w: 1.0),
		out: Varyings(uv: v.val.uv.val, id: gpu.Flat[u32](val: vid.value)),
	)
}

shader fragment FragMain(v: Varyings, fc: gpu.FragCoord): FragOut {
	_ = fc
	return FragOut(
		color: gpu.Vec4f(x: v.uv.x, y: v.uv.y, z: 0.0, w: 1.0),
		ids: gpu.Vec2u(x: v.id.val, y: 0),
		depth: gpu.FragDepth(val: 0.5),
	)
}

Host(p: &Params, xs: []Params) {
	_ = gpu.ShaderOf(ComputeKernel)
	_ = gpu.ShaderOf(GenericKernel[32])
	_ = gpu.ShaderOf(VertMain)
	_ = gpu.ShaderOf(FragMain)
	_ = gpu.BytesOf(p)
	_ = gpu.SliceBytes(xs)
	_ = gpu.VertexLayoutOf[Vert](gpu.StepMode.Vertex)
}
`
	w, ds := checkGPUMod(t, src)
	if len(ds) != 0 {
		t.Fatalf("expected 0 diagnostics, got:\n%s", dump(w, ds))
	}
}

func TestGPUDiagnosticsE1301(t *testing.T) {
	t.Parallel()
	cases := []struct {
		name string
		src  string
	}{
		{
			name: "call_non_gpu",
			src: `
CpuOnly(x: f32): f32 {
	return x
}
gpu Bad(x: f32): f32 {
	return CpuOnly(x)
}`,
		},
		{
			name: "direct_call_shader",
			src: `
shader compute(1, 1, 1) K() {}
Host() {
	K()
}`,
		},
		{
			name: "f64_local",
			src: `
gpu Bad() {
	var x: f64 = 1.0
	_ = x
}`,
		},
		{
			name: "panic_in_gpu",
			src: `
gpu Bad() {
	Panic("no")
}`,
		},
		{
			name: "shaderof_non_shader",
			src: `
gpu Helper() {}
Host() {
	_ = gpu.ShaderOf(Helper)
}`,
		},
		{
			name: "atomic_on_f32",
			src: `
shader compute(1, 1, 1) K(b: gpu.StorageMut[0, 0, f32]) {
	_ = b.AtomicAdd(0, 1.0)
}`,
		},
	}
	for _, tc := range cases {
		tc := tc
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()
			w, ds := checkGPUMod(t, tc.src)
			if !hasCode(ds, diag.E1301) {
				t.Fatalf("%s: expected E1301, got:\n%s", tc.name, dump(w, ds))
			}
		})
	}
}

func TestGPUDiagnosticsE1302(t *testing.T) {
	t.Parallel()
	cases := []struct {
		name string
		src  string
	}{
		{
			name: "padded_struct_in_storage",
			src: `
struct Padded {
	a: u8
	b: u32
}
shader compute(1, 1, 1) K(b: gpu.Storage[0, 0, Padded]) {
	_ = b
}`,
		},
		{
			name: "padded_struct_in_bytesof",
			src: `
struct Padded {
	a: u8
	b: u32
}
Host(p: &Padded) {
	_ = gpu.BytesOf(p)
}`,
		},
		{
			name: "uniform_array_bad_stride",
			src: `
struct BadUbo {
	xs: [4]f32
}
shader compute(1, 1, 1) K(u: gpu.Uniform[0, 0, BadUbo]) {
	_ = u
}`,
		},
		{
			name: "immediate_too_large",
			src: `
struct Big {
	xs: [36]u32
}
shader compute(1, 1, 1) K(im: gpu.Immediate[Big]) {
	_ = im
}`,
		},
		{
			name: "workgroup_too_large",
			src: `
shader compute(1, 1, 1) K(w: mut gpu.Workgroup[[9000]u32]) {
	_ = w
}`,
		},
		{
			name: "int_varying_without_flat",
			src: `
struct BadVary {
	id: u32
}
shader vertex V(): gpu.VertexOut[BadVary] {
	return gpu.VertexOut[BadVary](
		pos: gpu.Vec4f(x: 0.0, y: 0.0, z: 0.0, w: 1.0),
		out: BadVary(id: 0),
	)
}`,
		},
	}
	for _, tc := range cases {
		tc := tc
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()
			w, ds := checkGPUMod(t, tc.src)
			if !hasCode(ds, diag.E1302) {
				t.Fatalf("%s: expected E1302, got:\n%s", tc.name, dump(w, ds))
			}
		})
	}
}

func TestGPUDiagnosticsE1303(t *testing.T) {
	t.Parallel()
	cases := []struct {
		name string
		src  string
	}{
		{
			name: "duplicate_binding",
			src: `
shader compute(1, 1, 1) K(a: gpu.Storage[0, 1, f32], b: gpu.Storage[0, 1, f32]) {
	_ = a
	_ = b
}`,
		},
		{
			name: "storagemut_in_fragment",
			src: `
shader fragment F(b: gpu.StorageMut[0, 0, f32]): gpu.Vec4f {
	_ = b
	return gpu.Vec4f(x: 0.0, y: 0.0, z: 0.0, w: 1.0)
}`,
		},
		{
			name: "workgroup_product_overflow",
			src:  `shader compute(32, 32, 2) K() {}`,
		},
		{
			name: "generic_workgroup_overflow",
			src: `
shader compute(N, 1, 1) K[const N: int]() {}
Host() {
	_ = gpu.ShaderOf(K[2048])
}`,
		},
		{
			name: "compute_nonzero_return",
			src: `
shader compute(1, 1, 1) K(): u32 {
	return 0
}`,
		},
	}
	for _, tc := range cases {
		tc := tc
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()
			w, ds := checkGPUMod(t, tc.src)
			if !hasCode(ds, diag.E1303) {
				t.Fatalf("%s: expected E1303, got:\n%s", tc.name, dump(w, ds))
			}
		})
	}
}

func TestGPUDiagnosticsE1304Recursion(t *testing.T) {
	t.Parallel()
	t.Run("direct", func(t *testing.T) {
		t.Parallel()
		w, ds := checkGPUMod(t, `
gpu Fact(n: u32): u32 {
	if n <= 1 {
		return 1
	}
	return n * Fact(n - 1)
}`)
		if !hasCode(ds, diag.E1304) {
			t.Fatalf("expected E1304 for direct recursion, got:\n%s", dump(w, ds))
		}
	})
	t.Run("mutual", func(t *testing.T) {
		t.Parallel()
		w, ds := checkGPUMod(t, `
gpu Even(n: u32): bool {
	if n == 0 {
		return true
	}
	return Odd(n - 1)
}
gpu Odd(n: u32): bool {
	if n == 0 {
		return false
	}
	return Even(n - 1)
}`)
		if !hasCode(ds, diag.E1304) {
			t.Fatalf("expected E1304 for mutual recursion, got:\n%s", dump(w, ds))
		}
	})
}

func TestGPUWhenAndPrivateVar(t *testing.T) {
	t.Parallel()

	t.Run("when_struct_layout_and_byte_views", func(t *testing.T) {
		t.Parallel()
		src := `
struct Record[const WithLamps: bool] {
	base: gpu.Vec4f
	extra: gpu.When[WithLamps, gpu.Vec4f]
}

struct MidRecord[const Flag: bool] {
	a: gpu.Vec4f
	mid: gpu.When[Flag, gpu.Vec4f]
	b: gpu.Vec4f
}

Host() {
	var r0: Record[false] = Record[false](
		base: gpu.Vec4f(x: 1.0, y: 2.0, z: 3.0, w: 4.0),
		extra: gpu.When[false, gpu.Vec4f].None(),
	)
	var r1: Record[true] = Record[true](
		base: gpu.Vec4f(x: 1.0, y: 2.0, z: 3.0, w: 4.0),
		extra: gpu.When[true, gpu.Vec4f].Some(gpu.Vec4f(x: 5.0, y: 6.0, z: 7.0, w: 8.0)),
	)
	var rs0: [2]Record[false] = [r0, r0]
	var rs1: [2]Record[true] = [r1, r1]
	_ = gpu.BytesOf(&r0)
	_ = gpu.BytesOf(&r1)
	_ = gpu.SliceBytes(&rs0)
	_ = gpu.SliceBytes(&rs1)
	_ = gpu.SliceBytesMut(mut rs0)
	_ = gpu.SliceBytesMut(mut rs1)
}
`
		w, ds := checkGPUMod(t, src)
		if len(ds) != 0 {
			t.Fatalf("unexpected diagnostics:\n%s", dump(w, ds))
		}
		boolConst := func(v bool) types.GenericArg {
			b := byte(0)
			if v {
				b = 1
			}
			cid := w.consts.Intern(types.ConstValue{Type: types.Bool, Align: 1, Bytes: []byte{b}})
			return types.GenericArg{IsConst: true, Const: types.ConstArg{Kind: types.CAValue, Value: cid}}
		}
		recID, ok := w.items.ByKey(types.ItemKey("m", "Record"))
		if !ok {
			t.Fatal("missing Record")
		}
		rFalse := w.tab.Named(recID, []types.GenericArg{boolConst(false)})
		rTrue := w.tab.Named(recID, []types.GenericArg{boolConst(true)})
		if l := w.c.Layout(rFalse); l.Shape.Size != 16 || l.Shape.Align != 4 {
			t.Fatalf("Record[false] layout = (%d, %d), want (16, 4)", l.Shape.Size, l.Shape.Align)
		}
		if l := w.c.Layout(rTrue); l.Shape.Size != 32 || l.Shape.Align != 4 {
			t.Fatalf("Record[true] layout = (%d, %d), want (32, 4)", l.Shape.Size, l.Shape.Align)
		}
		midID, ok := w.items.ByKey(types.ItemKey("m", "MidRecord"))
		if !ok {
			t.Fatal("missing MidRecord")
		}
		mFalse := w.tab.Named(midID, []types.GenericArg{boolConst(false)})
		mTrue := w.tab.Named(midID, []types.GenericArg{boolConst(true)})
		if l := w.c.Layout(mFalse); l.Shape.Size != 32 || l.Fields[2].Offset != 16 {
			t.Fatalf("MidRecord[false] layout = size %d b.off %d, want (32, 16)", l.Shape.Size, l.Fields[2].Offset)
		}
		if l := w.c.Layout(mTrue); l.Shape.Size != 48 || l.Fields[2].Offset != 32 {
			t.Fatalf("MidRecord[true] layout = size %d b.off %d, want (48, 32)", l.Shape.Size, l.Fields[2].Offset)
		}
	})

	t.Run("when_bindings_and_collision_rules", func(t *testing.T) {
		t.Parallel()
		// Disabled binding at (0,0) must not collide with active binding at (0,0).
		w, ds := checkGPUMod(t, `
shader compute(64, 1, 1) NoCollide(
	gid: gpu.GlobalId,
	off: gpu.When[false, gpu.Storage[0, 0, f32]],
	on: gpu.StorageMut[0, 0, f32],
	wg: gpu.When[true, mut gpu.Workgroup[u32]],
) {
	if off.IsPresent() {
		_ = off.Get()[0]
	}
	wg.Get().Set(gid.xyz.x)
	on[gid.xyz.x] = 1.0
}
Host() { _ = gpu.ShaderOf(NoCollide) }
`)
		if len(ds) != 0 {
			t.Fatalf("disabled binding should not collide, got:\n%s", dump(w, ds))
		}

		// Enabled binding at (0,0) colliding with active binding at (0,0) -> E1303.
		w2, ds2 := checkGPUMod(t, `
shader compute(64, 1, 1) Collide(
	off: gpu.When[true, gpu.Storage[0, 0, f32]],
	on: gpu.StorageMut[0, 0, f32],
) {
	_ = off
	_ = on
}
Host() { _ = gpu.ShaderOf(Collide) }
`)
		if !hasCode(ds2, diag.E1303) {
			t.Fatalf("expected E1303 for enabled binding collision, got:\n%s", dump(w2, ds2))
		}

		// Generic mutually exclusive bindings at (0,0): valid for (true,false)/(false,true), E1303 for (true,true).
		w3, ds3 := checkGPUMod(t, `
shader compute(64, 1, 1) Excl[const A: bool, const B: bool](
	a: gpu.When[A, gpu.Storage[0, 0, f32]],
	b: gpu.When[B, gpu.Storage[0, 0, f32]],
	dst: gpu.StorageMut[0, 1, f32],
) {
	var v: f32 = 0.0
	if A { v = a.Get()[0] }
	if B { v = v + b.Get()[0] }
	dst[0] = v
}
Host() {
	_ = gpu.ShaderOf(Excl[true, false])
	_ = gpu.ShaderOf(Excl[false, true])
}
`)
		if len(ds3) != 0 {
			t.Fatalf("mutually exclusive generic When bindings should pass, got:\n%s", dump(w3, ds3))
		}
		w4, ds4 := checkGPUMod(t, `
shader compute(64, 1, 1) ExclBad[const A: bool, const B: bool](
	a: gpu.When[A, gpu.Storage[0, 0, f32]],
	b: gpu.When[B, gpu.Storage[0, 0, f32]],
) {
	_ = a
	_ = b
}
Host() { _ = gpu.ShaderOf(ExclBad[true, true]) }
`)
		if !hasCode(ds4, diag.E1303) {
			t.Fatalf("expected E1303 for ExclBad[true, true], got:\n%s", dump(w4, ds4))
		}
	})

	t.Run("when_soundness_bound", func(t *testing.T) {
		t.Parallel()
		w, ds := checkGPUMod(t, `
F(x: gpu.When[true, mut i32]) {
	_ = x
}
`)
		if !hasCode(ds, diag.E0701) {
			t.Fatalf("expected E0701 for gpu.When[true, mut i32], got:\n%s", dump(w, ds))
		}
	})

	t.Run("gpu_var_valid_and_diagnostics", func(t *testing.T) {
		t.Parallel()
		w, ds := checkGPUMod(t, `
gpu var Slots: [8]f32 = [0.0; 8]
gpu var Counter: u32 = 1

gpu BumpSlot(dst: mut f32, add: f32) {
	*dst += add
}

shader compute(64, 1, 1) UsePriv(gid: gpu.GlobalId, dst: gpu.StorageMut[0, 0, f32]) {
	k := gid.xyz.x & 7
	Slots[Cast[int](k)] = Cast[f32](Counter)
	Counter += 1
	BumpSlot(mut Slots[Cast[int](k)], 2.0)
	dst[gid.xyz.x] = Slots[Cast[int](k)]
}
Host() { _ = gpu.ShaderOf(UsePriv) }
`)
		if len(ds) != 0 {
			t.Fatalf("valid gpu var failed check:\n%s", dump(w, ds))
		}

		badCases := []struct {
			name string
			src  string
			want diag.Code
		}{
			{"i64", `gpu var X: i64 = 0`, diag.E1301},
			{"f64", `gpu var X: f64 = 0.0`, diag.E1301},
			{"int", `gpu var X: int = 0`, diag.E1301},
			{"handle", `gpu var X: gpu.Storage[0, 0, f32] = Zero[gpu.Storage[0, 0, f32]]()`, diag.E1301},
			{"packed", "packed struct P {\n\ta: u32\n\tb: u32\n}\ngpu var X: P = Zero[P]()", diag.E1302},
			{"zero_sized_arr", `gpu var X: [0]f32 = []`, diag.E1302},
			{"empty_struct", `struct E {}` + "\n" + `gpu var X: E = E()`, diag.E1302},
			{"section", `gpu var X: u32 = 0 section ".gpu"`, diag.E1301},
			{"cpu_read_gpu_var", `gpu var X: u32 = 0` + "\n" + `Host(): u32 { return X }`, diag.E1301},
			{"cpu_write_gpu_var", `gpu var X: u32 = 0` + "\n" + `Host() { X = 1 }`, diag.E1301},
			{"gpu_read_cpu_var", `var CpuX: u32 = 0` + "\n" + `gpu G(): u32 { return CpuX }`, diag.E1301},
		}
		for _, tc := range badCases {
			tc := tc
			t.Run(tc.name, func(t *testing.T) {
				t.Parallel()
				bw, bds := checkGPUMod(t, tc.src)
				if !hasCode(bds, tc.want) {
					t.Fatalf("%s: expected %s, got:\n%s", tc.name, tc.want, dump(bw, bds))
				}
			})
		}
	})

	t.Run("adversarial_when_regressions", func(t *testing.T) {
		t.Parallel()

		// #9: BytesOf / SliceBytes / SliceBytesMut accept structs with When[false, &T] and When[false, str].
		wRef, dsRef := checkGPUMod(t, `
struct WithRefWhen {
	x: u32
	w: gpu.When[false, &u32]
	s: gpu.When[false, str]
}
Host() {
	var v: WithRefWhen = WithRefWhen(x: 1, w: gpu.When[false, &u32].None(), s: gpu.When[false, str].None())
	var vs: [2]WithRefWhen = [v, v]
	_ = gpu.BytesOf(&v)
	_ = gpu.SliceBytes(&vs)
	_ = gpu.SliceBytesMut(mut vs)
}
`)
		if len(dsRef) != 0 {
			t.Fatalf("WithRefWhen in BytesOf/SliceBytes should pass, got:\n%s", dump(wRef, dsRef))
		}

		// #7: Nested gpu.When[A, gpu.When[B, T]] in Immediate, VertexLayoutOf, vertex shader, and fragment varyings.
		wNest, dsNest := checkGPUMod(t, `
struct ImmNested {
	x: f32
	y: gpu.When[true, gpu.When[true, f32]]
	z: gpu.When[true, gpu.When[false, f32]]
}

struct VertNested {
	pos: gpu.Attr[0, gpu.Vec3f]
	nrm: gpu.When[true, gpu.When[true, gpu.Attr[1, gpu.Vec3f]]]
	skip: gpu.When[true, gpu.When[false, gpu.Attr[2, gpu.Vec2f]]]
}

struct VaryNested {
	uv: gpu.Vec2f
	opt_on: gpu.When[true, gpu.When[true, gpu.Vec4f]]
	opt_off: gpu.When[true, gpu.When[false, gpu.Vec4f]]
}

shader compute(1, 1, 1) CsNest(imm: gpu.Immediate[ImmNested], dst: gpu.StorageMut[0, 0, f32]) {
	p := imm.Get()
	dst[0] = p.x + p.y.Get().Get()
}

shader vertex VsNest(v: gpu.Vertex[0, VertNested]): gpu.VertexOut[VaryNested] {
	return gpu.VertexOut[VaryNested](
		pos: gpu.Vec4f(x: v.val.pos.val.x, y: v.val.pos.val.y, z: v.val.pos.val.z, w: 1.0),
		out: VaryNested(
			uv: gpu.Vec2f(x: 0.0, y: 0.0),
			opt_on: gpu.When[true, gpu.When[true, gpu.Vec4f]].Some(gpu.When[true, gpu.Vec4f].Some(gpu.Vec4f(x: 1.0, y: 0.0, z: 0.0, w: 1.0))),
			opt_off: gpu.When[true, gpu.When[false, gpu.Vec4f]].Some(gpu.When[false, gpu.Vec4f].None()),
		),
	)
}

shader fragment FsNest(v: VaryNested): gpu.Vec4f {
	return v.opt_on.Get().Get()
}

Host() {
	_ = gpu.ShaderOf(CsNest)
	_ = gpu.ShaderOf(VsNest)
	_ = gpu.ShaderOf(FsNest)
	_ = gpu.VertexLayoutOf[VertNested](gpu.StepMode.Vertex)
}
`)
		if len(dsNest) != 0 {
			t.Fatalf("nested When across Immediate/Vertex/Varying should pass, got:\n%s", dump(wNest, dsNest))
		}

		// #5 & #7: Zero-sized Workgroup types (When[false, f32], [4]When[false, f32], EmptyNested) -> E1302.
		badWG := []struct {
			name string
			src  string
		}{
			{"direct_when_false", `shader compute(1, 1, 1) K(wg: mut gpu.Workgroup[gpu.When[false, f32]]) { _ = wg }`},
			{"array_when_false", `shader compute(1, 1, 1) K(wg: mut gpu.Workgroup[[4]gpu.When[false, f32]]) { _ = wg }`},
			{"empty_nested", "struct EmptyNested {\n\tw: gpu.When[true, gpu.When[false, f32]]\n}\nshader compute(1, 1, 1) K(wg: mut gpu.Workgroup[EmptyNested]) { _ = wg }"},
		}
		for _, tc := range badWG {
			tc := tc
			t.Run("workgroup_zero_"+tc.name, func(t *testing.T) {
				t.Parallel()
				bw, bds := checkGPUMod(t, tc.src)
				if !hasCode(bds, diag.E1302) {
					t.Fatalf("%s: expected E1302 for zero-sized Workgroup, got:\n%s", tc.name, dump(bw, bds))
				}
			})
		}
	})
}
