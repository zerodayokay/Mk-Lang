// Why: small instruction tests cannot check an entire graphics pipeline.
// What: exercise raster, depth measurement, material evaluation and inline
// ray queries on real devices.
//
// Workloads:
// 1. raster pipeline: vertex-buffer-less draw_corners -> draw_identities
//    (Flat[u32], integer Rg32Uint target, explicit FragDepth, Compare.Greater,
//    zero-depth reject) -> measure_depths (unsampled DepthTexture2DArray.Load,
//    Texture2DArray.LoadU32, 2D Workgroup[[8][8]u32] atomics, StorageMut AtomicMax).
// 2. material/pattern/math torture kernel: zero OpSwitch in SPIR-V even
//    with match+return/break inside a DontUnroll() loop, direct large 4 KiB
//    Uniform access without whole-struct OpLoad, dynamic vector indexing v[i]
//    and v[i]=x, scalar F32ToF16Bits/F16BitsToF32 without ShaderF16, bit-exact
//    IsFinite/IsNan/IsInf without float32_inf_nan, Vec3b And/Or/Not + SelectVec3f,
//    Mat3x4f Abs/MulElem/MulVec4, ReverseBits/CountOnes, Precise*, stride-12 Vec3f.
// 3. inline hardware RayQuery: TraceNearest, TraceAny, and low-level
//    RayQuery.TraceInline candidate inspection loop (CandidateInstanceIndex,
//    CandidateObjectToWorld, CandidateWorldToObject, ConfirmTriangle, Committed).
//
// How: executes directly on RTX 5080 (Vulkan 1.3 + D3D12) and WARP via
// ActiveAdapterKind / RayAdapters with strict LIFO cleanup and zero leaks.

// ============================================================================
// 1. Raster + Depth Measurement Dogfooding
// ============================================================================

struct SceneCorner {
    pos: Vec4f
    face_id: u32
    tag: u32
    pad0: u32
    pad1: u32
}

struct SceneIdentOut {
    ident: Vec2u
    depth: FragDepth
}

shader vertex SceneDrawCornersVs(
    vid: VertexId,
    corners: Storage[0, 0, SceneCorner],
): VertexOut[Flat[u32]] {
    c := corners[vid.value]
    // Precise clip-position arithmetic (NoContraction / precise).
    px := PreciseAdd(PreciseMul(c.pos.x, 1.0), 0.0)
    py := PreciseAdd(PreciseMul(c.pos.y, 1.0), 0.0)
    return VertexOut[Flat[u32]](
        pos: V4(px, py, c.pos.z, c.pos.w),
        out: Flat[u32](val: c.face_id),
    )
}

shader fragment SceneDrawIdentitiesPs(face: Flat[u32], fc: FragCoord): SceneIdentOut {
    // Reject pixels in the left 2 columns via depth=0.0 (Compare.Greater against clear 0.0!).
    if fc.xyzw.x < 2.0 {
        return SceneIdentOut(ident: V2u(0, 0), depth: FragDepth(val: 0.0))
    }
    // Depth depends on face: face 1 -> 0.25, face 2 -> 0.75 (wins Compare.Greater!).
    d := if face.val == 2 { 0.75 } else { 0.25 }
    px := TruncF32ToU32(fc.xyzw.x)
    return SceneIdentOut(ident: V2u(face.val, px), depth: FragDepth(val: d))
}

shader compute(8, 8, 1) SceneMeasureDepthsCs(
    ctx: ComputeCtx,
    lid: LocalId,
    depths: DepthTexture2DArray[0, 0],
    idents: Texture2DArray[0, 1, u32],
    tile: mut Workgroup[[8][8]u32],
    out_max: StorageMut[0, 2, u32],
) {
    x := lid.xyz.x
    y := lid.xyz.y
    coord := V2i(Cast[i32](x), Cast[i32](y))
    d := depths.Load(coord, 0, 0)
    id := idents.LoadU32(coord, 0, 0)
    // Order non-negative float depth bits as u32 for atomic max.
    d_bits := if d > 0.0 { F32ToBits(d) } else { 0 }
    tile.SetAt2[u32](y, x, 0)
    ctx.WorkgroupBarrier()
    _ = tile.AtomicMaxAt2[u32](y, x, d_bits)
    ctx.WorkgroupBarrier()
    got_d := tile.GetAt2[u32](y, x)
    if got_d > 0 {
        _ = out_max.AtomicMax(0, got_d)
        _ = out_max.AtomicAdd(1, 1)
        _ = out_max.AtomicMax(2, id.x)
    }
}

