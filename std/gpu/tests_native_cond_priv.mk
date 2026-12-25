// Why: `gpu.When[const Enabled: bool, T]` conditional struct fields/bindings
// and `gpu var` thread-private mutable globals must execute identically across
// CPU layout views, SPIR-V 1.6 (Vulkan), and HLSL SM 6 (D3D12 + WARP) with
// zero resource leaks and exact per-invocation isolation.
//
// What:
// 1. `gpu.When` struct layout parity (16B vs 32B, and middle-field 32B vs 48B)
//    between CPU `SizeOf`/`BytesOf`/`SliceBytes` and live GPU storage buffers,
//    plus conditional shader bindings (`Storage`, `Uniform`, `AccelStruct`,
//    `mut Workgroup`, `Immediate`) completely omitted from reflection and
//    `RequiredFeatures()` when `Enabled == false` and active when `true`.
// 2. `gpu var` module-level thread-private mutable arrays and scalars with
//    zero and non-zero constant initializers mutated across multiple `gpu`
//    helper functions (including dynamic indexing and `mut` element params),
//    verifying per-invocation isolation across 256 GPU threads.
//
// How: uses `ActiveAdapterKind` and `OpenNativeDevice` so running
// `MK_GPU_ADAPTER={d3d12,vulkan,warp} mk test --std=std.gpu --run='cond|priv'`
// exercises all three backends with strict LIFO cleanup.

// ============================================================================
// 1. Conditional Struct Fields & Conditional Shader Bindings (`gpu.When`)
// ============================================================================

struct CondRecord[const WithLamps: bool] {
    base: Vec4f
    extra: When[WithLamps, Vec4f]
}

struct CondMidRecord[const HasMid: bool] {
    head: Vec4f
    mid: When[HasMid, Vec4f]
    tail: Vec4f
}

struct CondLamp {
    color: Vec4f
}

struct CondEnv {
    ambient: Vec4f
}

struct CondImm {
    gain: f32
    pad0: f32
    pad1: f32
    pad2: f32
}

shader compute(64, 1, 1) CondBindCs[
    const WithLamps: bool,
    const WithEnv: bool,
    const UseShared: bool,
    const HasImm: bool,
    const WithRays: bool,
](
    ctx: ComputeCtx,
    gid: GlobalId,
    lid: LocalIndex,
    recs: Storage[0, 0, CondRecord[WithLamps]],
    dst: StorageMut[0, 1, Vec4f],
    lamps: When[WithLamps, Storage[0, 2, CondLamp]],
    env: When[WithEnv, Uniform[0, 3, CondEnv]],
    rt: When[WithRays, AccelStruct[0, 4]],
    wg: When[UseShared, mut Workgroup[[64]f32]],
    imm: When[HasImm, Immediate[CondImm]],
) {
    i := gid.X()
    r := recs[i]
    var acc := r.base
    if WithLamps {
        lamp := lamps.Get()[i & 3]
        acc = acc + r.extra.Get() + lamp.color
    }
    if WithEnv {
        acc = acc + env.Get().Get().ambient
    }
    if UseShared {
        wg.Get().SetAt[f32](lid.value, Cast[f32](lid.value & 7))
        ctx.WorkgroupBarrier()
        peer := wg.Get().GetAt[f32](63 - lid.value)
        acc = acc + V4(peer, peer, peer, peer)
    }
    if HasImm {
        acc = acc * imm.Get().Get().gain
    }
    if WithRays {
        var rq: RayQuery = Zero[RayQuery]()
        _ = rq
        ray := RayDesc(
            origin: V3(0.0, 0.0, 0.0),
            t_min: 0.01,
            direction: V3(0.0, 0.0, 1.0),
            t_max: 100.0,
        )
        hit := rt.Get().TraceNearest(ray, 0xFF, 0)
        if hit.found {
            acc = acc + V4(hit.t, 0.0, 0.0, 0.0)
        }
    }
    dst[i] = acc
}

