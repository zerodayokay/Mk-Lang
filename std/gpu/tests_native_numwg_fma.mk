// Why: gpu.NumWorkgroups (via automatic b1, space8 root-constant injection on
// D3D12 for both Dispatch and DispatchIndirect) and guaranteed single-rounding
// IEEE-754 binary32 gpu.PreciseFma must match CPU semantics bit-for-bit across
// D3D12, Vulkan, and WARP with zero leaks and zero D3D12 Debug Layer errors.
//
// What: live GPU tests verifying NumWorkgroups (direct Dispatch with and
// without Immediate, same-PipelineLayout switching between NumWorkgroups and
// non-NumWorkgroups pipelines, GPU-written and CPU-uploaded DispatchIndirect
// including nonzero byte offsets) and exhaustive bit-exact PreciseFma vectors.
//
// How: uses ActiveAdapterKind + OpenNativeDevice + AssertCleanLeaks so running
// MK_GPU_ADAPTER={d3d12,vulkan,warp} mk test --std=std.gpu exercises all three.

// ============================================================================
// 1. gpu.NumWorkgroups: Dispatch, same-layout switching, and DispatchIndirect
// ============================================================================

struct NumWgImm {
    tag: u32
}

shader compute(4, 1, 1) NativeNumWgDirectCs(
    wg: WorkgroupId,
    lid: LocalIndex,
    nw: NumWorkgroups,
    out: StorageMut[0, 0, Vec4u],
    imm: Immediate[NumWgImm],
) {
    if lid.value != 0 {
        return
    }
    flat := (wg.xyz.z * nw.xyz.y + wg.xyz.y) * nw.xyz.x + wg.xyz.x
    out[flat] = V4u(nw.xyz.x, nw.xyz.y, nw.xyz.z, imm.Get().tag + flat)
}

shader compute(4, 1, 1) NativeNumWgPlainCs(
    wg: WorkgroupId,
    lid: LocalIndex,
    out: StorageMut[0, 0, Vec4u],
    imm: Immediate[NumWgImm],
) {
    if lid.value != 0 {
        return
    }
    out[24 + wg.xyz.x] = V4u(0xCAFE, wg.xyz.x, wg.xyz.y, imm.Get().tag)
}

shader compute(1, 1, 1) NativeNumWgOnlyCs(
    nw: NumWorkgroups,
    out: StorageMut[0, 0, Vec4u],
) {
    out[0] = V4u(nw.xyz.x, nw.xyz.y, nw.xyz.z, 77)
}

shader compute(1, 1, 1) NativeNumWgWriteIndirectCs(
    args: StorageMut[0, 0, DispatchIndirectArgs],
) {
    args[0] = DispatchIndirectArgs(x: 4, y: 3, z: 2)
    args[1] = DispatchIndirectArgs(x: 2, y: 5, z: 1)
}

shader compute(1, 1, 1) NativeNumWgIndirectCs(
    wg: WorkgroupId,
    nw: NumWorkgroups,
    out: StorageMut[0, 0, Vec4u],
    imm: Immediate[NumWgImm],
) {
    flat := (wg.xyz.z * nw.xyz.y + wg.xyz.y) * nw.xyz.x + wg.xyz.x
    encoded_wg := wg.xyz.x + (wg.xyz.y << 8) + (wg.xyz.z << 16)
    out[imm.Get().tag + flat] = V4u(nw.xyz.x, nw.xyz.y, nw.xyz.z, encoded_wg)
}