test "native scene: draw_corners, draw_identities (Rg32Uint + FragDepth), and measure_depths (2D Workgroup + DepthTexture2DArray.Load)" (sys: &System) {
    kind := ActiveAdapterKind(sys.arena, sys.io) else {
        _ = sys.Print("skip: no selected GPU adapter\n") else {}
        return
    }
    vs := ShaderOf(SceneDrawCornersVs)
    ps := ShaderOf(SceneDrawIdentitiesPs)
    cs := ShaderOf(SceneMeasureDepthsCs)

    Assert(vs.uses_draw_parameters)
    Assert(cs.workgroup_bytes == 8 * 8 * 4)
    Assert(!cs.uses_ray_query && !cs.uses_f16_arith && cs.subgroup_ops == 0)

    var dev := (try OpenNativeDevice(sys.arena, sys.heap, sys.io, kind, NoFeatures)) else {
        _ = sys.Print("skip: no device with the required features and debug support\n") else {}
        return
    }
    defer AssertCleanLeaks(sys, dev)

    vis_vs := Visibility(vertex: true, fragment: false, compute: false)
    vis_cs := Visibility(vertex: false, fragment: false, compute: true)

    bgl_vs := try dev.NewBindGroupLayoutFrom(&vs, 0, vis_vs, "scene_vs_bgl")
    defer bgl_vs.Close(mut dev)
    pl_gfx := try dev.NewPipelineLayout(&[&bgl_vs], 0, "scene_gfx_pl")
    defer pl_gfx.Close(mut dev)
    sh_v := try dev.NewShaderFrom(&vs, "scene_v")
    defer sh_v.Close(mut dev)
    sh_p := try dev.NewShaderFrom(&ps, "scene_p")
    defer sh_p.Close(mut dev)

    scene_tgts := [ColorOf(TextureFormat.Rg32Uint)]
    var rpd := DefaultRenderPipeline
    rpd.targets = &scene_tgts
    rpd.depth = some(DepthOf(TextureFormat.Depth32Float, Compare.Greater))
    rpd.label = "scene_rp"
    rp_pipe := try dev.NewRenderPipeline(sys.io, &pl_gfx, &sh_v, some(&sh_p), rpd)
    defer rp_pipe.Close(mut dev)

    bgl_cs := try dev.NewBindGroupLayoutFrom(&cs, 0, vis_cs, "scene_cs_bgl")
    defer bgl_cs.Close(mut dev)
    k_cs := try dev.NewKernel(sys.io, &cs, &[&bgl_cs], "scene_cs_k")
    defer k_cs.Close(mut dev)

    // 2 triangles (6 vertices): face 1 covers full 8x8 at depth 0.25; face 2 covers right half at depth 0.75.
    corners := [
        SceneCorner(pos: V4(-1.0, -1.0, 0.5, 1.0), face_id: 1, tag: 0, pad0: 0, pad1: 0),
        SceneCorner(pos: V4(3.0, -1.0, 0.5, 1.0), face_id: 1, tag: 0, pad0: 0, pad1: 0),
        SceneCorner(pos: V4(-1.0, 3.0, 0.5, 1.0), face_id: 1, tag: 0, pad0: 0, pad1: 0),
        SceneCorner(pos: V4(0.0, -1.0, 0.5, 1.0), face_id: 2, tag: 0, pad0: 0, pad1: 0),
        SceneCorner(pos: V4(3.0, -1.0, 0.5, 1.0), face_id: 2, tag: 0, pad0: 0, pad1: 0),
        SceneCorner(pos: V4(0.0, 3.0, 0.5, 1.0), face_id: 2, tag: 0, pad0: 0, pad1: 0),
    ]
    var su := NoBufferUsage
    su.storage = true
    su.copy_src = true
    su.copy_dst = true
    b_corners := try dev.UploadTyped(&corners, su, "scene_corners")
    defer b_corners.Close(mut dev)
    b_out := try dev.NewTypedBuffer[u32](4, su, "scene_out")
    defer b_out.Close(mut dev)

    var td_id := DefaultTextureDesc
    td_id.width = 8
    td_id.height = 8
    td_id.layers = 2
    td_id.format = TextureFormat.Rg32Uint
    td_id.usage.render_target = true
    td_id.usage.sampled = true
    t_id := try dev.NewTexture(td_id)
    defer t_id.Close(mut dev)
    var vd_rt := DefaultViewDesc
    vd_rt.dimension = some(ViewDimension.D2)
    vd_rt.first_layer = 0
    vd_rt.layers = some(1)
    v_id_rt := try dev.NewView(&t_id, vd_rt)
    defer v_id_rt.Close(mut dev)
    var vd_arr := DefaultViewDesc
    vd_arr.dimension = some(ViewDimension.D2Array)
    vd_arr.first_layer = 0
    vd_arr.layers = some(2)
    v_id_arr := try dev.NewView(&t_id, vd_arr)
    defer v_id_arr.Close(mut dev)

    var td_dep := DefaultTextureDesc
    td_dep.width = 8
    td_dep.height = 8
    td_dep.layers = 2
    td_dep.format = TextureFormat.Depth32Float
    td_dep.usage.render_target = true
    td_dep.usage.sampled = true
    t_dep := try dev.NewTexture(td_dep)
    defer t_dep.Close(mut dev)
    var vd_drt := vd_rt
    vd_drt.aspect = Aspect.Depth
    v_dep_rt := try dev.NewView(&t_dep, vd_drt)
    defer v_dep_rt.Close(mut dev)
    var vd_darr := vd_arr
    vd_darr.aspect = Aspect.Depth
    v_dep_arr := try dev.NewView(&t_dep, vd_darr)
    defer v_dep_arr.Close(mut dev)

    bg_vs := try dev.NewBindGroup(
        &bgl_vs,
        &[BindEntry(binding: 0, bound: b_corners.Bound())],
        "scene_vs_bg",
    )
    defer bg_vs.Close(mut dev)
    bg_cs := try dev.NewBindGroup(&bgl_cs, &[
        BindEntry(binding: 0, bound: Bound.View(v: &v_dep_arr)),
        BindEntry(binding: 1, bound: Bound.View(v: &v_id_arr)),
        BindEntry(binding: 2, bound: b_out.Bound()),
    ], "scene_cs_bg")
    defer bg_cs.Close(mut dev)

    var no_dyn: [0]u32 = []
    {
        var enc := try dev.Encoder("scene_enc")
        onerr enc.Abandon()
        {
            cols := [ColorAttachment(
                target: &v_id_rt,
                resolve: none,
                load: Load.Clear(r: 0.0, g: 0.0, b: 0.0, a: 0.0),
                store: Store.Store,
            )]
            dep := DepthAttachment(
                target: &v_dep_rt,
                depth_load: LoadDepth.Clear(depth: 0.0),
                depth_store: Store.Store,
                stencil_load: LoadStencil.DontCare,
                stencil_store: Store.Discard,
                read_only: false,
            )
            var rp := enc.RenderPass(&PassDesc(colors: &cols, depth: some(dep), label: "scene_draw"))
            rp.SetPipeline(&rp_pipe)
            rp.SetBindGroup(0, &bg_vs, &no_dyn)
            rp.Draw(6, 1, 0, 0)
            rp.End()
        }
        {
            var cp := enc.ComputePass("scene_measure")
            cp.SetKernel(&k_cs)
            cp.SetBindGroup(0, &bg_cs, &no_dyn)
            cp.Dispatch(1, 1, 1)
            cp.End()
        }
        try enc.Submit()
    }

    var got: [4]u32 = [0; 4]
    try dev.ReadTyped(sys.io, &b_out, 0, mut got[..])
    // Max depth = 0.75 (0x3F400000), 6 columns x 8 rows = 48 non-rejected pixels, max face_id = 2!
    Assert(got[0] == F32ToBits(0.75))
    Assert(got[1] == 48)
    Assert(got[2] == 2)
}

