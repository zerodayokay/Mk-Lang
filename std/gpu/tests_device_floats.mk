// Why: a driver may take infinities and NaN to be absent and answer a finite
// test with a constant, so a program needs to know where they are kept.
//
// What: the refusals of the reader, the stub and D3D12, and a kernel that
// tests quotients on a Vulkan adapter that keeps them.
//
// How: runs tools/gpushaders/hlsl/finite.hlsl, whose SPIR-V declares
// SignedZeroInfNanPreserve, on pairs whose quotients are known.

struct Quotient {
    a: f32
    b: f32
    said: u32
}

// What the kernel says: 1, 8 and 16 finite, each by another test, 2 infinite,
// 4 not a number, 32 below zero.
const Quotients: [7]Quotient = [
    Quotient(a: 1.0, b: 2.0, said: 25),
    Quotient(a: -1.0, b: 2.0, said: 57),
    Quotient(a: 1.0, b: 0.0, said: 2),
    Quotient(a: -1.0, b: 0.0, said: 34),
    Quotient(a: 1.0, b: -0.0, said: 34),
    Quotient(a: 0.0, b: 0.0, said: 4),
    Quotient(a: 3e38, b: 1e-30, said: 2),
]

// A compute module that declares SignedZeroInfNanPreserve for width bits.
InfNanModule(a: &Arena, width: u32): List[u8] from a {
    var m := List[u8].New(a)
    PushHeader(a, mut m, 0x00010600, 20)
    PushOp1(a, mut m, SpvOpCapability, 1)
    PushOp1(a, mut m, SpvOpCapability, SpvCapSignedZeroInfNanPreserve)
    PushOp(a, mut m, SpvOpEntryPoint, 5)
    PushWord(a, mut m, SpvExecGlCompute)
    PushWord(a, mut m, 1)
    PushStrWords(a, mut m, "main")
    PushOp3(a, mut m, SpvOpExecutionMode, 1, SpvModeSignedZeroInfNanPreserve, width)
    return m
}

test "spirv that keeps infinities: only for 32 bits" (sys: &System) {
    h := sys.heap.Alloc()
    m := InfNanModule(sys.arena, 32)
    refl := try ReflectSpirv(h, m.Items(), Stage.Compute, "main")
    defer refl.Free(h)
    Assert(refl.uses_inf_nan)
    half := InfNanModule(sys.arena, 16)
    ExpectBadSpirv(half.Items(), Misuse.BadShader)
}

ExpectNoInfNan(e: Error) {
    match e {
        Missing(feature) { Assert(feature == Feature.Float32InfNan) }
        _ { Assert(false) }
    }
}

test "a shader that keeps infinities needs the feature" (sys: &System) {
    m := InfNanModule(sys.arena, 32)
    code := ShaderCode(spirv: m.Items(), dxil: "".AsBytes())
    var o := DefaultDeviceOptions
    var without := try OpenStub(sys.heap, o)
    defer {
        Assert(without.Close(sys.io).native == 0)
    }
    var refused := false
    TryShader(mut without, code) else e {
        ExpectNoInfNan(e)
        refused = true
    }
    Assert(refused)
    o.features.float32_inf_nan = true
    var with_it := try OpenStub(sys.heap, o)
    defer {
        Assert(with_it.Close(sys.io).native == 0)
    }
    try TryShader(mut with_it, code)
}

TryShader(dev: mut Device, code: ShaderCode): Error!void {
    s := try dev.NewShader(code, Stage.Compute, "main", "keep")
    s.Close(dev)
}

test "device floats: infinities and NaN are kept where the adapter says so" (sys: &System) {
    kind := match SelectedKind(sys) {
        some(k) { k }
        none { return }
    }
    var o := DefaultDeviceOptions
    o.backend = if kind.Eq(&"vulkan") { Backend.Vulkan } else { Backend.D3d12 }
    o.debug = DebugMode.Validate
    o.features.float32_inf_nan = true
    all := try Adapters(sys.arena, sys.io, o.backend)
    for i in 0..all.Len() {
        o.adapter = some(all[i].id)
        if all[i].features.float32_inf_nan {
            var dev := try Open(sys.heap, sys.io, o)
            defer AssertCleanLeaks(sys, dev)
            try CheckQuotients(sys, mut dev)
        } else {
            got := Open(sys.heap, sys.io, o) else e {
                ExpectNoInfNan(e)
                continue
            }
            _ = got.Close(sys.io)
            Assert(false)
        }
    }
}

CheckQuotients(sys: &System, dev: mut Device): Error!void {
    cs := LoadShaderPair(
        sys.arena,
        dev,
        FiniteCsSpirvZ,
        FiniteCsDxilZ,
        Stage.Compute,
        "CsMain",
        "finite",
    ) else e fail e
    defer cs.Close(dev)
    n := Quotients.Len()
    bgl := try dev.NewBindGroupLayout(&[
        LayoutEntry(
            binding: 0,
            visibility: Visibility(vertex: false, fragment: false, compute: true),
            kind: BindingKind.Storage(read_only: true, min_size: n * 8, stride: 8),
        ),
        StorageEntry(1, false, n * 4),
    ], "finite")
    defer bgl.Close(dev)
    pl := try dev.NewPipelineLayout(&[&bgl], 0, "finite")
    defer pl.Close(dev)
    pipe := try dev.NewComputePipeline(sys.io, &pl, &cs, "finite")
    defer pipe.Close(dev)

    pairs := try NewStorageBuffer(dev, n * 8, "pairs")
    defer pairs.Close(dev)
    said := try NewStorageBuffer(dev, n * 4, "said")
    defer said.Close(dev)
    rb := try NewReadbackBuffer(dev, n * 4, "read")
    defer rb.Close(dev)
    var bytes: [56]u8 = [0; 56]
    for i in 0..n {
        WriteLeF32(mut bytes[..], 2 * i, Quotients[i].a)
        WriteLeF32(mut bytes[..], 2 * i + 1, Quotients[i].b)
    }
    try dev.WriteBuffer(&pairs, 0, bytes[..])
    bg := try dev.NewBindGroup(&bgl, &[
        BindEntry(binding: 0, bound: Bound.Buffer(b: &pairs, offset: 0, size: n * 8)),
        BindEntry(binding: 1, bound: Bound.Buffer(b: &said, offset: 0, size: n * 4)),
    ], "finite")
    defer bg.Close(dev)

    var no_dyn: [0]u32 = []
    var enc := try dev.Encoder("finite")
    onerr enc.Abandon()
    var cp := enc.ComputePass("finite")
    cp.SetPipeline(&pipe)
    cp.SetBindGroup(0, &bg, &no_dyn)
    cp.Dispatch(n, 1, 1)
    cp.End()
    enc.CopyBuffer(&said, 0, &rb, 0, n * 4)
    try enc.Submit()
    mr := try dev.MapRead(sys.io, &rb, 0, n * 4)
    var same := true
    for i in 0..n {
        got := ReadLeU32(mr.Bytes(), i)
        if got != Quotients[i].said {
            _ = sys.Print("quotient {i}: the kernel says {got}\n", (i, got)) else {}
            same = false
        }
    }
    mr.Unmap()
    Assert(same)
}