test "native gpu cond: When struct layout parity (16B vs 32B) and conditional bindings" (sys: &System) {
    // --- CPU layout & zero-overhead byte-view checks (always run) ---
    Assert(SizeOf[CondRecord[false]]() == 16)
    Assert(SizeOf[CondRecord[true]]() == 32)
    Assert(SizeOf[CondMidRecord[false]]() == 32)
    Assert(SizeOf[CondMidRecord[true]]() == 48)

    var lite_recs: [64]CondRecord[false] = [Zero[CondRecord[false]](); 64]
    var full_recs: [64]CondRecord[true] = [Zero[CondRecord[true]](); 64]
    for i in 0..64 {
        f := Cast[f32](i)
        lite_recs[i] = CondRecord[false](
            base: V4(f, f + 1.0, f + 2.0, f + 3.0),
            extra: When[false, Vec4f].None(),
        )
        var extra := When[true, Vec4f].Some(V4(10.0, 20.0, 30.0, 40.0))
        Assert(extra.IsPresent())
        Assert(!lite_recs[i].extra.IsPresent())
        extra.Set(V4(10.0 + f, 20.0, 30.0, 40.0))
        full_recs[i] = CondRecord[true](
            base: V4(f, f + 1.0, f + 2.0, f + 3.0),
            extra,
        )
    }
    Assert(BytesOf(&lite_recs[0]).Len() == 16)
    Assert(BytesOf(&full_recs[0]).Len() == 32)
    Assert(SliceBytes(lite_recs[..]).Len() == 64 * 16)
    Assert(SliceBytes(full_recs[..]).Len() == 64 * 32)
    Assert(SliceBytesMut(mut lite_recs[..]).Len() == 64 * 16)
    Assert(SliceBytesMut(mut full_recs[..]).Len() == 64 * 32)

    // --- Reflection & capability checks ---
    cs_lite := ShaderOf(CondBindCs[false, false, false, false, false])
    cs_full := ShaderOf(CondBindCs[true, true, true, true, false])

    Assert(cs_lite.bindings.Len() == 2)
    Assert(cs_lite.workgroup_bytes == 0)
    Assert(cs_lite.immediate_size == 0)
    Assert(!cs_lite.uses_ray_query)
    Assert(!cs_lite.RequiredFeatures().ray_query)

    Assert(cs_full.bindings.Len() == 4)
    Assert(cs_full.workgroup_bytes == 64 * 4)
    Assert(cs_full.immediate_size == 16)
    Assert(!cs_full.uses_ray_query)
    Assert(!cs_full.RequiredFeatures().ray_query)

    kind := ActiveAdapterKind(sys.arena, sys.io) else return
    var dev := (try OpenNativeDevice(sys.arena, sys.heap, sys.io, kind, NoFeatures)) else return
    defer AssertCleanLeaks(sys, dev)

    vis_cs := Visibility(vertex: false, fragment: false, compute: true)
    var su := NoBufferUsage
    su.storage = true
    su.copy_src = true
    su.copy_dst = true
    var uu := NoBufferUsage
    uu.uniform = true
    uu.copy_dst = true
    var no_dyn: [0]u32 = []

    // --- Execute lite shader (16B records, only 2 bindings, no imm/wg/rt) ---
    bgl_lite := try dev.NewBindGroupLayoutFrom(&cs_lite, 0, vis_cs, "cond_lite_bgl")
    defer bgl_lite.Close(mut dev)
    k_lite := try dev.NewKernel(sys.io, &cs_lite, &[&bgl_lite], "cond_lite_k")
    defer k_lite.Close(mut dev)

    b_lite_in := try dev.UploadTyped(lite_recs[..], su, "cond_lite_in")
    defer b_lite_in.Close(mut dev)
    b_lite_out := try dev.NewTypedBuffer[Vec4f](64, su, "cond_lite_out")
    defer b_lite_out.Close(mut dev)
    bg_lite := try dev.NewBindGroup(&bgl_lite, &[
        BindEntry(binding: 0, bound: b_lite_in.Bound()),
        BindEntry(binding: 1, bound: b_lite_out.Bound()),
    ], "cond_lite_bg")
    defer bg_lite.Close(mut dev)

    {
        var enc := try dev.Encoder("cond_lite_enc")
        onerr enc.Abandon()
        {
            var cp := enc.ComputePass("cond_lite_pass")
            cp.SetKernel(&k_lite)
            cp.SetBindGroup(0, &bg_lite, &no_dyn)
            cp.Dispatch(1, 1, 1)
            cp.End()
        }
        try enc.Submit()
    }
    var got_lite: [64]Vec4f = [V4(0.0, 0.0, 0.0, 0.0); 64]
    try dev.ReadTyped(sys.io, &b_lite_out, 0, mut got_lite[..])
    for i in 0..64 {
        f := Cast[f32](i)
        Assert(Abs(got_lite[i].x - f) < 0.001)
        Assert(Abs(got_lite[i].y - (f + 1.0)) < 0.001)
        Assert(Abs(got_lite[i].z - (f + 2.0)) < 0.001)
        Assert(Abs(got_lite[i].w - (f + 3.0)) < 0.001)
    }

    // --- Execute full shader (32B records, 4 bindings, workgroup + immediate) ---
    bgl_full := try dev.NewBindGroupLayoutFrom(&cs_full, 0, vis_cs, "cond_full_bgl")
    defer bgl_full.Close(mut dev)
    k_full := try dev.NewKernel(sys.io, &cs_full, &[&bgl_full], "cond_full_k")
    defer k_full.Close(mut dev)

    lamps := [
        CondLamp(color: V4(1.0, 0.0, 0.0, 0.0)),
        CondLamp(color: V4(0.0, 2.0, 0.0, 0.0)),
        CondLamp(color: V4(0.0, 0.0, 3.0, 0.0)),
        CondLamp(color: V4(0.0, 0.0, 0.0, 4.0)),
    ]
    env := CondEnv(ambient: V4(0.5, 0.5, 0.5, 0.5))
    imm := CondImm(gain: 2.0, pad0: 0.0, pad1: 0.0, pad2: 0.0)

    b_full_in := try dev.UploadTyped(full_recs[..], su, "cond_full_in")
    defer b_full_in.Close(mut dev)
    b_full_out := try dev.NewTypedBuffer[Vec4f](64, su, "cond_full_out")
    defer b_full_out.Close(mut dev)
    b_lamps := try dev.UploadTyped(&lamps, su, "cond_lamps")
    defer b_lamps.Close(mut dev)
    b_env := try dev.UploadTyped(&[env], uu, "cond_env")
    defer b_env.Close(mut dev)
    bg_full := try dev.NewBindGroup(&bgl_full, &[
        BindEntry(binding: 0, bound: b_full_in.Bound()),
        BindEntry(binding: 1, bound: b_full_out.Bound()),
        BindEntry(binding: 2, bound: b_lamps.Bound()),
        BindEntry(binding: 3, bound: b_env.Bound()),
    ], "cond_full_bg")
    defer bg_full.Close(mut dev)

    {
        var enc := try dev.Encoder("cond_full_enc")
        onerr enc.Abandon()
        {
            var cp := enc.ComputePass("cond_full_pass")
            cp.SetKernel(&k_full)
            cp.SetBindGroup(0, &bg_full, &no_dyn)
            cp.SetImmediateTyped(&imm)
            cp.Dispatch(1, 1, 1)
            cp.End()
        }
        try enc.Submit()
    }
    var got_full: [64]Vec4f = [V4(0.0, 0.0, 0.0, 0.0); 64]
    try dev.ReadTyped(sys.io, &b_full_out, 0, mut got_full[..])
    for i in 0..64 {
        lamp := lamps[i & 3].color
        peer := Cast[f32]((63 - i) & 7)
        want := (full_recs[i].base + full_recs[i].extra.Get() + lamp + env.ambient + V4(
            peer,
            peer,
            peer,
            peer,
        )) * imm.gain
        Assert(Abs(got_full[i].x - want.x) < 0.001)
        Assert(Abs(got_full[i].y - want.y) < 0.001)
        Assert(Abs(got_full[i].z - want.z) < 0.001)
        Assert(Abs(got_full[i].w - want.w) < 0.001)
    }
}