// ============================================================================
// 2. Material / Pattern / Math Torture Kernel
// ============================================================================

struct SceneBigUniform {
    palette: [256]Vec4f
}

struct ScenePackedInput {
    pos: Vec3f // stride-12 packed Vec3f!
    axis: u32
    op: u32
    bits: u32
}

struct SceneTortureOut {
    val: f32
    packed_half: u32
    flags: u32
    rev_bits: u32
}

// Zero-copy mutable array parameter helper (pattern interpreter style).
gpu RunPatternOp(slots: mut [8]f32, op: u32, x: f32): f32 {
    var acc := x
    var step: u32 = 0
    for step < 4 {
        DontUnroll()
        match op {
            0 {
                slots[step] = acc + 1.0
                acc = slots[step]
            }
            1 {
                if step == 2 {
                    return acc * 2.0
                }
                acc = acc + 3.0
            }
            2 {
                acc = acc + 5.0
                break
            }
            _ {
                acc = acc - 1.0
            }
        }
        step = step + 1
    }
    return acc
}

gpu EvalSceneTorture(palette_val: Vec4f, inp: ScenePackedInput): SceneTortureOut {
    // 1. Dynamic vector read & write v[i] / v[i] = x
    var v := inp.pos
    picked := v[inp.axis]
    v[inp.axis] = picked + palette_val.x

    // 2. Vec3b And/Or/Not + SelectVec3f
    c_lt := v.Lt(V3(2.0, 2.0, 2.0))
    c_gt := v.Gt(V3(-1.0, -1.0, -1.0))
    in_range := c_lt.And(c_gt)
    sel := SelectVec3f(in_range, v, palette_val.Xyz())

    // 3. Mat3x4f Abs / MulElem / MulVec4
    m1 := Mat3x4f(
        r0: V4(-1.0, 2.0, 0.0, 1.0),
        r1: V4(0.0, -3.0, 1.0, 2.0),
        r2: V4(1.0, 0.0, -2.0, 3.0),
    )
    m2 := m1.Abs().MulElem(Mat3x4f.Identity())
    mv := m2.MulVec4(Vec4f.FromV3(sel, 1.0))

    // 4. Mutable local array helper with match+return/break inside DontUnroll loop
    var slots: [8]f32 = [0.0; 8]
    pat := RunPatternOp(mut slots, inp.op, mv.x + mv.y + mv.z)

    // 5. Scalar half-float bit packing WITHOUT ShaderF16
    hbits := F32ToF16Bits(pat)
    unpacked := F16BitsToF32(hbits)

    // 6. Bit-exact IsFinite / IsNan / IsInf WITHOUT float32_inf_nan
    f_raw := BitsToF32(inp.bits)
    var fl: u32 = 0
    if IsFinite(f_raw) { fl = fl | 1 }
    if IsNan(f_raw) { fl = fl | 2 }
    if IsInf(f_raw) { fl = fl | 4 }

    // 7. ReverseBits + CountOnes
    rb := ReverseBits(inp.bits) ^ CountOnes(inp.bits)
    return SceneTortureOut(val: unpacked, packed_half: hbits, flags: fl, rev_bits: rb)
}

shader compute(64, 1, 1) SceneTortureCs(
    gid: GlobalId,
    big: Uniform[0, 0, SceneBigUniform],
    inps: Storage[0, 1, ScenePackedInput],
    outs: StorageMut[0, 2, SceneTortureOut],
) {
    i := gid.X()
    if i >= inps.Len() {
        return
    }
    inp := inps[i]
    // Direct sub-element access into 4 KiB Uniform array without whole-struct copy!
    u := big.Get()
    pal := u.palette[(i * 17) & 255]
    outs[i] = EvalSceneTorture(pal, inp)
}

SpirvHasOpcode(spv: []u8, want_op: u32): bool {
    if spv.Len() < 20 || spv.Len() % 4 != 0 {
        return false
    }
    words := spv.Len() / 4
    var pos := 5
    for pos < words {
        w0 := ReadLeU32(spv, pos)
        wc := int(w0 >> 16)
        op := w0 & 0xFFFF
        if wc <= 0 || pos + wc > words {
            break
        }
        if op == want_op {
            return true
        }
        pos += wc
    }
    return false
}

