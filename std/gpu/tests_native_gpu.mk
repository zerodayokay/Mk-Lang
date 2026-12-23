// Why: native Mk GPU shaders (`shader compute/vertex/fragment`, `gpu` helpers,
// `ShaderOf`, `BytesOf`, `SliceBytes`, `SliceBytesMut`, `VertexLayoutOf`) and
// the 0.15.1 std.gpu runtime expansions (storage textures, 3D textures,
// indirect draw/dispatch, subgroups, F16) must pass end-to-end on real D3D12,
// Vulkan, and WARP backends with strict LIFO cleanup and zero leaks/errors.
//
// What: live hardware tests covering compute parity, const-generic reductions
// (power-of-two + non-power-of-two), multi-stage portable wave reductions,
// native F16 ALU/storage, 2D+3D storage textures + Texture3D sampling +
// automatic barriers, real 6-plane frustum culling with multi-frame
// DrawIndexedIndirect + DispatchIndirect, and native vertex/fragment graphics
// with VertexLayoutOf, Mat4f, nonzero base_vertex/first_instance, and FragCoord.w.
//
// How: uses ActiveAdapterKind so running `mk test --std=std.gpu` with
// MK_GPU_ADAPTER=d3d12, vulkan, or warp exercises all three backends.

// --- Helper: adapter/feature selection & strict LIFO leak assertion ---

FeaturesSuperset(have: &Features, want: &Features): bool {
    if want.texture_compression_bc && !have.texture_compression_bc { return false }
    if want.depth_clip_control && !have.depth_clip_control { return false }
    if want.float32_filterable && !have.float32_filterable { return false }
    if want.sampler_anisotropy && !have.sampler_anisotropy { return false }
    if want.ray_query && !have.ray_query { return false }
    if want.float32_inf_nan && !have.float32_inf_nan { return false }
    if want.shared_buffers && !have.shared_buffers { return false }
    if want.shader_f16 && !have.shader_f16 { return false }
    if want.storage_16bit && !have.storage_16bit { return false }
    if want.subgroup_basic && !have.subgroup_basic { return false }
    if want.subgroup_vote && !have.subgroup_vote { return false }
    if want.subgroup_arithmetic && !have.subgroup_arithmetic { return false }
    if want.subgroup_ballot && !have.subgroup_ballot { return false }
    if want.subgroup_shuffle && !have.subgroup_shuffle { return false }
    if want.subgroup_shuffle_relative && !have.subgroup_shuffle_relative { return false }
    if want.subgroup_clustered && !have.subgroup_clustered { return false }
    if want.subgroup_quad && !have.subgroup_quad { return false }
    return true
}

OpenNativeDevice(
    a: &Arena,
    heap: &Heap,
    io: Io,
    kind: str,
    want: Features,
): Error!?Device from heap {
    be := if kind.Eq(&"vulkan") { Backend.Vulkan } else { Backend.D3d12 }
    want_sw := kind.Eq(&"warp")
    ads := Adapters(a, io, be) else return none
    for i in 0..ads.Len() {
        ad := &ads[i]
        if be == Backend.D3d12 && ((ad.kind == AdapterKind.Software) != want_sw) {
            continue
        }
        if !FeaturesSuperset(&ad.features, &want) {
            continue
        }
        var o := DefaultDeviceOptions
        o.backend = be
        o.software = want_sw
        o.adapter = some(ad.id)
        o.features = want
        o.debug = if be == Backend.Vulkan { DebugMode.Validate } else { DebugMode.Strict }
        d := Open(heap, io, o) else {
            if be == Backend.Vulkan {
                o.debug = DebugMode.Off
                return some(try Open(heap, io, o))
            }
            return none
        }
        return some(d)
    }
    return none
}

// ============================================================================
// 1. Compute basics, shared CPU/GPU math, const-generic reductions (64 & 100)
// ============================================================================

struct ScaleUniform {
    scale: Vec4f
    bias: Vec4f
}

struct ScaleImm {
    gain: f32
    count: u32
}

gpu ApplyScaleBias(v: Vec4f, s: Vec4f, b: Vec4f, gain: f32): Vec4f {
    return (v * s + b) * gain
}

shader compute(64, 1, 1) NativeScaleBiasCs(
    gid: GlobalId,
    u: Uniform[0, 0, ScaleUniform],
    src: Storage[0, 1, Vec4f],
    dst: StorageMut[0, 2, Vec4f],
    imm: Immediate[ScaleImm],
) {
    i := gid.X()
    p := imm.Get()
    if i >= p.count {
        return
    }
    cfg := u.Get()
    dst[i] = ApplyScaleBias(src[i], cfg.scale, cfg.bias, p.gain)
}

shader compute(N, 1, 1) NativeReduceSumCs[const N: int](
    ctx: ComputeCtx,
    lid: LocalIndex,
    wg: WorkgroupId,
    scratch: mut Workgroup[[N]f32],
    src: Storage[0, 0, f32],
    out: StorageMut[0, 1, f32],
) {
    idx := wg.xyz.x * Trunc[u32](N) + lid.value
    v := if idx < src.Len() { src[idx] } else { 0.0 }
    total := WorkgroupReduceAddF32[N](ctx, mut scratch, lid.value, v)
    if lid.value == 0 {
        out[wg.xyz.x] = total
    }
}