test "native numwg: SPIR-V reflection, Dispatch, same-layout switching, and DispatchIndirect" (sys: &System) {
    cs_dir := ShaderOf(NativeNumWgDirectCs)
    cs_plain := ShaderOf(NativeNumWgPlainCs)
    cs_only := ShaderOf(NativeNumWgOnlyCs)
    cs_wr_ind := ShaderOf(NativeNumWgWriteIndirectCs)
    cs_ind := ShaderOf(NativeNumWgIndirectCs)

    // Verify SPIR-V BuiltIn NumWorkgroups (24) reflection detection.
    {
        a := sys.heap.Alloc()
        r_dir := try ReflectSpirv(a, cs_dir.code.spirv, Stage.Compute, cs_dir.entry)
        defer r_dir.Free(a)
        Assert(r_dir.uses_num_workgroups)
        r_plain := try ReflectSpirv(a, cs_plain.code.spirv, Stage.Compute, cs_plain.entry)
        defer r_plain.Free(a)
        Assert(!r_plain.uses_num_workgroups)
        r_only := try ReflectSpirv(a, cs_only.code.spirv, Stage.Compute, cs_only.entry)
        defer r_only.Free(a)
        Assert(r_only.uses_num_workgroups)
    }

    kind := ActiveAdapterKind(sys.arena, sys.io) else return
    var dev := (try OpenNativeDevice(sys.arena, sys.heap, sys.io, kind, NoFeatures)) else return
    defer AssertCleanLeaks(sys, dev)

    vis_cs := Visibility(vertex: false, fragment: false, compute: true)
    var su := NoBufferUsage
    su.storage = true
    su.copy_src = true
    su.copy_dst = true
    var no_dyn: [0]u32 = []

    // --- Part A: Direct Dispatch(3, 2, 4) + shared PipelineLayout switching ---
    bgl_dir := try dev.NewBindGroupLayoutFrom(&cs_dir, 0, vis_cs, "numwg_dir_bgl")
    defer bgl_dir.Close(mut dev)
    pl_shared := try dev.NewPipelineLayout(&[&bgl_dir], 4, "numwg_shared_pl")
    defer pl_shared.Close(mut dev)
    sh_dir := try dev.NewShaderFrom(&cs_dir, "numwg_dir_sh")
    defer sh_dir.Close(mut dev)
    sh_plain := try dev.NewShaderFrom(&cs_plain, "numwg_plain_sh")
    defer sh_plain.Close(mut dev)
    pipe_plain := try dev.NewComputePipeline(sys.io, &pl_shared, &sh_plain, "numwg_plain_pipe")
    defer pipe_plain.Close(mut dev)
    pipe_dir := try dev.NewComputePipeline(sys.io, &pl_shared, &sh_dir, "numwg_dir_pipe")
    defer pipe_dir.Close(mut dev)

    out_dir := try dev.NewTypedBuffer[Vec4u](28, su, "numwg_dir_out")
    defer out_dir.Close(mut dev)
    bg_dir := try dev.NewBindGroup(&bgl_dir, &[
        BindEntry(binding: 0, bound: out_dir.Bound()),
    ], "numwg_dir_bg")
    defer bg_dir.Close(mut dev)

    // Switch plain -> numwg -> plain sharing ONE PipelineLayout inside ONE pass
    // without re-binding group 0 or immediates (tests root-sig switch re-dirty).
    imm_a := NumWgImm(tag: 1000)
    imm_b := NumWgImm(tag: 2000)
    {
        var enc := try dev.Encoder("numwg_dir_enc")
        onerr enc.Abandon()
        {
            var cp := enc.ComputePass("numwg_dir_pass")
            cp.SetPipeline(&pipe_plain)
            cp.SetBindGroup(0, &bg_dir, &no_dyn)
            cp.SetImmediateTyped(&imm_a)
            cp.Dispatch(2, 1, 1)
            cp.SetPipeline(&pipe_dir)
            cp.Dispatch(3, 2, 4)
            cp.SetPipeline(&pipe_plain)
            cp.SetImmediateTyped(&imm_b)
            cp.Dispatch(1, 1, 1)
            cp.End()
        }
        try enc.Submit()
    }
    var got_dir: [28]Vec4u = [V4u(0, 0, 0, 0); 28]
    try dev.ReadTyped(sys.io, &out_dir, 0, mut got_dir[..])
    for z in 0..4 {
        for y in 0..2 {
            for x in 0..3 {
                flat := (z * 2 + y) * 3 + x
                v := got_dir[flat]
                Assert(v.x == 3 && v.y == 2 && v.z == 4 && v.w == Trunc[u32](1000 + flat))
            }
        }
    }
    Assert(got_dir[24].x == 0xCAFE && got_dir[24].y == 0 && got_dir[24].w == 2000)
    Assert(got_dir[25].x == 0xCAFE && got_dir[25].y == 1 && got_dir[25].w == 1000)

    // --- Part B: NumWorkgroups-only shader (no Immediate, no other stage inputs) ---
    bgl_only := try dev.NewBindGroupLayoutFrom(&cs_only, 0, vis_cs, "numwg_only_bgl")
    defer bgl_only.Close(mut dev)
    k_only := try dev.NewKernel(sys.io, &cs_only, &[&bgl_only], "numwg_only_k")
    defer k_only.Close(mut dev)
    out_only := try dev.NewTypedBuffer[Vec4u](1, su, "numwg_only_out")
    defer out_only.Close(mut dev)
    bg_only := try dev.NewBindGroup(&bgl_only, &[
        BindEntry(binding: 0, bound: out_only.Bound()),
    ], "numwg_only_bg")
    defer bg_only.Close(mut dev)
    {
        var enc := try dev.Encoder("numwg_only_enc")
        onerr enc.Abandon()
        {
            var cp := enc.ComputePass("numwg_only_pass")
            cp.SetKernel(&k_only)
            cp.SetBindGroup(0, &bg_only, &no_dyn)
            cp.Dispatch(5, 3, 2)
            cp.End()
        }
        try enc.Submit()
    }
    var got_only: [1]Vec4u = [V4u(0, 0, 0, 0)]
    try dev.ReadTyped(sys.io, &out_only, 0, mut got_only[..])
    Assert(got_only[0].x == 5 && got_only[0].y == 3 && got_only[0].z == 2 && got_only[0].w == 77)

    // --- Part C: GPU-written DispatchIndirect (two calls, offset 0 and offset 12) ---
    bgl_wr := try dev.NewBindGroupLayoutFrom(&cs_wr_ind, 0, vis_cs, "numwg_wr_bgl")
    defer bgl_wr.Close(mut dev)
    k_wr := try dev.NewKernel(sys.io, &cs_wr_ind, &[&bgl_wr], "numwg_wr_k")
    defer k_wr.Close(mut dev)

    bgl_ind := try dev.NewBindGroupLayoutFrom(&cs_ind, 0, vis_cs, "numwg_ind_bgl")
    defer bgl_ind.Close(mut dev)
    kern_ind := try dev.NewKernel(sys.io, &cs_ind, &[&bgl_ind], "numwg_ind_k")
    defer kern_ind.Close(mut dev)

    var iu := NoBufferUsage
    iu.storage = true
    iu.indirect = true
    ind_buf := try dev.NewTypedBuffer[DispatchIndirectArgs](2, iu, "numwg_ind_args")
    defer ind_buf.Close(mut dev)

    out_ind := try dev.NewTypedBuffer[Vec4u](64, su, "numwg_ind_out")
    defer out_ind.Close(mut dev)

    bg_wr := try dev.NewBindGroup(&bgl_wr, &[
        BindEntry(binding: 0, bound: ind_buf.Bound()),
    ], "numwg_wr_bg")
    defer bg_wr.Close(mut dev)
    bg_ind := try dev.NewBindGroup(&bgl_ind, &[
        BindEntry(binding: 0, bound: out_ind.Bound()),
    ], "numwg_ind_bg")
    defer bg_ind.Close(mut dev)

    imm0 := NumWgImm(tag: 0)
    imm32 := NumWgImm(tag: 32)
    {
        var enc := try dev.Encoder("numwg_ind_enc")
        onerr enc.Abandon()
        {
            var cp1 := enc.ComputePass("numwg_write_args")
            cp1.SetKernel(&k_wr)
            cp1.SetBindGroup(0, &bg_wr, &no_dyn)
            cp1.Dispatch(1, 1, 1)
            cp1.End()
        }
        {
            var cp2 := enc.ComputePass("numwg_run_indirect")
            cp2.SetKernel(&kern_ind)
            cp2.SetBindGroup(0, &bg_ind, &no_dyn)
            cp2.SetImmediateTyped(&imm0)
            cp2.DispatchIndirect(ind_buf.Buffer(), 0)
            cp2.SetImmediateTyped(&imm32)
            cp2.DispatchIndirect(ind_buf.Buffer(), 12)
            cp2.End()
        }
        try enc.Submit()
    }
    var got_ind: [64]Vec4u = [V4u(0, 0, 0, 0); 64]
    try dev.ReadTyped(sys.io, &out_ind, 0, mut got_ind[..])
    for z in 0..2 {
        for y in 0..3 {
            for x in 0..4 {
                flat := (z * 3 + y) * 4 + x
                v := got_ind[flat]
                want_wg := Trunc[u32](x + (y << 8) + (z << 16))
                Assert(v.x == 4 && v.y == 3 && v.z == 2 && v.w == want_wg)
            }
        }
    }
    for y in 0..5 {
        for x in 0..2 {
            flat := y * 2 + x
            v := got_ind[32 + flat]
            want_wg := Trunc[u32](x + (y << 8))
            Assert(v.x == 2 && v.y == 5 && v.z == 1 && v.w == want_wg)
        }
    }

    // --- Part D: CPU-uploaded indirect buffer (no copy_src usage bit) ---
    var cpu_iu := NoBufferUsage
    cpu_iu.indirect = true
    cpu_ind := try dev.UploadTyped(
        &[DispatchIndirectArgs(x: 3, y: 2, z: 2)],
        cpu_iu,
        "numwg_cpu_ind",
    )
    defer cpu_ind.Close(mut dev)
    imm48 := NumWgImm(tag: 48)
    {
        var enc := try dev.Encoder("numwg_cpu_ind_enc")
        onerr enc.Abandon()
        {
            var cp := enc.ComputePass("numwg_cpu_ind_pass")
            cp.SetKernel(&kern_ind)
            cp.SetBindGroup(0, &bg_ind, &no_dyn)
            cp.SetImmediateTyped(&imm48)
            cp.DispatchIndirect(cpu_ind.Buffer(), 0)
            cp.End()
        }
        try enc.Submit()
    }
    try dev.ReadTyped(sys.io, &out_ind, 48, mut got_ind[48..60])
    for z in 0..2 {
        for y in 0..2 {
            for x in 0..3 {
                flat := (z * 2 + y) * 3 + x
                v := got_ind[48 + flat]
                want_wg := Trunc[u32](x + (y << 8) + (z << 16))
                Assert(v.x == 3 && v.y == 2 && v.z == 2 && v.w == want_wg)
            }
        }
    }
}