test "native scene: zero OpSwitch, direct 4KiB Uniform, dynamic v[i], F32ToF16Bits, bit-exact NaN/Inf" (sys: &System) {
    kind := ActiveAdapterKind(sys.arena, sys.io) else {
        _ = sys.Print("skip: no selected GPU adapter\n") else {}
        return
    }
    cs := ShaderOf(SceneTortureCs)

    // 1. Verify ZERO OpSwitch (opcode 251) anywhere in compiled SPIR-V!
    Assert(!SpirvHasOpcode(cs.code.spirv, 251))
    // 2. Verify minimal capabilities: scalar half-pack and bit-exact NaN/Inf do NOT raise baseline!
    Assert(!cs.uses_f16_arith && !cs.uses_f16_storage && !cs.uses_f16_uniform)
    Assert(!cs.uses_inf_nan && !cs.uses_ray_query && cs.subgroup_ops == 0)
    // 3. Verify packed stride-12 Vec3f + 3 u32s = 24 bytes!
    Assert(SizeOf[ScenePackedInput]() == 24)

    var dev := (try OpenNativeDevice(sys.arena, sys.heap, sys.io, kind, NoFeatures)) else {
        _ = sys.Print("skip: no device with the required features and debug support\n") else {}
        return
    }
    defer AssertCleanLeaks(sys, dev)

    vis_cs := Visibility(vertex: false, fragment: false, compute: true)
    bgl := try dev.NewBindGroupLayoutFrom(&cs, 0, vis_cs, "mt_bgl")
    defer bgl.Close(mut dev)
    k := try dev.NewKernel(sys.io, &cs, &[&bgl], "mt_k")
    defer k.Close(mut dev)

    var big := SceneBigUniform(palette: [V4(0.0, 0.0, 0.0, 0.0); 256])
    for i in 0..256 {
        f := Cast[f32](i) * 0.05
        big.palette[i] = V4(f, f * 0.5, -f, 1.0)
    }
    inps := [
        ScenePackedInput(pos: V3(0.5, 1.0, -0.5), axis: 0, op: 0, bits: F32ToBits(1.5)),
        ScenePackedInput(pos: V3(0.25, 0.75, 0.5), axis: 1, op: 1, bits: 0x7FC00001), // quiet NaN
        ScenePackedInput(pos: V3(-0.5, 0.25, 1.5), axis: 2, op: 2, bits: 0x7F800000), // +Inf
        ScenePackedInput(pos: V3(3.0, -2.0, 0.0), axis: 1, op: 3, bits: 0xFF800000),  // -Inf
    ]

    var uu := NoBufferUsage
    uu.uniform = true
    uu.copy_dst = true
    b_u := try dev.UploadTyped(&[big], uu, "mt_u")
    defer b_u.Close(mut dev)

    var su := NoBufferUsage
    su.storage = true
    su.copy_src = true
    su.copy_dst = true
    b_in := try dev.UploadTyped(&inps, su, "mt_in")
    defer b_in.Close(mut dev)
    b_out := try dev.NewTypedBuffer[SceneTortureOut](4, su, "mt_out")
    defer b_out.Close(mut dev)

    bg := try dev.NewBindGroup(&bgl, &[
        BindEntry(binding: 0, bound: b_u.Bound()),
        BindEntry(binding: 1, bound: b_in.Bound()),
        BindEntry(binding: 2, bound: b_out.Bound()),
    ], "mt_bg")
    defer bg.Close(mut dev)

    var no_dyn: [0]u32 = []
    {
        var enc := try dev.Encoder("mt_enc")
        onerr enc.Abandon()
        {
            var cp := enc.ComputePass("mt")
            cp.SetKernel(&k)
            cp.SetBindGroup(0, &bg, &no_dyn)
            cp.Dispatch(1, 1, 1)
            cp.End()
        }
        try enc.Submit()
    }

    var got: [4]SceneTortureOut = [SceneTortureOut(
        val: 0.0,
        packed_half: 0,
        flags: 0,
        rev_bits: 0,
    ); 4]
    try dev.ReadTyped(sys.io, &b_out, 0, mut got[..])
    for i in 0..4 {
        want := EvalSceneTorture(big.palette[(i * 17) & 255], inps[i])
        Assert(Abs(got[i].val - want.val) < 0.01)
        Assert(got[i].packed_half == want.packed_half)
        Assert(got[i].flags == want.flags)
        Assert(got[i].rev_bits == want.rev_bits)
    }
    // Explicitly verify bit-exact NaN/Inf classification flags!
    Assert(got[0].flags == 1) // finite
    Assert(got[1].flags == 2) // NaN
    Assert(got[2].flags == 4) // +Inf
    Assert(got[3].flags == 4) // -Inf
}

// ============================================================================
// 3. Inline Hardware RayQuery (TraceNearest, TraceAny, Candidate Loop)
// ============================================================================

struct NativeRayOut {
    found: u32
    any_hit: u32
    custom_id: u32
    inst_idx: u32
    prim: u32
    front: u32
    t: f32
    bary_u: f32
    bary_v: f32
    tx: f32
    ty: f32
    tz: f32
}

shader compute(64, 1, 1) NativeRayTraceCs(
    gid: GlobalId,
    scene: AccelStruct[0, 0],
    rays: Storage[0, 1, RayDesc],
    outs: StorageMut[0, 2, NativeRayOut],
) {
    i := gid.X()
    if i >= rays.Len() {
        return
    }
    ray := rays[i]
    hit := scene.TraceNearest(ray, 0xFF, RayFlagNone)
    any := scene.TraceAny(ray, 0xFF, RayFlagNone)
    if hit.found {
        tr := hit.object_to_world.Translation()
        outs[i] = NativeRayOut(
            found: 1,
            any_hit: if any { 1 } else { 0 },
            custom_id: hit.instance,
            inst_idx: hit.instance_index,
            prim: hit.primitive,
            front: if hit.front_face { 1 } else { 0 },
            t: hit.t,
            bary_u: hit.barycentrics.x,
            bary_v: hit.barycentrics.y,
            tx: tr.x,
            ty: tr.y,
            tz: tr.z,
        )
    } else {
        outs[i] = NativeRayOut(
            found: 0,
            any_hit: if any { 1 } else { 0 },
            custom_id: 0,
            inst_idx: 0,
            prim: 0,
            front: 0,
            t: 0.0,
            bary_u: 0.0,
            bary_v: 0.0,
            tx: 0.0,
            ty: 0.0,
            tz: 0.0,
        )
    }
}