test "native gpu: compute scale-bias CPU/GPU parity and const-generic reductions (64 & 100)" (sys: &System) {
    kind := ActiveAdapterKind(sys.arena, sys.io) else {
        _ = sys.Print("skip: no selected GPU adapter\n") else {}
        return
    }
    cs_scale := ShaderOf(NativeScaleBiasCs)
    cs_red64 := ShaderOf(NativeReduceSumCs[64])
    cs_red100 := ShaderOf(NativeReduceSumCs[100])

    // Exact minimal capability inference: none of these require advanced features.
    Assert(!cs_scale.uses_f16_arith && !cs_scale.uses_ray_query && cs_scale.subgroup_ops == 0)
    Assert(cs_scale.immediate_size == 8)
    Assert(cs_red64.workgroup_size[0] == 64 && cs_red64.workgroup_bytes == 256 && cs_red64.subgroup_ops == 0)
    Assert(cs_red100.workgroup_size[0] == 100 && cs_red100.workgroup_bytes == 400 && cs_red100.subgroup_ops == 0)

    var dev := (try OpenNativeDevice(sys.arena, sys.heap, sys.io, kind, NoFeatures)) else {
        _ = sys.Print("skip: no device with the required features and debug support\n") else {}
        return
    }
    defer AssertCleanLeaks(sys, dev)

    vis_cs := Visibility(vertex: false, fragment: false, compute: true)

    // --- Part A: ScaleBias ---
    bgl_sb := try dev.NewBindGroupLayoutFrom(&cs_scale, 0, vis_cs, "sb_bgl")
    defer bgl_sb.Close(mut dev)
    k_sb := try dev.NewKernel(sys.io, &cs_scale, &[&bgl_sb], "sb_k")
    defer k_sb.Close(mut dev)

    cfg := ScaleUniform(scale: V4(2.0, -3.0, 0.5, 4.0), bias: V4(1.0, 2.0, 3.0, -1.0))
    imm := ScaleImm(gain: 0.25, count: 128)
    var in_vecs: [128]Vec4f = [V4(0.0, 0.0, 0.0, 0.0); 128]
    for i in 0..128 {
        f := Cast[f32](i)
        in_vecs[i] = V4(f, f * 0.5, -f, 1.0 + f * 0.125)
    }
    var uu := NoBufferUsage
    uu.uniform = true
    uu.copy_dst = true
    u_buf := try dev.UploadTyped(&[cfg], uu, "sb_u")
    defer u_buf.Close(mut dev)

    var su := NoBufferUsage
    su.storage = true
    su.copy_src = true
    su.copy_dst = true
    src_buf := try dev.UploadTyped(in_vecs[..], su, "sb_src")
    defer src_buf.Close(mut dev)
    dst_buf := try dev.NewTypedBuffer[Vec4f](128, su, "sb_dst")
    defer dst_buf.Close(mut dev)

    bg_sb := try dev.NewBindGroup(&bgl_sb, &[
        BindEntry(binding: 0, bound: u_buf.Bound()),
        BindEntry(binding: 1, bound: src_buf.Bound()),
        BindEntry(binding: 2, bound: dst_buf.Bound()),
    ], "sb_bg")
    defer bg_sb.Close(mut dev)

    var no_dyn: [0]u32 = []
    {
        var enc := try dev.Encoder("sb_enc")
        onerr enc.Abandon()
        {
            var cp := enc.ComputePass("sb_pass")
            cp.SetKernel(&k_sb)
            cp.SetBindGroup(0, &bg_sb, &no_dyn)
            cp.SetImmediateTyped(&imm)
            cp.DispatchFor(&k_sb, 128, 1, 1)
            cp.End()
        }
        try enc.Submit()
    }
    var got_vecs: [128]Vec4f = [V4(0.0, 0.0, 0.0, 0.0); 128]
    try dev.ReadTyped(sys.io, &dst_buf, 0, mut got_vecs[..])
    for i in 0..128 {
        want := ApplyScaleBias(in_vecs[i], cfg.scale, cfg.bias, imm.gain)
        Assert(Abs(got_vecs[i].x - want.x) < 0.001)
        Assert(Abs(got_vecs[i].y - want.y) < 0.001)
        Assert(Abs(got_vecs[i].z - want.z) < 0.001)
        Assert(Abs(got_vecs[i].w - want.w) < 0.001)
    }

    // --- Part B: Const-generic reductions N=64 and non-power-of-two N=100 ---
    bgl_r := try dev.NewBindGroupLayoutFrom(&cs_red64, 0, vis_cs, "red_bgl")
    defer bgl_r.Close(mut dev)
    k_r64 := try dev.NewKernel(sys.io, &cs_red64, &[&bgl_r], "red64")
    defer k_r64.Close(mut dev)
    k_r100 := try dev.NewKernel(sys.io, &cs_red100, &[&bgl_r], "red100")
    defer k_r100.Close(mut dev)

    var vals: [200]f32 = [0.0; 200]
    for i in 0..200 {
        vals[i] = Cast[f32](i + 1)
    }
    v_buf := try dev.UploadTyped(vals[..], su, "red_in")
    defer v_buf.Close(mut dev)
    o_buf := try dev.NewTypedBuffer[f32](4, su, "red_out")
    defer o_buf.Close(mut dev)
    bg_r := try dev.NewBindGroup(&bgl_r, &[
        BindEntry(binding: 0, bound: v_buf.Bound()),
        BindEntry(binding: 1, bound: o_buf.Bound()),
    ], "red_bg")
    defer bg_r.Close(mut dev)

    // N=64: 2 groups sum [1..64] = 2080 and [65..128] = 6176.
    {
        var enc := try dev.Encoder("red64_enc")
        onerr enc.Abandon()
        {
            var cp := enc.ComputePass("red64")
            cp.SetKernel(&k_r64)
            cp.SetBindGroup(0, &bg_r, &no_dyn)
            cp.Dispatch(2, 1, 1)
            cp.End()
        }
        try enc.Submit()
    }
    var out64: [2]f32 = [0.0; 2]
    try dev.ReadTyped(sys.io, &o_buf, 0, mut out64[..])
    Assert(Abs(out64[0] - 2080.0) < 0.01)
    Assert(Abs(out64[1] - 6176.0) < 0.01)

    // Non-power-of-two N=100: 2 groups sum [1..100] = 5050 and [101..200] = 15050.
    {
        var enc := try dev.Encoder("red100_enc")
        onerr enc.Abandon()
        {
            var cp := enc.ComputePass("red100")
            cp.SetKernel(&k_r100)
            cp.SetBindGroup(0, &bg_r, &no_dyn)
            cp.Dispatch(2, 1, 1)
            cp.End()
        }
        try enc.Submit()
    }
    var out100: [2]f32 = [0.0; 2]
    try dev.ReadTyped(sys.io, &o_buf, 0, mut out100[..])
    Assert(Abs(out100[0] - 5050.0) < 0.01)
    Assert(Abs(out100[1] - 15050.0) < 0.01)
}

// ============================================================================
// 2. Portable multi-stage wave reduction (arbitrary wave width & partial waves)
// ============================================================================

shader compute(N, 1, 1) NativeWaveReduceF32Cs[const N: int, const MaxW: int](
    ctx: ComputeCtx,
    wave: WaveCtx,
    lid: LocalIndex,
    partials: mut Workgroup[[MaxW]f32],
    src: Storage[0, 0, f32],
    out: StorageMut[0, 1, f32],
) {
    v := if lid.value < src.Len() { src[lid.value] } else { 0.0 }
    total := WaveReduceAddF32[MaxW](ctx, wave, mut partials, lid.value, v)
    if lid.value == 0 {
        out[0] = total
        out[1] = Cast[f32](wave.Size())
        out[2] = Cast[f32](wave.NumSubgroups())
    }
}