// ============================================================================
// 2. Module-Level Mutable Thread-Private GPU Globals (`gpu var`)
// ============================================================================

gpu var PrivSlots: [8]f32 = [0.0; 8]
gpu var PrivWeights: [4]f32 = [1.0, 2.0, 4.0, 8.0]
gpu var PrivStep: u32 = 3

gpu PrivWriteSlot(idx: u32, val: f32) {
    PrivSlots[Cast[int](idx & 7)] = val
}

gpu PrivAccumSlot(dst: mut f32, delta: f32) {
    *dst += delta
}

gpu PrivEvalPattern(tid: u32): f32 {
    // Pattern interpreter: dynamic writes + inout helper mutation + loop readback.
    var s: u32 = 0
    for s < 8 {
        DontUnroll()
        w := PrivWeights[Cast[int]((s + tid) & 3)]
        PrivWriteSlot(s, Cast[f32](tid) * 0.25 + w)
        s += 1
    }
    pivot := (tid + PrivStep) & 7
    PrivStep += 1
    PrivAccumSlot(mut PrivSlots[Cast[int](pivot)], Cast[f32](PrivStep) * 10.0)
    var sum: f32 = 0.0
    var k: u32 = 0
    for k < 8 {
        DontUnroll()
        sum += PrivSlots[Cast[int](k)]
        k += 1
    }
    return sum
}