shader compute(64, 1, 1) NativeRayCandidateCs(
    gid: GlobalId,
    scene: AccelStruct[0, 0],
    rays: Storage[0, 1, RayDesc],
    outs: StorageMut[0, 2, NativeRayOut],
) {
    i := gid.X()
    if i >= rays.Len() {
        return
    }
    ray := rays[i]
    var q := RayQuery.TraceInline(scene, RayFlagNoOpaque, 0xFF, ray)
    var seen_cand: u32 = 0
    var cand_idx: u32 = 0
    var cand_tx: f32 = 0.0
    for q.Proceed() {
        if q.CandidateHit() {
            seen_cand = seen_cand + 1
            cand_idx = q.CandidateInstanceIndex()
            cand_tx = q.CandidateObjectToWorld().Translation().x
            // Confirm only instance custom_id == 0x2222 (skip 0x1111 via candidate filtering!).
            if q.CandidateInstance() == 0x2222 {
                q.ConfirmTriangle()
            }
        }
    }
    hit := q.Committed()
    if hit.found {
        tr := hit.object_to_world.Translation()
        outs[i] = NativeRayOut(
            found: 1,
            any_hit: seen_cand,
            custom_id: hit.instance,
            inst_idx: cand_idx,
            prim: hit.primitive,
            front: if hit.front_face { 1 } else { 0 },
            t: hit.t,
            bary_u: hit.barycentrics.x,
            bary_v: hit.barycentrics.y,
            tx: cand_tx,
            ty: tr.y,
            tz: tr.z,
        )
    } else {
        outs[i] = NativeRayOut(
            found: 0,
            any_hit: seen_cand,
            custom_id: 0,
            inst_idx: 0,
            prim: 0,
            front: 0,
            t: 0.0,
            bary_u: 0.0,
            bary_v: 0.0,
            tx: 0.0,
            ty: 0.0,
            tz: 0.0,
        )
    }
}

test "native scene: RayQuery capability and hardware intersections" (sys: &System) {
    cs_tr := ShaderOf(NativeRayTraceCs)
    cs_cand := ShaderOf(NativeRayCandidateCs)
    Assert(cs_tr.uses_ray_query && cs_tr.RequiredFeatures().ray_query)
    Assert(cs_cand.uses_ray_query && cs_cand.RequiredFeatures().ray_query)

    kind := ActiveAdapterKind(sys.arena, sys.io) else {
        _ = sys.Print("skip: no selected GPU adapter\n") else {}
        return
    }
    if kind.Eq(&"warp") {
        // A software adapter must never advertise hardware traversal.
        ads := try Adapters(sys.arena, sys.io, Backend.D3d12)
        var checked := false
        for i in 0..ads.Len() {
            if ads[i].kind == AdapterKind.Software {
                Assert(!ads[i].features.ray_query)
                checked = true
            }
        }
        Assert(checked)
        _ = sys.Print("WARP capability checked, no ray dispatch\n") else {}
        return
    }
    adapters := RayAdapters(sys)
    for i in 0..adapters.Len() {
        try CheckNativeRayDevice(sys, adapters[i].id, &cs_tr, &cs_cand)
    }
}