shader compute(100, 1, 1) NativeWaveReduceNPOTU32Cs(
    ctx: ComputeCtx,
    wave: WaveCtx,
    lid: LocalIndex,
    partials: mut Workgroup[[4]u32],
    src: Storage[0, 0, u32],
    out: StorageMut[0, 1, u32],
) {
    v := if lid.value < src.Len() { src[lid.value] } else { 0 }
    total := WaveReduceAddU32[4](ctx, wave, mut partials, lid.value, v)
    if lid.value == 0 {
        out[0] = total
    }
}

test "native gpu: portable multi-stage wave reduction (256/batched & non-power-of-two 100)" (sys: &System) {
    kind := ActiveAdapterKind(sys.arena, sys.io) else {
        _ = sys.Print("skip: no selected GPU adapter\n") else {}
        return
    }
    // MaxW = 4 on 256 threads intentionally forces multi-batch reduction on EVERY
    // GPU with wave width <= 32 (8 waves -> 2 batches on 32-lane, 32 waves -> 8 batches on 8-lane)!
    cs_w256 := ShaderOf(NativeWaveReduceF32Cs[256, 4])
    cs_w100 := ShaderOf(NativeWaveReduceNPOTU32Cs)

    req := cs_w256.RequiredFeatures().Merge(cs_w100.RequiredFeatures())
    Assert(req.subgroup_basic && req.subgroup_arithmetic)
    Assert(!req.subgroup_shuffle && !req.subgroup_quad && !req.shader_f16)

    var dev := (try OpenNativeDevice(sys.arena, sys.heap, sys.io, kind, req)) else {
        _ = sys.Print("skip: no device with the required features and debug support\n") else {}
        return
    }
    defer AssertCleanLeaks(sys, dev)

    vis_cs := Visibility(vertex: false, fragment: false, compute: true)
    var su := NoBufferUsage
    su.storage = true
    su.copy_src = true
    su.copy_dst = true

    // 256 f32s = 1..256 -> sum = 256*257/2 = 32896
    bgl_f := try dev.NewBindGroupLayoutFrom(&cs_w256, 0, vis_cs, "w256_bgl")
    defer bgl_f.Close(mut dev)
    k_f := try dev.NewKernel(sys.io, &cs_w256, &[&bgl_f], "w256_k")
    defer k_f.Close(mut dev)

    var f_in: [256]f32 = [0.0; 256]
    for i in 0..256 {
        f_in[i] = Cast[f32](i + 1)
    }
    bf_in := try dev.UploadTyped(f_in[..], su, "w256_in")
    defer bf_in.Close(mut dev)
    bf_out := try dev.NewTypedBuffer[f32](4, su, "w256_out")
    defer bf_out.Close(mut dev)
    bg_f := try dev.NewBindGroup(&bgl_f, &[
        BindEntry(binding: 0, bound: bf_in.Bound()),
        BindEntry(binding: 1, bound: bf_out.Bound()),
    ], "w256_bg")
    defer bg_f.Close(mut dev)

    var no_dyn: [0]u32 = []
    {
        var enc := try dev.Encoder("w256_enc")
        onerr enc.Abandon()
        {
            var cp := enc.ComputePass("w256")
            cp.SetKernel(&k_f)
            cp.SetBindGroup(0, &bg_f, &no_dyn)
            cp.Dispatch(1, 1, 1)
            cp.End()
        }
        try enc.Submit()
    }
    var got_f: [4]f32 = [0.0; 4]
    try dev.ReadTyped(sys.io, &bf_out, 0, mut got_f[..])
    Assert(Abs(got_f[0] - 32896.0) < 0.5)
    Assert(got_f[1] >= 4.0)
    Assert(got_f[2] >= 1.0)

    // Non-power-of-two 100 u32s = 1..100 -> sum = 5050
    bgl_u := try dev.NewBindGroupLayoutFrom(&cs_w100, 0, vis_cs, "w100_bgl")
    defer bgl_u.Close(mut dev)
    k_u := try dev.NewKernel(sys.io, &cs_w100, &[&bgl_u], "w100_k")
    defer k_u.Close(mut dev)

    var u_in: [100]u32 = [0; 100]
    for i in 0..100 {
        u_in[i] = Trunc[u32](i + 1)
    }
    bu_in := try dev.UploadTyped(u_in[..], su, "w100_in")
    defer bu_in.Close(mut dev)
    bu_out := try dev.NewTypedBuffer[u32](4, su, "w100_out")
    defer bu_out.Close(mut dev)
    bg_u := try dev.NewBindGroup(&bgl_u, &[
        BindEntry(binding: 0, bound: bu_in.Bound()),
        BindEntry(binding: 1, bound: bu_out.Bound()),
    ], "w100_bg")
    defer bg_u.Close(mut dev)

    {
        var enc := try dev.Encoder("w100_enc")
        onerr enc.Abandon()
        {
            var cp := enc.ComputePass("w100")
            cp.SetKernel(&k_u)
            cp.SetBindGroup(0, &bg_u, &no_dyn)
            cp.Dispatch(1, 1, 1)
            cp.End()
        }
        try enc.Submit()
    }
    var got_u: [4]u32 = [0; 4]
    try dev.ReadTyped(sys.io, &bu_out, 0, mut got_u[..])
    Assert(got_u[0] == 5050)
}

// ============================================================================
// 3. Native F16 arithmetic & 16-bit storage
// ============================================================================

shader compute(64, 1, 1) NativeF16Cs(
    gid: GlobalId,
    src: Storage[0, 0, Vec4h],
    dst: StorageMut[0, 1, Vec4h],
) {
    i := gid.X()
    if i >= src.Len() {
        return
    }
    v := src[i]
    half := F16.FromF32(0.5)
    one := F16.FromF32(1.0)
    dst[i] = v.MulScalar(half).Add(V4h(one, one, one, one))
}