// ============================================================================
// 2. Guaranteed Single-Rounding IEEE-754 binary32 gpu.PreciseFma
// ============================================================================

struct FmaCase {
    a: u32
    b: u32
    c: u32
    pad: u32
}

shader compute(64, 1, 1) NativePreciseFmaCs(
    gid: GlobalId,
    cases: Storage[0, 0, FmaCase],
    out_bits: StorageMut[0, 1, u32],
) {
    i := gid.X()
    if i >= cases.Len() {
        return
    }
    k := cases[i]
    r := PreciseFma(BitsToF32(k.a), BitsToF32(k.b), BitsToF32(k.c))
    out_bits[i] = F32ToBits(r)
}

FmaVec(a: u32, b: u32, c: u32): FmaCase {
    return FmaCase(a, b, c, pad: 0)
}

test "native fma: bit-exact IEEE-754 single-rounding gpu.PreciseFma CPU vs GPU" (sys: &System) {
    // Exhaustive IEEE-754 binary32 FMA test vectors:
    cases := [
        // 1. Exact 48-bit cancellation (fails under double-rounded mad / a*b+c)
        // (1 + 2^-23) * (1 - 2^-23) - 1.0 == -2^-46 (0xA8800000)
        FmaVec(0x3F800001, 0x3F7FFFFE, 0xBF800000),
        // (1 + 2^-23) * (1 + 2^-23) - (1 + 2^-22) == +2^-46 (0x28800000)
        FmaVec(0x3F800001, 0x3F800001, 0xBF800002),
        // Exact cancellation to +0.0 (never -0.0 in round-to-nearest-even)
        FmaVec(0x3FC00000, 0x40000000, 0xC0400000), // 1.5 * 2.0 - 3.0 == +0.0
        FmaVec(0xBFC00000, 0x40000000, 0x40400000), // -1.5 * 2.0 + 3.0 == +0.0
        FmaVec(0x80800000, 0x3F000000, 0x00400000), // -2^-126 * 0.5 + 2^-127 == +0.0

        // 2. Double-rounding traps (where fl(a*b) + c gives the WRONG bit!)
        // Trap A: a*b = 0.5 - 2^-47 < 0.5, c = 2^23 + 1 (odd).
        // True FMA = 2^23 + 1.5 - 2^-47 -> rounds DOWN to 0x4B000001.
        // Double-rounded fl(a*b) = 0.5 -> tie rounds UP to 0x4B000002!
        FmaVec(0x3F800001, 0x3EFFFFFE, 0x4B000001),
        // Trap B: a*b = -1.0 + 2^-46, c = 2^24 + 2 (ULP=2).
        // True FMA = 2^24 + 1.0 + 2^-46 -> rounds UP to 0x4B800001.
        // Double-rounded fl(a*b) = -1.0 -> tie rounds DOWN to even 0x4B800000!
        FmaVec(0xBF800001, 0x3F7FFFFE, 0x4B800001),
        // Trap C: exact midpoint ties (even down, odd up)
        FmaVec(0x3F800000, 0x3F800000, 0x33800000), // 1.0 * 1.0 + 2^-24 -> 1.0 (even down)
        FmaVec(0x3F800001, 0x3F800000, 0x33800000), // (1+2^-23)*1 + 2^-24 -> 1+2^-22 (odd up)
        FmaVec(0x3F800000, 0x3F800000, 0xB3000000), // 1.0 * 1.0 - 2^-25 -> 1.0 (even up)
        FmaVec(0x3F800000, 0x3F800000, 0xB3000001), // 1.0 - (2^-25 + 2^-48) -> 1-2^-24 (strictly below)
        FmaVec(0x3F800001, 0x3F800001, 0xB3800000), // (1+2^-23)^2 - 2^-24
        FmaVec(0x3FFFFFFF, 0x3FFFFFFF, 0xBF800000), // (2-2^-23)^2 - 1

        // 3. Intermediate overflow (a*b > FLT_MAX, yet a*b+c is finite!)
        FmaVec(0x7F000000, 0x40000000, 0xFF000000), // 2^127 * 2.0 - 2^127 == 2^127
        FmaVec(0x7F000000, 0xC0000000, 0x7F000000), // 2^127 * -2.0 + 2^127 == -2^127
        FmaVec(0x7F7FFFFF, 0x40000000, 0xFF7FFFFF), // FLT_MAX * 2.0 - FLT_MAX == FLT_MAX
        FmaVec(0x7F7FFFFF, 0x3FC00000, 0xFF000000), // FLT_MAX * 1.5 - 2^127 (finite!)
        FmaVec(0x71800000, 0x71800000, 0xF1800000), // 2^100 * 2^100 - 2^100 == +Inf
        FmaVec(0x71800000, 0xF1800000, 0x71800000), // 2^100 * -2^100 + 2^100 == -Inf
        // Overflow boundary tie: FLT_MAX + 2^103 (exact half-ULP -> +Inf)
        FmaVec(0x7F7FFFFF, 0x3F800000, 0x73000000),
        // Overflow boundary just below half-ULP: FLT_MAX + (2^103 - 2^79) -> FLT_MAX
        FmaVec(0x7F7FFFFF, 0x3F800000, 0x72FFFFFF),

        // 4. Intermediate underflow & subnormal inputs/outputs
        FmaVec(0x0D800000, 0x0D800000, 0x00000001), // 2^-100 * 2^-100 + 2^-149 == 2^-149
        FmaVec(0x0D800000, 0x0D800000, 0x00000000), // 2^-100 * 2^-100 + 0 == +0.0
        FmaVec(0x8D800000, 0x0D800000, 0x00000000), // -2^-100 * 2^-100 + 0 == -0.0
        FmaVec(0x0D800000, 0x27000000, 0x00000000), // 2^-100 * 2^-49 + 0 == 2^-149
        FmaVec(0x00000001, 0x3F000000, 0x00000000), // 2^-149 * 0.5 + 0 == +0.0 (tie to even)
        FmaVec(0x00000001, 0x3F000001, 0x00000000), // 2^-149 * (0.5+2^-24) + 0 == 2^-149
        FmaVec(0x00000001, 0x3FC00000, 0x00000000), // 2^-149 * 1.5 + 0 == 2*2^-149 (tie to even)
        FmaVec(0x00000001, 0x40200000, 0x00000000), // 2^-149 * 2.5 + 0 == 2*2^-149 (tie to even)
        FmaVec(0x00000001, 0x40600000, 0x00000000), // 2^-149 * 3.5 + 0 == 4*2^-149 (tie to even)
        FmaVec(0x007FFFFF, 0x3F800000, 0x00000001), // max_subnormal + 2^-149 == min_normal
        FmaVec(0x00000003, 0x40000000, 0x00000001), // 3*2^-149 * 2 + 2^-149 == 7*2^-149
        FmaVec(0x00000000, 0x3F800000, 0x00000001), // 0 * 1 + min_subnormal == min_subnormal

        // 5. Signed zeros
        FmaVec(0x00000000, 0x00000000, 0x00000000), // +0 * +0 + +0 == +0
        FmaVec(0x00000000, 0x00000000, 0x80000000), // +0 * +0 + -0 == +0
        FmaVec(0x80000000, 0x00000000, 0x80000000), // -0 * +0 + -0 == -0
        FmaVec(0x00000000, 0x80000000, 0x80000000), // +0 * -0 + -0 == -0
        FmaVec(0x00000000, 0x80000000, 0x00000000), // +0 * -0 + +0 == +0
        FmaVec(0x80000000, 0x80000000, 0x80000000), // -0 * -0 + -0 == +0
        FmaVec(0xBF800000, 0x00000000, 0x80000000), // -1 * +0 + -0 == -0
        FmaVec(0x3F800000, 0x00000000, 0x80000000), // +1 * +0 + -0 == +0

        // 6. +-Inf and NaN propagation
        FmaVec(0x7F800000, 0x40000000, 0xBF800000), // +Inf * 2 - 1 == +Inf
        FmaVec(0xFF800000, 0x40000000, 0x3F800000), // -Inf * 2 + 1 == -Inf
        FmaVec(0x7F800000, 0xC0000000, 0x3F800000), // +Inf * -2 + 1 == -Inf
        FmaVec(0x3F800000, 0x40000000, 0x7F800000), // 1 * 2 + +Inf == +Inf
        FmaVec(0x3F800000, 0x40000000, 0xFF800000), // 1 * 2 + -Inf == -Inf
        FmaVec(0x7F800000, 0x3F800000, 0x7F800000), // +Inf * 1 + +Inf == +Inf
        FmaVec(0xFF800000, 0x3F800000, 0xFF800000), // -Inf * 1 + -Inf == -Inf
        FmaVec(0x7F800000, 0x00000000, 0x3F800000), // +Inf * 0 + 1 == NaN
        FmaVec(0x00000000, 0xFF800000, 0x00000000), // 0 * -Inf + 0 == NaN
        FmaVec(0x7F800000, 0x3F800000, 0xFF800000), // +Inf * 1 + -Inf == NaN
        FmaVec(0xFF800000, 0x3F800000, 0x7F800000), // -Inf * 1 + +Inf == NaN
        FmaVec(0x7FC00000, 0x3F800000, 0x40000000), // NaN * 1 + 2 == NaN
        FmaVec(0x3F800000, 0x7FC00001, 0x40000000), // 1 * NaN + 2 == NaN
        FmaVec(0x3F800000, 0x40000000, 0xFFC00000), // 1 * 2 + -NaN == NaN
    ]

    // Sanity-check key CPU PreciseFma anchor bits before running on GPU.
    Assert(F32ToBits(PreciseFma(
        BitsToF32(0x3F800001),
        BitsToF32(0x3F7FFFFE),
        BitsToF32(0xBF800000),
    )) == 0xA8800000)
    Assert(F32ToBits(PreciseFma(
        BitsToF32(0x3F800001),
        BitsToF32(0x3EFFFFFE),
        BitsToF32(0x4B000001),
    )) == 0x4B000001)
    Assert(F32ToBits(PreciseFma(
        BitsToF32(0xBF800001),
        BitsToF32(0x3F7FFFFE),
        BitsToF32(0x4B800001),
    )) == 0x4B800001)
    Assert(F32ToBits(PreciseFma(
        BitsToF32(0x7F000000),
        BitsToF32(0x40000000),
        BitsToF32(0xFF000000),
    )) == 0x7F000000)

    kind := ActiveAdapterKind(sys.arena, sys.io) else return
    cs := ShaderOf(NativePreciseFmaCs)
    var dev := (try OpenNativeDevice(sys.arena, sys.heap, sys.io, kind, NoFeatures)) else return
    defer AssertCleanLeaks(sys, dev)

    vis_cs := Visibility(vertex: false, fragment: false, compute: true)
    bgl := try dev.NewBindGroupLayoutFrom(&cs, 0, vis_cs, "pfma_bgl")
    defer bgl.Close(mut dev)
    k := try dev.NewKernel(sys.io, &cs, &[&bgl], "pfma_k")
    defer k.Close(mut dev)

    var su := NoBufferUsage
    su.storage = true
    su.copy_src = true
    su.copy_dst = true
    in_buf := try dev.UploadTyped(cases[..], su, "pfma_in")
    defer in_buf.Close(mut dev)
    out_buf := try dev.NewTypedBuffer[u32](cases.Len(), su, "pfma_out")
    defer out_buf.Close(mut dev)
    bg := try dev.NewBindGroup(&bgl, &[
        BindEntry(binding: 0, bound: in_buf.Bound()),
        BindEntry(binding: 1, bound: out_buf.Bound()),
    ], "pfma_bg")
    defer bg.Close(mut dev)

    var no_dyn: [0]u32 = []
    {
        var enc := try dev.Encoder("pfma_enc")
        onerr enc.Abandon()
        {
            var cp := enc.ComputePass("pfma_pass")
            cp.SetKernel(&k)
            cp.SetBindGroup(0, &bg, &no_dyn)
            cp.DispatchFor(&k, cases.Len(), 1, 1)
            cp.End()
        }
        try enc.Submit()
    }
    var got: [64]u32 = [0; 64]
    try dev.ReadTyped(sys.io, &out_buf, 0, mut got[0..cases.Len()])
    var mismatches := 0
    for i in 0..cases.Len() {
        c := cases[i]
        want_f := PreciseFma(BitsToF32(c.a), BitsToF32(c.b), BitsToF32(c.c))
        want_b := F32ToBits(want_f)
        got_b := got[i]
        if IsNan(want_f) {
            if !IsNan(BitsToF32(got_b)) {
                _ = sys.Print(
                    "PreciseFma NaN mismatch at #{i} ({k}): a={a} b={b} c={c} got={g} want=NaN\n",
                    (i, k: kind, a: c.a, b: c.b, c: c.c, g: got_b),
                ) else {}
                mismatches += 1
            }
        } else if got_b != want_b {
            _ = sys.Print(
                "PreciseFma mismatch at #{i} ({k}): a={a} b={b} c={c} got={g} want={w}\n",
                (i, k: kind, a: c.a, b: c.b, c: c.c, g: got_b, w: want_b),
            ) else {}
            mismatches += 1
        }
    }
    Assert(mismatches == 0)
}