CheckNativeRayDevice(
    sys: &System,
    id: AdapterId,
    cs_tr: &CompiledShader,
    cs_cand: &CompiledShader,
): Error!void {
    var dev := try OpenRayDevice(sys, sys.heap, id)
    _ = sys.Print("Ray dispatch on {dev}\n", (dev: dev.Info())) else {}
    defer AssertCleanLeaks(sys, dev)

    vis_cs := Visibility(vertex: false, fragment: false, compute: true)
    bgl := try dev.NewBindGroupLayoutFrom(cs_tr, 0, vis_cs, "nrq_bgl")
    defer bgl.Close(mut dev)
    k_tr := try dev.NewKernel(sys.io, cs_tr, &[&bgl], "nrq_tr")
    defer k_tr.Close(mut dev)
    k_cand := try dev.NewKernel(sys.io, cs_cand, &[&bgl], "nrq_cand")
    defer k_cand.Close(mut dev)

    mesh := try TestMesh.New(mut dev, &FlatTriangle, &OneFace)
    defer mesh.Close(mut dev)
    bottom := try NewTestBottom(mut dev, &[mesh.Counts()], false)
    defer bottom.Close(mut dev)
    top := try NewTestTop(mut dev, 2)
    defer top.Close(mut dev)
    scratch := try NewScratch(mut dev, 65536)
    defer scratch.Close(mut dev)

    // Two stacked instances of FlatTriangle:
    // Instance 0 (custom_id 0x1111) at z = 2.0, x = 0.0
    // Instance 1 (custom_id 0x2222) at z = 0.0, x = 0.0
    xform0: [12]f32 = [1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 2.0]
    xform1: [12]f32 = [1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0]

    rays := [
        RayDesc(origin: V3(1.0, 1.0, 5.0), t_min: 0.001, direction: V3(0.0, 0.0, -1.0), t_max: 100.0),
        RayDesc(origin: V3(10.0, 10.0, 5.0), t_min: 0.001, direction: V3(0.0, 0.0, -1.0), t_max: 100.0),
    ]
    var su := NoBufferUsage
    su.storage = true
    su.copy_src = true
    su.copy_dst = true
    b_rays := try dev.UploadTyped(&rays, su, "nrq_rays")
    defer b_rays.Close(mut dev)
    b_out1 := try dev.NewTypedBuffer[NativeRayOut](2, su, "nrq_out1")
    defer b_out1.Close(mut dev)
    b_out2 := try dev.NewTypedBuffer[NativeRayOut](2, su, "nrq_out2")
    defer b_out2.Close(mut dev)

    bg1 := try dev.NewBindGroup(&bgl, &[
        BindEntry(binding: 0, bound: Bound.TopLevel(t: &top)),
        BindEntry(binding: 1, bound: b_rays.Bound()),
        BindEntry(binding: 2, bound: b_out1.Bound()),
    ], "nrq_bg1")
    defer bg1.Close(mut dev)
    bg2 := try dev.NewBindGroup(&bgl, &[
        BindEntry(binding: 0, bound: Bound.TopLevel(t: &top)),
        BindEntry(binding: 1, bound: b_rays.Bound()),
        BindEntry(binding: 2, bound: b_out2.Bound()),
    ], "nrq_bg2")
    defer bg2.Close(mut dev)

    var no_dyn: [0]u32 = []
    {
        var enc := try dev.Encoder("nrq_enc")
        onerr enc.Abandon()
        try enc.BuildBottomLevel(&bottom, &[mesh.Geometry()], &scratch, 0)
        placed := [
            Instance(transform: xform0, index: 0x1111, mask: 0xFF, bottom: &bottom),
            Instance(transform: xform1, index: 0x2222, mask: 0xFF, bottom: &bottom),
        ]
        try enc.BuildTopLevel(&top, &placed, &scratch, 0)
        {
            var cp := enc.ComputePass("nrq_trace")
            cp.SetKernel(&k_tr)
            cp.SetBindGroup(0, &bg1, &no_dyn)
            cp.Dispatch(1, 1, 1)
            cp.End()
        }
        {
            var cp := enc.ComputePass("nrq_cand")
            cp.SetKernel(&k_cand)
            cp.SetBindGroup(0, &bg2, &no_dyn)
            cp.Dispatch(1, 1, 1)
            cp.End()
        }
        try enc.Submit()
    }

    var o1: [2]NativeRayOut = [NativeRayOut(
        found: 0,
        any_hit: 0,
        custom_id: 0,
        inst_idx: 0,
        prim: 0,
        front: 0,
        t: 0.0,
        bary_u: 0.0,
        bary_v: 0.0,
        tx: 0.0,
        ty: 0.0,
        tz: 0.0,
    ); 2]
    try dev.ReadTyped(sys.io, &b_out1, 0, mut o1[..])
    // TraceNearest hits the closer instance 0 (z=2.0 -> t=3.0, custom_id=0x1111, bary=(0.25, 0.25), tz=2.0)!
    Assert(o1[0].found == 1 && o1[0].any_hit == 1)
    Assert(o1[0].custom_id == 0x1111 && o1[0].inst_idx == 0 && o1[0].prim == 0)
    Assert(Abs(o1[0].t - 3.0) < 0.01)
    Assert(Abs(o1[0].bary_u - 0.25) < 0.01 && Abs(o1[0].bary_v - 0.25) < 0.01)
    Assert(Abs(o1[0].tz - 2.0) < 0.01)
    Assert(o1[1].found == 0 && o1[1].any_hit == 0)

    var o2: [2]NativeRayOut = [NativeRayOut(
        found: 0,
        any_hit: 0,
        custom_id: 0,
        inst_idx: 0,
        prim: 0,
        front: 0,
        t: 0.0,
        bary_u: 0.0,
        bary_v: 0.0,
        tx: 0.0,
        ty: 0.0,
        tz: 0.0,
    ); 2]
    try dev.ReadTyped(sys.io, &b_out2, 0, mut o2[..])
    // Candidate loop rejects instance 0 (0x1111) and commits instance 1 (0x2222 at z=0.0 -> t=5.0)!
    Assert(o2[0].found == 1 && o2[0].any_hit >= 2)
    Assert(o2[0].custom_id == 0x2222)
    Assert(Abs(o2[0].t - 5.0) < 0.01)
    Assert(Abs(o2[0].tz - 0.0) < 0.01)
    Assert(o2[1].found == 0 && o2[1].any_hit == 0)
}

// ============================================================================
// 4. Adversarial regression suite (live GPU + CPU parity + runtime guards)
// ============================================================================

const AdvLut: [4]f32 = [10.0, 20.0, 30.0, 40.0]

enum AdvPayload {
    Empty
    Gain(k: f32)
}

gpu AdvReadLut(lut: &[4]f32, idx: u32): f32 {
    return (*lut)[Cast[int](idx & 3)]
}

gpu AdvNestedEarlyRet(slots: mut [4]f32, target: u32): f32 {
    if target > 0 {
        for i in 0..4 {
            for j in 0..4 {
                if Cast[u32](i * 4 + j) == target {
                    slots[0] = 7.0
                    return Cast[f32](target) * 2.0
                }
            }
        }
    }
    return -5.0
}

gpu AdvMutElem(x: mut u32) {
    *x += 10
}

gpu AdvNegMatch(v: i32): u32 {
    return match v {
        -1 { u32(111) }
        -2147483648 { u32(222) }
        _ { u32(333) }
    }
}