test "native gpu: native F16 arithmetic and 16-bit storage buffers" (sys: &System) {
    kind := ActiveAdapterKind(sys.arena, sys.io) else {
        _ = sys.Print("skip: no selected GPU adapter\n") else {}
        return
    }
    cs := ShaderOf(NativeF16Cs)
    Assert(cs.uses_f16_arith && cs.uses_f16_storage && !cs.uses_f16_uniform)
    req := cs.RequiredFeatures()
    Assert(req.shader_f16 && req.storage_16bit)

    var dev := (try OpenNativeDevice(sys.arena, sys.heap, sys.io, kind, req)) else {
        _ = sys.Print("skip: no device with the required features and debug support\n") else {}
        return
    }
    defer AssertCleanLeaks(sys, dev)

    vis_cs := Visibility(vertex: false, fragment: false, compute: true)
    bgl := try dev.NewBindGroupLayoutFrom(&cs, 0, vis_cs, "f16_bgl")
    defer bgl.Close(mut dev)
    k := try dev.NewKernel(sys.io, &cs, &[&bgl], "f16_k")
    defer k.Close(mut dev)

    z16 := F16.FromF32(0.0)
    var xs: [64]Vec4h = [V4h(z16, z16, z16, z16); 64]
    for i in 0..64 {
        f := Cast[f32](i)
        xs[i] = V4(f, f * 2.0, -f, 4.0).ToF16()
    }
    var su := NoBufferUsage
    su.storage = true
    su.copy_src = true
    su.copy_dst = true
    b_in := try dev.UploadTyped(xs[..], su, "f16_in")
    defer b_in.Close(mut dev)
    b_out := try dev.NewTypedBuffer[Vec4h](64, su, "f16_out")
    defer b_out.Close(mut dev)
    bg := try dev.NewBindGroup(&bgl, &[
        BindEntry(binding: 0, bound: b_in.Bound()),
        BindEntry(binding: 1, bound: b_out.Bound()),
    ], "f16_bg")
    defer bg.Close(mut dev)

    var no_dyn: [0]u32 = []
    {
        var enc := try dev.Encoder("f16_enc")
        onerr enc.Abandon()
        {
            var cp := enc.ComputePass("f16")
            cp.SetKernel(&k)
            cp.SetBindGroup(0, &bg, &no_dyn)
            cp.Dispatch(1, 1, 1)
            cp.End()
        }
        try enc.Submit()
    }
    var got: [64]Vec4h = [V4h(z16, z16, z16, z16); 64]
    try dev.ReadTyped(sys.io, &b_out, 0, mut got[..])
    for i in 0..64 {
        fv := got[i].ToF32()
        f := Cast[f32](i)
        Assert(Abs(fv.x - (f * 0.5 + 1.0)) < 0.05)
        Assert(Abs(fv.y - (f + 1.0)) < 0.05)
        Assert(Abs(fv.z - (-f * 0.5 + 1.0)) < 0.05)
        Assert(Abs(fv.w - 3.0) < 0.05)
    }
}

// ============================================================================
// 4. 2D & 3D Storage Textures + Texture3D Sampling + Automatic Barriers
// ============================================================================

shader compute(8, 8, 1) NativeWriteTex2D3DCs(
    gid: GlobalId,
    img2d: StorageTex2DMut[0, 0, FmtRgba8Unorm],
    img3d: StorageTex3DMut[0, 1, FmtRgba16Float],
) {
    x := Cast[i32](gid.X())
    y := Cast[i32](gid.Y())
    if x < 8 && y < 8 {
        r := Cast[f32](x) / 7.0
        g := Cast[f32](y) / 7.0
        img2d.Store(V2i(x, y), V4(r, g, 0.5, 1.0))
        for z in 0..4 {
            zi := Cast[i32](z)
            b := Cast[f32](zi) / 3.0
            img3d.Store(V3i(x, y, zi), V4(r, g, b, 1.0))
        }
    }
}

shader compute(8, 8, 1) NativeReadTex2D3DCs(
    gid: GlobalId,
    img2d: StorageTex2D[0, 0, FmtRgba8Unorm],
    tex3d: Texture3D[0, 1, f32],
    smp: SamplerBind[0, 2],
    out: StorageMut[0, 3, Vec4f],
) {
    x := gid.X()
    y := gid.Y()
    if x >= 8 || y >= 8 {
        return
    }
    c2 := img2d.Load(V2i(Cast[i32](x), Cast[i32](y)))
    uvw := V3((Cast[f32](x) + 0.5) / 8.0, (Cast[f32](y) + 0.5) / 8.0, 2.5 / 4.0)
    c3 := tex3d.SampleLevel(smp, uvw, 0.0)
    // Pack combined result: (c2.r, c2.g, c3.b, c3.a)
    out[y * 8 + x] = V4(c2.x, c2.y, c3.z, c3.w)
}

