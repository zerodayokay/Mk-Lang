// Why: midpoint rounding changes packed texels and material identifiers.
// What: compare CPU and shader results at and beside ties, including negative zero.
// How: form the inputs once on the host so division precision cannot mask a pack error.

gpu RoundedWords(x: f32): Vec4u {
    return Vec4u(
        x: F32ToBits(Round(x)),
        y: F32ToBits(RoundEven(x)),
        z: PackUnorm4x8(V4(x, 0.0, 0.0, 0.0)) | (PackSnorm4x8(V4(x, 0.0, 0.0, 0.0)) << 8),
        w: PackUnorm2x16(V2(x, 0.0)) | (PackSnorm2x16(V2(x, 0.0)) << 16),
    )
}

shader compute(
    64,
    1,
    1,
) NativeRoundCs(gid: GlobalId, src: Storage[0, 0, f32], dst: StorageMut[0, 1, Vec4u]) {
    i := gid.X()
    if i < src.Len() {
        dst[i] = RoundedWords(src[i])
    }
}

test "native gpu: halfway rounding and normalized texture packing" (sys: &System) {
    Assert(I32ToBits(-1) == 0xFFFFFFFF && BitsToI32(0x80000000) < 0)
    Assert(UnpackSnorm2x16(PackSnorm2x16(V2(-1.0, -1.0))).y == -1.0)
    Assert(UnpackSnorm4x8(PackSnorm4x8(V4(-1.0, 0.0, 0.0, -1.0))).x == -1.0)
    below := BitsToF32(0x3EFFFFFF)
    Assert(Round(below) == 0.0 && Round(2.5) == 3.0 && Round(-2.5) == -3.0)
    Assert(RoundEven(-2.5) == -2.0 && F32ToBits(Round(-below)) == 0x80000000)
    kind := ActiveAdapterKind(sys.arena, sys.io) else {
        _ = sys.Print("skip: no selected GPU adapter\n") else {}
        return
    }
    cs := ShaderOf(NativeRoundCs)
    var dev := (try OpenNativeDevice(sys.arena, sys.heap, sys.io, kind, NoFeatures)) else {
        _ = sys.Print("skip: no device with the required features and debug support\n") else {}
        return
    }
    defer AssertCleanLeaks(sys, dev)
    values: [12]f32 = [
        below, -below, 0.5, -0.5, 2.5, -2.5, 1.0, -1.0,
        0.5 / 255.0, -0.5 / 127.0, 0.5 / 65535.0, -0.5 / 32767.0,
    ]
    var usage := NoBufferUsage
    usage.storage = true
    usage.copy_src = true
    usage.copy_dst = true
    src := try dev.UploadTyped(&values, usage, "round_src")
    defer src.Close(mut dev)
    dst := try dev.NewTypedBuffer[Vec4u](values.Len(), usage, "round_dst")
    defer dst.Close(mut dev)
    vis := Visibility(vertex: false, fragment: false, compute: true)
    layout := try dev.NewBindGroupLayoutFrom(&cs, 0, vis, "round_layout")
    defer layout.Close(mut dev)
    kernel := try dev.NewKernel(sys.io, &cs, &[&layout], "round")
    defer kernel.Close(mut dev)
    bg := try dev.NewBindGroup(&layout, &[
        BindEntry(binding: 0, bound: src.Bound()),
        BindEntry(binding: 1, bound: dst.Bound()),
    ], "round_bind")
    defer bg.Close(mut dev)
    var enc := try dev.Encoder("round")
    onerr enc.Abandon()
    var cp := enc.ComputePass("round")
    cp.SetKernel(&kernel)
    var offsets: [0]u32 = []
    cp.SetBindGroup(0, &bg, &offsets)
    cp.DispatchFor(&kernel, values.Len(), 1, 1)
    cp.End()
    try enc.Submit()
    var got := try sys.arena.Slice[Vec4u](values.Len())
    try dev.ReadTyped(sys.io, &dst, 0, mut got[..])
    for i in 0..values.Len() {
        want := RoundedWords(values[i])
        Assert(got[i].x == want.x && got[i].y == want.y)
        Assert(got[i].z == want.z && got[i].w == want.w)
    }
}