shader compute(64, 1, 1) NativeAdvParityCs(
    ctx: ComputeCtx,
    lid: LocalIndex,
    shared: mut Workgroup[[64]f32],
    out_u: StorageMut[0, 0, u32],
    out_f: StorageMut[0, 1, f32],
) {
    i := lid.value
    // 1. Back-to-back WorkgroupReduceMinF32 + WorkgroupReduceMaxF32 on same Workgroup array (WAR race fix).
    fv := Cast[f32](i) - 10.0
    lo := WorkgroupReduceMinF32[64](ctx, mut shared, i, fv)
    hi := WorkgroupReduceMaxF32[64](ctx, mut shared, i, fv)

    if i == 0 {
        // 2. IEEE-754 float != on NaN (OpFUnordNotEqual on SPIR-V).
        nan := BitsToF32(0x7FC00000)
        nan_ne_nan := if nan != nan { u32(1) } else { u32(0) }
        nan_ne_zero := if nan != 0.0 { u32(1) } else { u32(0) }

        // 3. Negative i32 match including MinInt32.
        m_neg1 := AdvNegMatch(-1)
        m_min := AdvNegMatch(-2147483648)
        m_other := AdvNegMatch(5)

        // 4. mut arr[idx] index snapshot before idx += 1.
        var arr: [4]u32 = [1, 2, 3, 4]
        var k: u32 = 1
        AdvMutElem(mut arr[Cast[int](k)])
        k += 1
        _ = k

        // 5. Early return inside nested loops of inlined mut helper + &CONST_LUT + ?f32 + payload enum.
        var slots: [4]f32 = [0.0, 0.0, 0.0, 0.0]
        er := AdvNestedEarlyRet(mut slots, 5) // returns 10.0, sets slots[0] = 7.0
        lut_v := AdvReadLut(&AdvLut, 2)       // 30.0
        opt_v: ?f32 = some(3.0)
        u_opt := match opt_v {
            some(x) { x }
            none { -1.0 }
        }
        pl := AdvPayload.Gain(k: 4.0)
        u_pl := match pl {
            .Empty { 0.0 }
            .Gain(k: g) { g }
        }

        out_u[0] = nan_ne_nan
        out_u[1] = nan_ne_zero
        out_u[2] = m_neg1
        out_u[3] = m_min
        out_u[4] = m_other
        out_u[5] = arr[1]                               // 12
        out_u[6] = arr[2]                               // 3
        out_f[0] = lo                                   // -10.0
        out_f[1] = hi                                   // 53.0
        out_f[2] = er + slots[0] + lut_v + u_opt + u_pl // 10 + 7 + 30 + 3 + 4 = 54.0
    }
}

shader compute(64, 1, 1) NativeAdvWaveLsbCs(
    wave: WaveCtx,
    lid: LocalIndex,
    out_u: StorageMut[0, 0, u32],
) {
    // Lane 2 and Lane 5 active -> BallotFindLsb MUST return 2 (never MSB 5!).
    lane := wave.LaneIndex()
    p := lane == 2 || lane == 5
    mask := wave.Ballot(p)
    lsb := wave.BallotFindLsb(mask)
    // BallotBitCount on full-128-bit mask must mask to wave.Size()!
    all_ones := V4u(0xFFFFFFFF, 0xFFFFFFFF, 0xFFFFFFFF, 0xFFFFFFFF)
    cnt_all := wave.BallotBitCount(all_ones)
    if lid.value == 0 {
        out_u[0] = lsb
        out_u[1] = cnt_all
        out_u[2] = wave.Size()
    }
}