test "native gpu: 2D and 3D storage textures, Texture3D sampling, and automatic barriers" (sys: &System) {
    kind := ActiveAdapterKind(sys.arena, sys.io) else {
        _ = sys.Print("skip: no selected GPU adapter\n") else {}
        return
    }
    cs_wr := ShaderOf(NativeWriteTex2D3DCs)
    cs_rd := ShaderOf(NativeReadTex2D3DCs)
    Assert(cs_wr.uses_storage_texture && cs_wr.uses_texture_3d)
    Assert(cs_rd.uses_storage_texture && cs_rd.uses_texture_3d)

    var dev := (try OpenNativeDevice(sys.arena, sys.heap, sys.io, kind, NoFeatures)) else {
        _ = sys.Print("skip: no device with the required features and debug support\n") else {}
        return
    }
    defer AssertCleanLeaks(sys, dev)

    vis_cs := Visibility(vertex: false, fragment: false, compute: true)
    bgl_wr := try dev.NewBindGroupLayoutFrom(&cs_wr, 0, vis_cs, "stex_wr_bgl")
    defer bgl_wr.Close(mut dev)
    k_wr := try dev.NewKernel(sys.io, &cs_wr, &[&bgl_wr], "stex_wr_k")
    defer k_wr.Close(mut dev)

    bgl_rd := try dev.NewBindGroupLayoutFrom(&cs_rd, 0, vis_cs, "stex_rd_bgl")
    defer bgl_rd.Close(mut dev)
    k_rd := try dev.NewKernel(sys.io, &cs_rd, &[&bgl_rd], "stex_rd_k")
    defer k_rd.Close(mut dev)

    var td2 := DefaultTextureDesc
    td2.width = 8
    td2.height = 8
    td2.format = TextureFormat.Rgba8Unorm
    td2.usage.storage = true
    td2.usage.sampled = true
    tex2 := try dev.NewTexture(td2)
    defer tex2.Close(mut dev)
    v2 := try dev.NewView(&tex2, DefaultViewDesc)
    defer v2.Close(mut dev)

    var td3 := DefaultTextureDesc
    td3.width = 8
    td3.height = 8
    td3.depth = 4
    td3.format = TextureFormat.Rgba16Float
    td3.usage.storage = true
    td3.usage.sampled = true
    tex3 := try dev.NewTexture(td3)
    defer tex3.Close(mut dev)
    var vd3 := DefaultViewDesc
    vd3.dimension = some(ViewDimension.D3)
    v3 := try dev.NewView(&tex3, vd3)
    defer v3.Close(mut dev)

    var sdesc := DefaultSamplerDesc
    sdesc.min = Filter.Nearest
    sdesc.mag = Filter.Nearest
    sdesc.mip = Filter.Nearest
    smp := try dev.NewSampler(sdesc)
    defer smp.Close(mut dev)

    var su := NoBufferUsage
    su.storage = true
    su.copy_src = true
    out_buf := try dev.NewTypedBuffer[Vec4f](64, su, "stex_out")
    defer out_buf.Close(mut dev)

    bg_wr := try dev.NewBindGroup(&bgl_wr, &[
        BindEntry(binding: 0, bound: Bound.View(v: &v2)),
        BindEntry(binding: 1, bound: Bound.View(v: &v3)),
    ], "stex_wr_bg")
    defer bg_wr.Close(mut dev)

    bg_rd := try dev.NewBindGroup(&bgl_rd, &[
        BindEntry(binding: 0, bound: Bound.View(v: &v2)),
        BindEntry(binding: 1, bound: Bound.View(v: &v3)),
        BindEntry(binding: 2, bound: Bound.Sampler(s: &smp)),
        BindEntry(binding: 3, bound: out_buf.Bound()),
    ], "stex_rd_bg")
    defer bg_rd.Close(mut dev)

    var no_dyn: [0]u32 = []
    // Both compute passes in ONE submission — tests automatic UAV -> RO/SRV texture barriers!
    {
        var enc := try dev.Encoder("stex_enc")
        onerr enc.Abandon()
        {
            var cp1 := enc.ComputePass("write_stex")
            cp1.SetKernel(&k_wr)
            cp1.SetBindGroup(0, &bg_wr, &no_dyn)
            cp1.Dispatch(1, 1, 1)
            cp1.End()
        }
        {
            var cp2 := enc.ComputePass("read_stex")
            cp2.SetKernel(&k_rd)
            cp2.SetBindGroup(0, &bg_rd, &no_dyn)
            cp2.Dispatch(1, 1, 1)
            cp2.End()
        }
        try enc.Submit()
    }
    var got: [64]Vec4f = [V4(0.0, 0.0, 0.0, 0.0); 64]
    try dev.ReadTyped(sys.io, &out_buf, 0, mut got[..])
    for y in 0..8 {
        for x in 0..8 {
            px := got[y * 8 + x]
            want_r := Cast[f32](x) / 7.0
            want_g := Cast[f32](y) / 7.0
            want_b: f32 = 2.0 / 3.0
            Assert(Abs(px.x - want_r) < 0.02)
            Assert(Abs(px.y - want_g) < 0.02)
            Assert(Abs(px.z - want_b) < 0.02)
            Assert(Abs(px.w - 1.0) < 0.02)
        }
    }
}

// ============================================================================
// 5. Real 6-Plane Frustum Culling + DrawIndexedIndirect + DispatchIndirect
//    across 4 consecutive frames (capacity clamping, counter reset, barriers)
// ============================================================================

struct FrustumPlanes {
    planes: [6]Vec4f
}

struct SphereBound {
    center: Vec3f
    radius: f32
}

struct VisibleRec {
    obj_id: u32
    scale: f32
}

struct CullImm {
    obj_count: u32
    index_count: u32
}

gpu SphereInFrustum(p: FrustumPlanes, s: SphereBound): bool {
    for k in 0..6 {
        pl := p.planes[k]
        dist := pl.Xyz().Dot(s.center) + pl.w
        if dist < -s.radius {
            return false
        }
    }
    return true
}

shader compute(64, 1, 1) NativeFrustumCullCs(
    gid: GlobalId,
    frustum: Uniform[0, 0, FrustumPlanes],
    objs: Storage[0, 1, SphereBound],
    counter: StorageMut[0, 2, u32],
    visible: StorageMut[0, 3, VisibleRec],
    imm: Immediate[CullImm],
) {
    i := gid.X()
    p := imm.Get()
    if i >= p.obj_count || i >= objs.Len() {
        return
    }
    if SphereInFrustum(frustum.Get(), objs[i]) {
        slot := counter.AtomicAdd(0, 1)
        if slot < visible.Len() {
            visible[slot] = VisibleRec(obj_id: i, scale: 1.0)
        }
    }
}

shader compute(1, 1, 1) NativeFinalizeIndirectCs(
    counter: Storage[0, 0, u32],
    draw_args: StorageMut[0, 1, DrawIndexedIndirectArgs],
    disp_args: StorageMut[0, 2, DispatchIndirectArgs],
    visible_cap: Immediate[CullImm],
) {
    p := visible_cap.Get()
    // Clamp instance_count to append buffer capacity!
    raw := counter[0]
    n := MinU32(raw, p.obj_count)
    draw_args[0] = DrawIndexedIndirectArgs(
        index_count: p.index_count,
        instance_count: n,
        first_index: 0,
        base_vertex: 0,
        first_instance: 0,
    )
    groups := (n + 63) / 64
    disp_args[0] = DispatchIndirectArgs(x: groups, y: 1, z: 1)
}

shader compute(64, 1, 1) NativePostVisibleCs(
    gid: GlobalId,
    visible: StorageMut[0, 0, VisibleRec],
    draw_args: Storage[0, 1, DrawIndexedIndirectArgs],
) {
    i := gid.X()
    n := draw_args[0].instance_count
    if i >= n {
        return
    }
    var r := visible[i]
    r.scale = 2.0
    visible[i] = r
}

shader vertex NativeIndirectVs(
    vid: VertexId,
    iid: InstanceId,
    visible: Storage[0, 0, VisibleRec],
): VertexOut[Flat[u32]] {
    // Full-screen triangle for each surviving instance.
    p := if vid.value == 0 {
        V4(-1.0, -1.0, 0.0, 1.0)
    } else if vid.value == 1 {
        V4(3.0, -1.0, 0.0, 1.0)
    } else {
        V4(-1.0, 3.0, 0.0, 1.0)
    }
    rec := visible[iid.value]
    return VertexOut[Flat[u32]](pos: p, out: Flat[u32](val: rec.obj_id + 1))
}

shader fragment NativeIndirectPs(id: Flat[u32]): Vec4f {
    // Encode survival indicator in red channel.
    r := if id.val > 0 { 1.0 } else { 0.0 }
    return V4(r, 0.5, 0.25, 1.0)
}