// ============================================================================
// 3. Adversarial runtime regression tests (#527, #1008, binding size limits)
// ============================================================================

shader compute(1, 1, 1) NativeNumWgReadIndirectCs(
    wg: WorkgroupId,
    nw: NumWorkgroups,
    args_ro: Storage[0, 0, DispatchIndirectArgs],
    out: StorageMut[0, 1, Vec4u],
) {
    if wg.xyz.x == 0 && wg.xyz.y == 0 && wg.xyz.z == 0 {
        a := args_ro[0]
        out[0] = V4u(nw.xyz.x, nw.xyz.y, nw.xyz.z, a.x + a.y * 16 + a.z * 256)
    }
}

shader compute(1, 1, 1) NativePlainReadIndirectCs(
    wg: WorkgroupId,
    args_ro: Storage[0, 0, DispatchIndirectArgs],
    out: StorageMut[0, 1, Vec4u],
) {
    if wg.xyz.x == 0 && wg.xyz.y == 0 && wg.xyz.z == 0 {
        a := args_ro[0]
        out[1] = V4u(a.x, a.y, a.z, 0x55AA)
    }
}

test "native numwg: DispatchIndirect followed by ind_buf write (#527) and dual read-only Storage+Indirect (#1008)" (sys: &System) {
    kind := ActiveAdapterKind(sys.arena, sys.io) else return
    var dev := (try OpenNativeDevice(sys.arena, sys.heap, sys.io, kind, NoFeatures)) else return
    defer AssertCleanLeaks(sys, dev)

    cs_only := ShaderOf(NativeNumWgOnlyCs)
    cs_wr := ShaderOf(NativeNumWgWriteIndirectCs)
    cs_nw_rd := ShaderOf(NativeNumWgReadIndirectCs)
    cs_pl_rd := ShaderOf(NativePlainReadIndirectCs)

    vis_cs := Visibility(vertex: false, fragment: false, compute: true)
    bgl_only := try dev.NewBindGroupLayoutFrom(&cs_only, 0, vis_cs, "nw527_bgl_only")
    defer bgl_only.Close(mut dev)
    k_only := try dev.NewKernel(sys.io, &cs_only, &[&bgl_only], "nw527_k_only")
    defer k_only.Close(mut dev)

    bgl_wr := try dev.NewBindGroupLayoutFrom(&cs_wr, 0, vis_cs, "nw527_bgl_wr")
    defer bgl_wr.Close(mut dev)
    k_wr := try dev.NewKernel(sys.io, &cs_wr, &[&bgl_wr], "nw527_k_wr")
    defer k_wr.Close(mut dev)

    bgl_rd := try dev.NewBindGroupLayoutFrom(&cs_nw_rd, 0, vis_cs, "nw527_bgl_rd")
    defer bgl_rd.Close(mut dev)
    k_nw_rd := try dev.NewKernel(sys.io, &cs_nw_rd, &[&bgl_rd], "nw527_k_nw_rd")
    defer k_nw_rd.Close(mut dev)
    k_pl_rd := try dev.NewKernel(sys.io, &cs_pl_rd, &[&bgl_rd], "nw527_k_pl_rd")
    defer k_pl_rd.Close(mut dev)

    var iu := NoBufferUsage
    iu.storage = true
    iu.indirect = true
    iu.copy_src = true
    iu.copy_dst = true
    ind_buf := try dev.NewTypedBuffer[DispatchIndirectArgs](2, iu, "nw527_ind")
    defer ind_buf.Close(mut dev)
    src_args := [DispatchIndirectArgs(x: 7, y: 1, z: 1), DispatchIndirectArgs(x: 1, y: 1, z: 1)]
    src_buf := try dev.UploadTyped(&src_args, iu, "nw527_src")
    defer src_buf.Close(mut dev)

    var su := NoBufferUsage
    su.storage = true
    su.copy_src = true
    su.copy_dst = true
    out_only := try dev.NewTypedBuffer[Vec4u](1, su, "nw527_out_only")
    defer out_only.Close(mut dev)
    out_rd := try dev.NewTypedBuffer[Vec4u](2, su, "nw527_out_rd")
    defer out_rd.Close(mut dev)

    bg_only := try dev.NewBindGroup(&bgl_only, &[
        BindEntry(binding: 0, bound: out_only.Bound()),
    ], "nw527_bg_only")
    defer bg_only.Close(mut dev)
    bg_wr := try dev.NewBindGroup(&bgl_wr, &[
        BindEntry(binding: 0, bound: ind_buf.Bound()),
    ], "nw527_bg_wr")
    defer bg_wr.Close(mut dev)
    bg_rd := try dev.NewBindGroup(&bgl_rd, &[
        BindEntry(binding: 0, bound: ind_buf.Bound()),
        BindEntry(binding: 1, bound: out_rd.Bound()),
    ], "nw527_bg_rd")
    defer bg_rd.Close(mut dev)

    var no_dyn: [0]u32 = []

    // Case A (#527): Sub 1 initializes ind_buf (decays to COMMON before Sub 2).
    // Sub 2 dispatches NumWorkgroups indirectly via ind_buf, then writes ind_buf
    // via CopyBuffer in the SAME encoder.
    init_args := [DispatchIndirectArgs(x: 2, y: 1, z: 1)]
    try dev.WriteTyped(&ind_buf, 0, &init_args)
    try dev.WaitIdle(sys.io)
    {
        var enc := try dev.Encoder("nw527_enc")
        onerr enc.Abandon()
        {
            var cp := enc.ComputePass("nw527_pass")
            cp.SetKernel(&k_only)
            cp.SetBindGroup(0, &bg_only, &no_dyn)
            cp.DispatchIndirect(ind_buf.Buffer(), 0)
            cp.End()
        }
        enc.CopyBuffer(src_buf.Buffer(), 0, ind_buf.Buffer(), 0, 12)
        try enc.Submit()
    }
    var got_only: [1]Vec4u = [V4u(0, 0, 0, 0)]
    try dev.ReadTyped(sys.io, &out_only, 0, mut got_only[..])
    Assert(got_only[0].x == 2 && got_only[0].y == 1 && got_only[0].z == 1 && got_only[0].w == 77)
    var got_ind_after: [1]DispatchIndirectArgs = [DispatchIndirectArgs(x: 0, y: 0, z: 0)]
    try dev.ReadTyped(sys.io, &ind_buf, 0, mut got_ind_after[..])
    Assert(got_ind_after[0].x == 7 && got_ind_after[0].y == 1 && got_ind_after[0].z == 1)

    // Case B (#1008): Pass 1 writes ind_buf (UAV, buf.written = true), then
    // Pass 2 binds ind_buf as read-only Storage AND dispatches indirectly via
    // ind_buf (both NumWorkgroups and plain shaders) in the SAME encoder!
    {
        var enc := try dev.Encoder("nw1008_enc")
        onerr enc.Abandon()
        {
            var cp1 := enc.ComputePass("nw1008_wr")
            cp1.SetKernel(&k_wr)
            cp1.SetBindGroup(0, &bg_wr, &no_dyn)
            cp1.Dispatch(1, 1, 1)
            cp1.End()
        }
        {
            var cp2 := enc.ComputePass("nw1008_rd")
            cp2.SetKernel(&k_nw_rd)
            cp2.SetBindGroup(0, &bg_rd, &no_dyn)
            cp2.DispatchIndirect(ind_buf.Buffer(), 0)
            cp2.SetKernel(&k_pl_rd)
            cp2.SetBindGroup(0, &bg_rd, &no_dyn)
            cp2.DispatchIndirect(ind_buf.Buffer(), 0)
            cp2.End()
        }
        try enc.Submit()
    }
    var got_rd: [2]Vec4u = [V4u(0, 0, 0, 0); 2]
    try dev.ReadTyped(sys.io, &out_rd, 0, mut got_rd[..])
    Assert(got_rd[0].x == 4 && got_rd[0].y == 3 && got_rd[0].z == 2 && got_rd[0].w == 4 + 3 * 16 + 2 * 256)
    Assert(got_rd[1].x == 4 && got_rd[1].y == 3 && got_rd[1].z == 2 && got_rd[1].w == 0x55AA)
}