test "native gpu: adversarial regressions (NaN !=, neg i32 match, BallotFindLsb, F16.Fma, back-to-back reduce, runtime guards)" (sys: &System) {
    // 1. CPU F16.Fma exact single-rounding check (no f32 double-rounding at midpoint).
    fa := F16.FromBits(0x3E00) // 1.5
    fb := F16.FromBits(0x3956) // 683 * 2^-10
    fc := F16.FromBits(0x0001) // 2^-24
    Assert(fa.Fma(fb, fc).ToBits() == 0x3C01)

    // 2. SpvImageFormatToTextureFormat exact Khronos values.
    Assert(SpvImageFormatToTextureFormat(15).Must() == TextureFormat.R8Unorm)
    Assert(SpvImageFormatToTextureFormat(18).Must() == TextureFormat.Rg8Snorm)
    Assert(SpvImageFormatToTextureFormat(20).Must() == TextureFormat.R8Snorm)
    Assert(SpvImageFormatToTextureFormat(28).Must() == TextureFormat.R16Sint)
    Assert(SpvImageFormatToTextureFormat(29).Must() == TextureFormat.R8Sint)
    Assert(SpvImageFormatToTextureFormat(14).IsNone())

    kind := ActiveAdapterKind(sys.arena, sys.io) else {
        _ = sys.Print("skip: no selected GPU adapter\n") else {}
        return
    }
    cs := ShaderOf(NativeAdvParityCs)
    var dev := (try OpenNativeDevice(
        sys.arena,
        sys.heap,
        sys.io,
        kind,
        cs.RequiredFeatures(),
    )) else {
        _ = sys.Print("skip: no device with the required features and debug support\n") else {}
        return
    }
    defer AssertCleanLeaks(sys, dev)

    vis_cs := Visibility(vertex: false, fragment: false, compute: true)
    bgl := try dev.NewBindGroupLayoutFrom(&cs, 0, vis_cs, "adv_bgl")
    defer bgl.Close(mut dev)
    k := try dev.NewKernel(sys.io, &cs, &[&bgl], "adv_k")
    defer k.Close(mut dev)

    var su := NoBufferUsage
    su.storage = true
    su.copy_src = true
    su.copy_dst = true
    su.indirect = true
    b_u := try dev.NewTypedBuffer[u32](8, su, "adv_u")
    defer b_u.Close(mut dev)
    b_f := try dev.NewTypedBuffer[f32](4, su, "adv_f")
    defer b_f.Close(mut dev)
    bg := try dev.NewBindGroup(&bgl, &[
        BindEntry(binding: 0, bound: b_u.Bound()),
        BindEntry(binding: 1, bound: b_f.Bound()),
    ], "adv_bg")
    defer bg.Close(mut dev)

    var no_dyn: [0]u32 = []
    {
        var enc := try dev.Encoder("adv_enc")
        onerr enc.Abandon()
        var cp := enc.ComputePass("adv_pass")
        cp.SetKernel(&k)
        cp.SetBindGroup(0, &bg, &no_dyn)
        cp.Dispatch(1, 1, 1)
        cp.End()
        try enc.Submit()
    }
    var got_u: [8]u32 = [0; 8]
    var got_f: [4]f32 = [0.0; 4]
    try dev.ReadTyped(sys.io, &b_u, 0, mut got_u[..])
    try dev.ReadTyped(sys.io, &b_f, 0, mut got_f[..])
    Assert(got_u[0] == 1 && got_u[1] == 1)                        // NaN != NaN && NaN != 0
    Assert(got_u[2] == 111 && got_u[3] == 222 && got_u[4] == 333) // negative i32 match
    Assert(got_u[5] == 12 && got_u[6] == 3)                       // mut arr[k] snapshot
    Assert(Abs(got_f[0] - (-10.0)) < 0.001)                       // lo
    Assert(Abs(got_f[1] - 53.0) < 0.001)                          // hi
    Assert(Abs(got_f[2] - 54.0) < 0.001)                          // nested early return + &CONST_LUT + ?T + payload enum

    // 3. Runtime validation guards: signed overflow on WriteTyped & DispatchIndirect, and 3D self-copy rejection.
    var one_u: [1]u32 = [1]
    var wt_ok := true
    dev.WriteTyped(&b_u, 0x7FFFFFFFFFFFFFFF, &one_u) else { wt_ok = false }
    Assert(!wt_ok)
    {
        var enc := try dev.Encoder("adv_ind_ovf")
        onerr enc.Abandon()
        var cp := enc.ComputePass("adv_ind_pass")
        cp.SetKernel(&k)
        cp.SetBindGroup(0, &bg, &no_dyn)
        cp.DispatchIndirect(b_u.Buffer(), 0x7FFFFFFFFFFFFFFC)
        cp.End()
        var sub_ok := true
        enc.Submit() else {
            sub_ok = false
            enc.Abandon()
        }
        Assert(!sub_ok)
    }
    var t3u := NoTextureUsage
    t3u.copy_src = true
    t3u.copy_dst = true
    var empty_fmts: [0]TextureFormat = []
    t3 := try dev.NewTexture(TextureDesc(
        width: 4,
        height: 4,
        depth: 4,
        layers: 1,
        mips: 1,
        samples: 1,
        format: TextureFormat.Rgba8Unorm,
        usage: t3u,
        view_formats: &empty_fmts,
        label: "adv_t3d",
        sealed: 0,
    ))
    defer t3.Close(mut dev)
    {
        var enc := try dev.Encoder("adv_3d_self")
        onerr enc.Abandon()
        enc.CopyTexture(
            TextureRegion(texture: &t3, mip: 0, layer: 0, x: 0, y: 0, aspect: Aspect.All),
            TextureRegion(texture: &t3, mip: 0, layer: 1, x: 0, y: 0, aspect: Aspect.All),
            Extent(width: 4, height: 4, layers: 1),
        )
        var copy_ok := true
        enc.Submit() else {
            copy_ok = false
            enc.Abandon()
        }
        Assert(!copy_ok)
    }

    // 4. Wave BallotFindLsb + BallotCount lane-masking parity (when subgroup ballot is supported).
    wcs := ShaderOf(NativeAdvWaveLsbCs)
    var wdev := (try OpenNativeDevice(
        sys.arena,
        sys.heap,
        sys.io,
        kind,
        wcs.RequiredFeatures(),
    )) else {
        _ = sys.Print("skip: no device with the required features and debug support\n") else {}
        return
    }
    defer AssertCleanLeaks(sys, wdev)
    wbgl := try wdev.NewBindGroupLayoutFrom(&wcs, 0, vis_cs, "wlsb_bgl")
    defer wbgl.Close(mut wdev)
    wk := try wdev.NewKernel(sys.io, &wcs, &[&wbgl], "wlsb_k")
    defer wk.Close(mut wdev)
    wb := try wdev.NewTypedBuffer[u32](4, su, "wlsb_out")
    defer wb.Close(mut wdev)
    wbg := try wdev.NewBindGroup(&wbgl, &[BindEntry(binding: 0, bound: wb.Bound())], "wlsb_bg")
    defer wbg.Close(mut wdev)
    {
        var enc := try wdev.Encoder("wlsb_enc")
        onerr enc.Abandon()
        var cp := enc.ComputePass("wlsb_pass")
        cp.SetKernel(&wk)
        cp.SetBindGroup(0, &wbg, &no_dyn)
        cp.Dispatch(1, 1, 1)
        cp.End()
        try enc.Submit()
    }
    var wout: [4]u32 = [0; 4]
    try wdev.ReadTyped(sys.io, &wb, 0, mut wout[..])
    // Wave size is >= 4 on all hardware; lanes 2 and 5 (when wave >= 6) or lane 2 (when wave == 4) have LSB == 2!
    Assert(wout[0] == 2)
    // BallotCount(all 1s) must equal WaveSize, never 128 on 32/64-lane GPUs!
    Assert(wout[1] == wout[2] && wout[2] >= 4)
}