MakeBoxFrustum(xmin: f32, xmax: f32, ymin: f32, ymax: f32, zmin: f32, zmax: f32): FrustumPlanes {
    // 6 inward-pointing planes: dot(n, p) + d >= 0 inside box.
    return FrustumPlanes(planes: [
        V4(1.0, 0.0, 0.0, -xmin),
        V4(-1.0, 0.0, 0.0, xmax),
        V4(0.0, 1.0, 0.0, -ymin),
        V4(0.0, -1.0, 0.0, ymax),
        V4(0.0, 0.0, 1.0, -zmin),
        V4(0.0, 0.0, -1.0, zmax),
    ])
}

test "native gpu: 6-plane frustum cull, DrawIndexedIndirect, DispatchIndirect across 4 frames" (sys: &System) {
    kind := ActiveAdapterKind(sys.arena, sys.io) else {
        _ = sys.Print("skip: no selected GPU adapter\n") else {}
        return
    }
    cs_cull := ShaderOf(NativeFrustumCullCs)
    cs_fin := ShaderOf(NativeFinalizeIndirectCs)
    cs_post := ShaderOf(NativePostVisibleCs)
    vs_ind := ShaderOf(NativeIndirectVs)
    ps_ind := ShaderOf(NativeIndirectPs)

    var dev := (try OpenNativeDevice(sys.arena, sys.heap, sys.io, kind, NoFeatures)) else {
        _ = sys.Print("skip: no device with the required features and debug support\n") else {}
        return
    }
    defer AssertCleanLeaks(sys, dev)

    vis_cs := Visibility(vertex: false, fragment: false, compute: true)
    vis_vs := Visibility(vertex: true, fragment: false, compute: false)

    bgl_cull := try dev.NewBindGroupLayoutFrom(&cs_cull, 0, vis_cs, "cull_bgl")
    defer bgl_cull.Close(mut dev)
    k_cull := try dev.NewKernel(sys.io, &cs_cull, &[&bgl_cull], "cull_k")
    defer k_cull.Close(mut dev)

    bgl_fin := try dev.NewBindGroupLayoutFrom(&cs_fin, 0, vis_cs, "fin_bgl")
    defer bgl_fin.Close(mut dev)
    k_fin := try dev.NewKernel(sys.io, &cs_fin, &[&bgl_fin], "fin_k")
    defer k_fin.Close(mut dev)

    bgl_post := try dev.NewBindGroupLayoutFrom(&cs_post, 0, vis_cs, "post_bgl")
    defer bgl_post.Close(mut dev)
    k_post := try dev.NewKernel(sys.io, &cs_post, &[&bgl_post], "post_k")
    defer k_post.Close(mut dev)

    bgl_vs := try dev.NewBindGroupLayoutFrom(&vs_ind, 0, vis_vs, "ind_vs_bgl")
    defer bgl_vs.Close(mut dev)
    pl_gfx := try dev.NewPipelineLayout(&[&bgl_vs], 0, "ind_pl")
    defer pl_gfx.Close(mut dev)
    sh_vs := try dev.NewShaderFrom(&vs_ind, "ind_vs")
    defer sh_vs.Close(mut dev)
    sh_ps := try dev.NewShaderFrom(&ps_ind, "ind_ps")
    defer sh_ps.Close(mut dev)
    ind_tgts := [ColorOf(TextureFormat.Rgba8Unorm)]
    var rpd := DefaultRenderPipeline
    rpd.targets = &ind_tgts
    rpd.label = "ind_rp"
    rp_pipe := try dev.NewRenderPipeline(sys.io, &pl_gfx, &sh_vs, some(&sh_ps), rpd)
    defer rp_pipe.Close(mut dev)

    // 10 spheres placed at x = 0, 2, 4, ..., 18, radius 0.5.
    var spheres: [10]SphereBound = [SphereBound(center: V3(0.0, 0.0, 0.0), radius: 0.5); 10]
    for i in 0..10 {
        spheres[i] = SphereBound(center: V3(Cast[f32](i) * 2.0, 0.0, 0.0), radius: 0.5)
    }

    var uu := NoBufferUsage
    uu.uniform = true
    uu.copy_dst = true
    b_frustum := try dev.NewTypedBuffer[FrustumPlanes](1, uu, "frustum")
    defer b_frustum.Close(mut dev)

    var su := NoBufferUsage
    su.storage = true
    su.copy_src = true
    su.copy_dst = true
    b_objs := try dev.UploadTyped(spheres[..], su, "objs")
    defer b_objs.Close(mut dev)
    b_cnt := try dev.NewTypedBuffer[u32](1, su, "cnt")
    defer b_cnt.Close(mut dev)
    // Intentionally size visible buffer to 4 elements to test capacity clamping!
    b_vis := try dev.NewTypedBuffer[VisibleRec](4, su, "vis")
    defer b_vis.Close(mut dev)

    var iu := NoBufferUsage
    iu.storage = true
    iu.indirect = true
    iu.copy_src = true
    iu.copy_dst = true
    b_draw := try dev.NewTypedBuffer[DrawIndexedIndirectArgs](1, iu, "draw_args")
    defer b_draw.Close(mut dev)
    b_disp := try dev.NewTypedBuffer[DispatchIndirectArgs](1, iu, "disp_args")
    defer b_disp.Close(mut dev)

    var idx_u := NoBufferUsage
    idx_u.index = true
    idx_u.copy_dst = true
    tri_idx: [3]u32 = [0, 1, 2]
    b_idx := try dev.UploadTyped(&tri_idx, idx_u, "idx_buf")
    defer b_idx.Close(mut dev)

    var td := DefaultTextureDesc
    td.width = 4
    td.height = 4
    td.format = TextureFormat.Rgba8Unorm
    td.usage.render_target = true
    td.usage.copy_src = true
    rt := try dev.NewTexture(td)
    defer rt.Close(mut dev)
    rt_v := try dev.NewView(&rt, DefaultViewDesc)
    defer rt_v.Close(mut dev)

    bg_cull := try dev.NewBindGroup(&bgl_cull, &[
        BindEntry(binding: 0, bound: b_frustum.Bound()),
        BindEntry(binding: 1, bound: b_objs.Bound()),
        BindEntry(binding: 2, bound: b_cnt.Bound()),
        BindEntry(binding: 3, bound: b_vis.Bound()),
    ], "bg_cull")
    defer bg_cull.Close(mut dev)
    bg_fin := try dev.NewBindGroup(&bgl_fin, &[
        BindEntry(binding: 0, bound: b_cnt.Bound()),
        BindEntry(binding: 1, bound: b_draw.Bound()),
        BindEntry(binding: 2, bound: b_disp.Bound()),
    ], "bg_fin")
    defer bg_fin.Close(mut dev)
    bg_post := try dev.NewBindGroup(&bgl_post, &[
        BindEntry(binding: 0, bound: b_vis.Bound()),
        BindEntry(binding: 1, bound: b_draw.Bound()),
    ], "bg_post")
    defer bg_post.Close(mut dev)
    bg_vs := try dev.NewBindGroup(&bgl_vs, &[
        BindEntry(binding: 0, bound: b_vis.Bound()),
    ], "bg_vs")
    defer bg_vs.Close(mut dev)

    // 4 frames:
    // Frame 0: x in [-1, 5]   -> spheres 0,1,2 survive (count=3, clamped=3, drawn=red)
    // Frame 1: x in [-1, 15]  -> spheres 0..7 survive (count=8, clamped to cap 4!, drawn=red)
    // Frame 2: x in [50, 60]  -> 0 spheres survive (count=0, clamped=0, drawn=clear blue)
    // Frame 3: x in [15, 20]  -> spheres 8,9 survive (count=2, clamped=2, drawn=red)
    frustums := [
        MakeBoxFrustum(-1.0, 5.0, -2.0, 2.0, -2.0, 2.0),
        MakeBoxFrustum(-1.0, 15.0, -2.0, 2.0, -2.0, 2.0),
        MakeBoxFrustum(50.0, 60.0, -2.0, 2.0, -2.0, 2.0),
        MakeBoxFrustum(15.0, 20.0, -2.0, 2.0, -2.0, 2.0),
    ]
    want_raw: [4]u32 = [3, 8, 0, 2]
    want_clamped: [4]u32 = [3, 4, 0, 2]
    var no_dyn: [0]u32 = []
    zero_u32: [1]u32 = [0]

    for frame in 0..4 {
        try dev.WriteTyped(&b_frustum, 0, &[frustums[frame]])
        // Reset counter to 0 at the start of every frame!
        try dev.WriteTyped(&b_cnt, 0, &zero_u32)

        var enc := try dev.Encoder("ind_frame")
        onerr enc.Abandon()
        // Pass 1: 6-plane frustum cull -> writes counter & visible
        {
            var cp := enc.ComputePass("cull")
            cp.SetKernel(&k_cull)
            cp.SetBindGroup(0, &bg_cull, &no_dyn)
            c_imm := CullImm(obj_count: 10, index_count: 3)
            cp.SetImmediateTyped(&c_imm)
            cp.DispatchFor(&k_cull, 10, 1, 1)
            cp.End()
        }
        // Pass 2: finalize indirect draw + dispatch args (automatic compute->compute barrier)
        {
            var cp := enc.ComputePass("finalize")
            cp.SetKernel(&k_fin)
            cp.SetBindGroup(0, &bg_fin, &no_dyn)
            f_imm := CullImm(obj_count: 4, index_count: 3)
            cp.SetImmediateTyped(&f_imm)
            cp.Dispatch(1, 1, 1)
            cp.End()
        }
        // Pass 3: DispatchIndirect (automatic compute->indirect + compute->compute barriers!)
        {
            var cp := enc.ComputePass("post")
            cp.SetKernel(&k_post)
            cp.SetBindGroup(0, &bg_post, &no_dyn)
            cp.DispatchIndirect(b_disp.Buffer(), 0)
            cp.End()
        }
        // Pass 4: DrawIndexedIndirect (automatic compute->indirect + compute->vertex barriers!)
        {
            cols := [ColorAttachment(
                target: &rt_v,
                resolve: none,
                load: Load.Clear(r: 0.0, g: 0.0, b: 1.0, a: 1.0),
                store: Store.Store,
            )]
            var rp := enc.RenderPass(&PassDesc(colors: &cols, depth: none, label: "ind_draw"))
            rp.SetPipeline(&rp_pipe)
            rp.SetBindGroup(0, &bg_vs, &no_dyn)
            rp.SetIndexBuffer(b_idx.Buffer(), IndexFormat.Uint32, 0)
            rp.DrawIndexedIndirect(b_draw.Buffer(), 0)
            rp.End()
        }
        try enc.Submit()

        var got_cnt: [1]u32 = [0]
        try dev.ReadTyped(sys.io, &b_cnt, 0, mut got_cnt[..])
        Assert(got_cnt[0] == want_raw[frame])

        var got_draw: [1]DrawIndexedIndirectArgs = [DrawIndexedIndirectArgs(
            index_count: 0,
            instance_count: 0,
            first_index: 0,
            base_vertex: 0,
            first_instance: 0,
        )]
        try dev.ReadTyped(sys.io, &b_draw, 0, mut got_draw[..])
        Assert(got_draw[0].instance_count == want_clamped[frame])

        if want_clamped[frame] > 0 {
            var got_vis: [4]VisibleRec = [VisibleRec(obj_id: 0, scale: 0.0); 4]
            try dev.ReadTyped(sys.io, &b_vis, 0, mut got_vis[..])
            for vi in 0..int(want_clamped[frame]) {
                // Verify DispatchIndirect ran and updated scale to 2.0!
                Assert(Abs(got_vis[vi].scale - 2.0) < 0.01)
            }
        }

        px := try dev.ReadTexture(
            sys.arena,
            sys.io,
            TextureRegion(texture: &rt, mip: 0, layer: 0, x: 0, y: 0, aspect: Aspect.All),
            Extent(width: 4, height: 4, layers: 1),
        )
        if want_clamped[frame] > 0 {
            Assert(px[0] > 200 && px[2] < 100)
        } else {
            // 0 instances drawn -> clear blue (0, 0, 255, 255)
            Assert(px[0] == 0 && px[2] > 200)
        }
    }
}