test "native numwg: NewBindGroup enforces max_uniform_binding and max_storage_binding" (sys: &System) {
    kind := ActiveAdapterKind(sys.arena, sys.io) else return
    var dev := (try OpenNativeDevice(sys.arena, sys.heap, sys.io, kind, NoFeatures)) else return
    defer AssertCleanLeaks(sys, dev)

    lim := dev.Limits()
    vis_cs := Visibility(vertex: false, fragment: false, compute: true)
    bgl_u := try dev.NewBindGroupLayout(&[
        LayoutEntry(
            binding: 0,
            visibility: vis_cs,
            kind: BindingKind.Uniform(dynamic: false, min_size: 256),
        ),
    ], "lim_ubgl")
    defer bgl_u.Close(mut dev)

    var uu := NoBufferUsage
    uu.uniform = true
    uu.copy_dst = true
    big_u := try dev.NewBuffer(lim.max_uniform_binding * 2, uu, "lim_big_u")
    defer big_u.Close(mut dev)

    // Exact max_uniform_binding succeeds.
    ok_bg := try dev.NewBindGroup(&bgl_u, &[
        BindEntry(binding: 0, bound: Bound.Buffer(b: &big_u, offset: 0, size: lim.max_uniform_binding)),
    ], "lim_ok_u")
    ok_bg.Close(mut dev)

    // Binding past max_uniform_binding fails cleanly with Invalid(LimitExceeded, at: 0).
    var u_refused := false
    bad_u := dev.NewBindGroup(&bgl_u, &[
        BindEntry(
            binding: 0,
            bound: Bound.Buffer(b: &big_u, offset: 0, size: lim.max_uniform_binding * 2),
        ),
    ], "lim_bad_u") else e {
        CheckInvalidAt(e, Misuse.LimitExceeded, 0)
        u_refused = true
        try dev.NewBindGroup(&bgl_u, &[
            BindEntry(binding: 0, bound: Bound.Buffer(b: &big_u, offset: 0, size: 256)),
        ], "lim_fallback_u")
    }
    bad_u.Close(mut dev)
    Assert(u_refused)

    // When max_buffer_size > max_storage_binding (e.g. D3D12 2 GiB vs 128 MiB),
    // binding past max_storage_binding fails cleanly with Invalid(LimitExceeded, at: 0).
    if lim.max_buffer_size >= lim.max_storage_binding + 4096 {
        bgl_s := try dev.NewBindGroupLayout(&[
            LayoutEntry(
                binding: 0,
                visibility: vis_cs,
                kind: BindingKind.Storage(read_only: true, min_size: 16, stride: 4),
            ),
        ], "lim_sbgl")
        defer bgl_s.Close(mut dev)
        var su := NoBufferUsage
        su.storage = true
        su.copy_dst = true
        over_s := lim.max_storage_binding + 4096
        big_s := try dev.NewBuffer(over_s, su, "lim_big_s")
        defer big_s.Close(mut dev)
        var s_refused := false
        bad_s := dev.NewBindGroup(&bgl_s, &[
            BindEntry(binding: 0, bound: Bound.Buffer(b: &big_s, offset: 0, size: over_s)),
        ], "lim_bad_s") else e {
            CheckInvalidAt(e, Misuse.LimitExceeded, 0)
            s_refused = true
            try dev.NewBindGroup(&bgl_s, &[
                BindEntry(binding: 0, bound: Bound.Buffer(b: &big_s, offset: 0, size: 256)),
            ], "lim_fallback_s")
        }
        bad_s.Close(mut dev)
        Assert(s_refused)
    }
}