shader compute(64, 1, 1) PrivInterpCs(
    gid: GlobalId,
    dst: StorageMut[0, 0, f32],
) {
    tid := gid.X()
    dst[tid] = PrivEvalPattern(tid)
}

test "native gpu priv: gpu var thread-private mutable arrays and helper calls" (sys: &System) {
    cs := ShaderOf(PrivInterpCs)
    Assert(cs.bindings.Len() == 1)
    Assert(cs.workgroup_bytes == 0)
    Assert(!cs.uses_ray_query && !cs.uses_f16_arith)

    kind := ActiveAdapterKind(sys.arena, sys.io) else return
    var dev := (try OpenNativeDevice(sys.arena, sys.heap, sys.io, kind, NoFeatures)) else return
    defer AssertCleanLeaks(sys, dev)

    vis_cs := Visibility(vertex: false, fragment: false, compute: true)
    bgl := try dev.NewBindGroupLayoutFrom(&cs, 0, vis_cs, "priv_bgl")
    defer bgl.Close(mut dev)
    kern := try dev.NewKernel(sys.io, &cs, &[&bgl], "priv_k")
    defer kern.Close(mut dev)

    var su := NoBufferUsage
    su.storage = true
    su.copy_src = true
    su.copy_dst = true
    b_out := try dev.NewTypedBuffer[f32](256, su, "priv_out")
    defer b_out.Close(mut dev)
    bg := try dev.NewBindGroup(&bgl, &[
        BindEntry(binding: 0, bound: b_out.Bound()),
    ], "priv_bg")
    defer bg.Close(mut dev)

    var no_dyn: [0]u32 = []
    {
        var enc := try dev.Encoder("priv_enc")
        onerr enc.Abandon()
        {
            var cp := enc.ComputePass("priv_pass")
            cp.SetKernel(&kern)
            cp.SetBindGroup(0, &bg, &no_dyn)
            cp.DispatchFor(&kern, 256, 1, 1)
            cp.End()
        }
        try enc.Submit()
    }

    var got: [256]f32 = [0.0; 256]
    try dev.ReadTyped(sys.io, &b_out, 0, mut got[..])
    for i in 0..256 {
        // Each invocation starts with fresh PrivWeights=[1,2,4,8], PrivStep=3 -> PrivStep becomes 4.
        // Sum over s in 0..8 of (tid * 0.25 + weights[(s+tid)&3]) = 8 * tid * 0.25 + 2 * (1+2+4+8) = 2*tid + 30.
        // Plus PrivAccumSlot adds 4 * 10.0 = 40.0 -> exact expected value = 2*tid + 70.
        want := Cast[f32](i) * 2.0 + 70.0
        Assert(Abs(got[i] - want) < 0.001)
    }
}