// ============================================================================
// 6. Native Graphics: VertexLayoutOf, Mat4f, nonzero base_vertex/first_instance,
//    FragCoord.w parity across Vulkan & D3D12
// ============================================================================

struct NativePosVert {
    pos: Attr[0, Vec3f]
    col: Attr[1, Vec4f]
}

struct NativeGfxVary {
    col: Vec4f
    ids: Flat[Vec2u]
}

shader vertex NativeGfxVs(
    v: Vertex[0, NativePosVert],
    vid: VertexId,
    iid: InstanceId,
    mvp: Immediate[Mat4f],
): VertexOut[NativeGfxVary] {
    p := mvp.Get().MulVec(Vec4f.FromV3(v.val.pos.val, 1.0))
    return VertexOut[NativeGfxVary](
        pos: p,
        out: NativeGfxVary(
            col: v.val.col.val,
            ids: Flat[Vec2u](val: V2u(vid.value, iid.value)),
        ),
    )
}

shader fragment NativeGfxPs(vary: NativeGfxVary, fc: FragCoord): Vec4f {
    // Encode (vid==0 && iid==0, clip_w / 4.0, col.b, 1.0).
    // Both Vulkan (1/w reciprocated) and D3D12 deliver clip_w == 2.0 -> 0.5!
    id_ok := if vary.ids.val.x < 4 && vary.ids.val.y == 0 { 1.0 } else { 0.0 }
    return V4(id_ok, Saturate(fc.xyzw.w / 4.0), vary.col.z, 1.0)
}

test "native gpu: VertexLayoutOf, Mat4f, base_vertex/first_instance zeroing, FragCoord.w parity" (sys: &System) {
    kind := ActiveAdapterKind(sys.arena, sys.io) else {
        _ = sys.Print("skip: no selected GPU adapter\n") else {}
        return
    }
    vs := ShaderOf(NativeGfxVs)
    ps := ShaderOf(NativeGfxPs)
    Assert(vs.uses_draw_parameters)
    Assert(vs.vertex_inputs.Len() == 2)
    Assert(vs.immediate_size == 64)

    var dev := (try OpenNativeDevice(sys.arena, sys.heap, sys.io, kind, NoFeatures)) else {
        _ = sys.Print("skip: no device with the required features and debug support\n") else {}
        return
    }
    defer AssertCleanLeaks(sys, dev)

    vlay := [VertexLayoutOf[NativePosVert](StepMode.Vertex)]
    var empty_bgls: [0]&BindGroupLayout = []
    pl := try dev.NewPipelineLayout(&empty_bgls, 64, "ngfx_pl")
    defer pl.Close(mut dev)
    sh_v := try dev.NewShaderFrom(&vs, "ngfx_v")
    defer sh_v.Close(mut dev)
    sh_p := try dev.NewShaderFrom(&ps, "ngfx_p")
    defer sh_p.Close(mut dev)

    ngfx_tgts := [ColorOf(TextureFormat.Rgba8Unorm)]
    var rpd := DefaultRenderPipeline
    rpd.vertex_layouts = &vlay
    rpd.targets = &ngfx_tgts
    rpd.label = "ngfx_rp"
    pipe := try dev.NewRenderPipeline(sys.io, &pl, &sh_v, some(&sh_p), rpd)
    defer pipe.Close(mut dev)

    // 5 vertices: first 2 are dummy padding so base_vertex=2 selects vertices 2..4!
    dummy := NativePosVert(
        pos: Attr[0, Vec3f](val: V3(0.0, 0.0, 0.0)),
        col: Attr[1, Vec4f](val: V4(0.0, 0.0, 0.0, 1.0)),
    )
    verts := [
        dummy,
        dummy,
        NativePosVert(pos: Attr[0, Vec3f](val: V3(-2.0, -2.0, 0.0)), col: Attr[1, Vec4f](val: V4(0.0, 0.0, 0.75, 1.0))),
        NativePosVert(pos: Attr[0, Vec3f](val: V3(6.0, -2.0, 0.0)), col: Attr[1, Vec4f](val: V4(0.0, 0.0, 0.75, 1.0))),
        NativePosVert(pos: Attr[0, Vec3f](val: V3(-2.0, 6.0, 0.0)), col: Attr[1, Vec4f](val: V4(0.0, 0.0, 0.75, 1.0))),
    ]
    var vbu := NoBufferUsage
    vbu.vertex = true
    vbu.copy_dst = true
    vb := try dev.UploadTyped(&verts, vbu, "ngfx_vb")
    defer vb.Close(mut dev)

    var ibu := NoBufferUsage
    ibu.index = true
    ibu.copy_dst = true
    idxs: [3]u32 = [0, 1, 2]
    ib := try dev.UploadTyped(&idxs, ibu, "ngfx_ib")
    defer ib.Close(mut dev)

    var td := DefaultTextureDesc
    td.width = 8
    td.height = 8
    td.format = TextureFormat.Rgba8Unorm
    td.usage.render_target = true
    td.usage.copy_src = true
    rt := try dev.NewTexture(td)
    defer rt.Close(mut dev)
    rt_v := try dev.NewView(&rt, DefaultViewDesc)
    defer rt_v.Close(mut dev)

    // Matrix scales clip w = 2.0 (so x,y in [-2, 6] divide by 2 to [-1, 3] covering screen!).
    mvp := Mat4f(
        r0: V4(1.0, 0.0, 0.0, 0.0),
        r1: V4(0.0, 1.0, 0.0, 0.0),
        r2: V4(0.0, 0.0, 1.0, 0.0),
        r3: V4(0.0, 0.0, 0.0, 2.0),
    )

    {
        var enc := try dev.Encoder("ngfx_enc")
        onerr enc.Abandon()
        {
            cols := [ColorAttachment(
                target: &rt_v,
                resolve: none,
                load: Load.Clear(r: 0.0, g: 0.0, b: 0.0, a: 1.0),
                store: Store.Store,
            )]
            var rp := enc.RenderPass(&PassDesc(colors: &cols, depth: none, label: "ngfx_pass"))
            rp.SetPipeline(&pipe)
            rp.SetImmediateTyped(&mvp)
            rp.SetVertexBuffer(0, vb.Buffer(), 0)
            rp.SetIndexBuffer(ib.Buffer(), IndexFormat.Uint32, 0)
            // Nonzero base_vertex=2 and first_instance=7 -> VertexId stays 0..2, InstanceId stays 0!
            rp.DrawIndexed(3, 1, 0, 2, 7)
            rp.End()
        }
        try enc.Submit()
    }

    px := try dev.ReadTexture(
        sys.arena,
        sys.io,
        TextureRegion(texture: &rt, mip: 0, layer: 0, x: 0, y: 0, aspect: Aspect.All),
        Extent(width: 8, height: 8, layers: 1),
    )
    // Center pixel (4, 4): r=255 (id_ok), g=~128 (clip_w=2.0 / 4.0 = 0.5), b=~191 (0.75)
    off := (4 * 8 + 4) * 4
    Assert(px[off] == 255)
    Assert(px[off + 1] >= 125 && px[off + 1] <= 130)
    Assert(px[off + 2] >= 189 && px[off + 2] <= 193)
    Assert(px[off + 3] == 255)
}
