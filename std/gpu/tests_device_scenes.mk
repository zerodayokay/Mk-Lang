// Why: golden verification, cross-backend comparison, and tools/gpugolden
// share the exact same deterministic 64x64 render/compute scenes and pinning
// scenes so WARP, D3D12 hardware, and Vulkan produce comparable images.
//
// What: the 9 golden scene renderers (triangle, indexed_textured_quad,
// depth_cubes, instancing, msaa_resolve, blending, mip_chain, depth_sample,
// compute_post), the 2 pinning scenes (CW/CCW back-face culling and nonzero
// base_vertex/first_instance IDs), and adapter-selection helpers.
//
// How: renders each 64x64 Rgba8Unorm scene using tests_shaders.mk SPIR-V +
// DXIL blobs, reads back tight RGBA8 pixels into std.image.Image, and uses
// SampleLevel-only lookups with anisotropy 1.

import std.fs
import std.image
import std.rt

const GoldenSceneCount: int = 9
const GoldenWidth: int = 64
const GoldenHeight: int = 64

GoldenSceneName(idx: int): str {
    return match idx {
        0 { "triangle" }
        1 { "indexed_textured_quad" }
        2 { "depth_cubes" }
        3 { "instancing" }
        4 { "msaa_resolve" }
        5 { "blending" }
        6 { "mip_chain" }
        7 { "depth_sample" }
        _ { "compute_post" }
    }
}

RequestedGpuAdapter(): str {
    match rt.Env("MK_GPU_ADAPTER") {
        some(v) { return v }
        none { return "" }
    }
}

HasNonSoftwareDx(a: &Arena, io: Io): bool {
    if Target.os != Os.Windows {
        return false
    }
    ads := Adapters(a, io, Backend.D3d12) else return false
    for i in 0..ads.Len() {
        if ads[i].kind != AdapterKind.Software {
            return true
        }
    }
    return false
}

HasVulkanAdapter(a: &Arena, io: Io): bool {
    ads := Adapters(a, io, Backend.Vulkan) else return false
    return ads.Len() > 0
}

OpenDeviceForKind(heap: &Heap, io: Io, kind: str, dbg: DebugMode): Error!Device from heap {
    var o := DefaultDeviceOptions
    o.debug = dbg
    if kind.Eq(&"warp") {
        if Target.os != Os.Windows {
            fail Unsupported
        }
        o.backend = Backend.D3d12
        o.software = true
        return try Open(heap, io, o)
    }
    if kind.Eq(&"d3d12") {
        if Target.os != Os.Windows {
            fail Unsupported
        }
        o.backend = Backend.D3d12
        o.software = false
        return try Open(heap, io, o)
    }
    if kind.Eq(&"vulkan") {
        o.backend = Backend.Vulkan
        o.software = false
        o.debug = if dbg == DebugMode.Strict { DebugMode.Validate } else { dbg }
        return try Open(heap, io, o)
    }
    fail Unsupported
}

ActiveAdapterKind(a: &Arena, io: Io): ?str {
    req := RequestedGpuAdapter()
    if req.Eq(&"warp") {
        return if Target.os == Os.Windows { some("warp") } else { none }
    }
    if req.Eq(&"d3d12") {
        return if HasNonSoftwareDx(a, io) { some("d3d12") } else { none }
    }
    if req.Eq(&"vulkan") {
        return if HasVulkanAdapter(a, io) { some("vulkan") } else { none }
    }
    if Target.os == Os.Windows {
        return some("warp")
    }
    if HasVulkanAdapter(a, io) {
        return some("vulkan")
    }
    return none
}

// OpenStrict opens adapter id on its backend with features, and with the debug
// or validation layer when it is installed.
OpenStrict(
    sys: &System,
    heap: &Heap,
    id: AdapterId,
    features: Features,
): Error!Device from heap {
    var o := DefaultDeviceOptions
    o.backend = id.backend
    o.adapter = some(id)
    o.features = features
    o.debug = DebugMode.Strict
    return Open(heap, sys.io, o) else e {
        match e {
            Missing(feature) {
                if feature != Feature.DebugLayer {
                    fail e
                }
            }
            _ { fail e }
        }
        _ = sys.Print("note: no validation layer, this runs unchecked\n") else {}
        o.debug = DebugMode.Off
        return try Open(heap, sys.io, o)
    }
}

// AdaptersWith lists the adapters that a test of an optional feature runs on:
// every adapter matching the selected kind that advertises the feature. The
// test skips when it is empty.
AdaptersWith(sys: &System, has: fn(&Features): bool): List[AdapterInfo] from sys.arena {
    var out := List[AdapterInfo].New(sys.arena)
    kind := ActiveAdapterKind(sys.arena, sys.io) else { "" }
    if kind.Eq(&"vulkan") {
        all := Adapters(sys.arena, sys.io, Backend.Vulkan) else { List[AdapterInfo].New(sys.arena) }
        for i in 0..all.Len() {
            if has(&all[i].features) {
                out.Push(all[i]) else {}
            }
        }
    } else if kind.Eq(&"d3d12") || kind.Eq(&"warp") {
        want_sw := kind.Eq(&"warp")
        all := Adapters(sys.arena, sys.io, Backend.D3d12) else { List[AdapterInfo].New(sys.arena) }
        for i in 0..all.Len() {
            is_sw := all[i].kind == AdapterKind.Software
            if is_sw == want_sw && has(&all[i].features) {
                out.Push(all[i]) else {}
            }
        }
    }
    if out.Len() == 0 {
        _ = sys.Print("skip: no adapter with the feature available\n") else {}
    }
    return out
}

DevWriteU16(dst: mut []u8, idx: int, v: u16) {
    o := idx * 2
    dst[o] = Trunc[u8](v & 0xFF)
    dst[o + 1] = Trunc[u8]((v >> 8) & 0xFF)
}

DevImageFromPixels(a: &Arena, w: int, h: int, px: []u8): OutOfMemory!image.Image from a {
    var copy := try a.Slice[u8](px.Len())
    (mut copy[..]).CopyFrom(px)
    return image.Image(width: w, height: h, pixels: image.Pixels.Rgba8, data: copy[..])
}

DevNewRtTex(dev: mut Device, w: int, h: int, mips: int, samples: int, lbl: str): Error!Texture {
    var td := DefaultTextureDesc
    td.width = w
    td.height = h
    td.mips = mips
    td.samples = samples
    td.usage = TextureUsage(
        copy_src: samples == 1,
        copy_dst: true,
        sampled: samples == 1,
        render_target: true,
        storage: false,
        sealed: 0,
    )
    td.label = lbl
    return try dev.NewTexture(td)
}

DevReadImage(
    a: &Arena,
    io: Io,
    dev: mut Device,
    tex: &Texture,
    w: int,
    h: int,
): Error!image.Image from a {
    px := try dev.ReadTexture(
        a,
        io,
        TextureRegion(texture: tex, mip: 0, layer: 0, x: 0, y: 0, aspect: Aspect.All),
        Extent(width: w, height: h, layers: 1),
    )
    return try DevImageFromPixels(a, w, h, px)
}

DevWriteQuadVertsPosUv(dst: mut []u8, x0: f32, y0: f32, x1: f32, y1: f32) {
    // 4 vertices: (x0,y0, 0,1), (x1,y0, 1,1), (x0,y1, 0,0), (x1,y1, 1,0)
    vals: [16]f32 = [x0, y0, 0.0, 1.0, x1, y0, 1.0, 1.0, x0, y1, 0.0, 0.0, x1, y1, 1.0, 0.0]
    for i in 0..16 {
        WriteLeF32(dst, i, vals[i])
    }
}

DevWriteFullQuad6(dst: mut []u8) {
    vals: [12]f32 = [-1.0, -1.0, 1.0, -1.0, -1.0, 1.0, 1.0, -1.0, 1.0, 1.0, -1.0, 1.0]
    for i in 0..12 {
        WriteLeF32(dst, i, vals[i])
    }
}

RenderSceneTriangle(
    a: &Arena,
    io: Io,
    dev: mut Device,
    rt: &Texture,
    rt_v: &TextureView,
): Error!image.Image from a {
    vs := try LoadShaderPair(a, dev, TriVsSpirvZ, TriVsDxilZ, Stage.Vertex, "VsMain", "g_tri_vs")
    defer vs.Close(dev)
    ps := try LoadShaderPair(a, dev, TriPsSpirvZ, TriPsDxilZ, Stage.Fragment, "PsMain", "g_tri_ps")
    defer ps.Close(dev)
    var empty_bgls: [0]&BindGroupLayout = []
    pl := try dev.NewPipelineLayout(&empty_bgls, 0, "g_tri_pl")
    defer pl.Close(dev)
    tgts := [ColorOf(TextureFormat.Rgba8Unorm)]
    var pd := DefaultRenderPipeline
    pd.targets = &tgts
    pipe := try dev.NewRenderPipeline(io, &pl, &vs, some(&ps), pd)
    defer pipe.Close(dev)

    var enc := try dev.Encoder("g_tri_enc")
    onerr enc.Abandon()
    cols := [ColorAttachment(
        target: rt_v,
        resolve: none,
        load: Load.Clear(r: 0.05, g: 0.05, b: 0.1, a: 1.0),
        store: Store.Store,
    )]
    var rp := enc.RenderPass(&PassDesc(colors: &cols, depth: none, label: "g_tri"))
    rp.SetPipeline(&pipe)
    rp.Draw(3, 1, 0, 0)
    rp.End()
    try enc.Submit()
    return try DevReadImage(a, io, dev, rt, GoldenWidth, GoldenHeight)
}

RenderSceneIndexedTexturedQuad(
    a: &Arena,
    io: Io,
    dev: mut Device,
    rt: &Texture,
    rt_v: &TextureView,
): Error!image.Image from a {
    vs := try LoadShaderPair(
        a,
        dev,
        TexturedQuadVsSpirvZ,
        TexturedQuadVsDxilZ,
        Stage.Vertex,
        "VsMain",
        "g_itq_vs",
    )
    defer vs.Close(dev)
    ps := try LoadShaderPair(
        a,
        dev,
        TexturedQuadPsSpirvZ,
        TexturedQuadPsDxilZ,
        Stage.Fragment,
        "PsMain",
        "g_itq_ps",
    )
    defer ps.Close(dev)
    bgl := try dev.NewBindGroupLayout(&[
        LayoutEntry(binding: 0, visibility: Visibility(vertex: false, fragment: true, compute: false), kind: BindingKind.Uniform(dynamic: false, min_size: 16)),
        LayoutEntry(binding: 1, visibility: Visibility(vertex: false, fragment: true, compute: false), kind: BindingKind.Texture(sample: SampleType.Float, dimension: ViewDimension.D2, multisampled: false)),
        LayoutEntry(binding: 2, visibility: Visibility(vertex: false, fragment: true, compute: false), kind: BindingKind.Sampler(comparison: false)),
    ], "g_itq_bgl")
    defer bgl.Close(dev)
    pl := try dev.NewPipelineLayout(&[&bgl], 0, "g_itq_pl")
    defer pl.Close(dev)
    attrs := [
        VertexAttribute(location: 0, format: VertexFormat.Float32x2, offset: 0),
        VertexAttribute(location: 1, format: VertexFormat.Float32x2, offset: 8),
    ]
    vls := [VertexLayout(stride: 16, step: StepMode.Vertex, attributes: &attrs)]
    tgts := [ColorOf(TextureFormat.Rgba8Unorm)]
    var pd := DefaultRenderPipeline
    pd.vertex_layouts = &vls
    pd.targets = &tgts
    pipe := try dev.NewRenderPipeline(io, &pl, &vs, some(&ps), pd)
    defer pipe.Close(dev)

    var src_td := DefaultTextureDesc
    src_td.width = 8
    src_td.height = 8
    src_tex := try dev.NewTexture(src_td)
    defer src_tex.Close(dev)
    var src_px := try a.Slice[u8](8 * 8 * 4)
    for y in 0..8 {
        for x in 0..8 {
            o := (y * 8 + x) * 4
            even := ((x + y) & 1) == 0
            src_px[o] = if even { 240 } else { 40 }
            src_px[o + 1] = Trunc[u8](x * 32)
            src_px[o + 2] = Trunc[u8](y * 32)
            src_px[o + 3] = 255
        }
    }
    try dev.WriteTexture(
        TextureRegion(texture: &src_tex, mip: 0, layer: 0, x: 0, y: 0, aspect: Aspect.All),
        src_px[..],
        Extent(width: 8, height: 8, layers: 1),
    )
    src_v := try dev.NewView(&src_tex, DefaultViewDesc)
    defer src_v.Close(dev)

    var sd := DefaultSamplerDesc
    sd.min = Filter.Nearest
    sd.mag = Filter.Nearest
    sd.mip = Filter.Nearest
    smp := try dev.NewSampler(sd)
    defer smp.Close(dev)

    var vu := NoBufferUsage
    vu.vertex = true
    vu.copy_dst = true
    vb := try dev.NewBuffer(64, vu, "g_itq_vb")
    defer vb.Close(dev)
    var vbytes := try a.Slice[u8](64)
    DevWriteQuadVertsPosUv(mut vbytes[..], -0.75, -0.75, 0.75, 0.75)
    try dev.WriteBuffer(&vb, 0, vbytes[..])

    var iu := NoBufferUsage
    iu.index = true
    iu.copy_dst = true
    ib := try dev.NewBuffer(16, iu, "g_itq_ib")
    defer ib.Close(dev)
    var ibytes := try a.Slice[u8](12)
    idxs: [6]u16 = [0, 1, 2, 2, 1, 3]
    for i in 0..6 {
        DevWriteU16(mut ibytes[..], i, idxs[i])
    }
    try dev.WriteBuffer(&ib, 0, ibytes[..])

    var uu := NoBufferUsage
    uu.uniform = true
    uu.copy_dst = true
    ub := try dev.NewBuffer(256, uu, "g_itq_ub")
    defer ub.Close(dev)
    var ubytes := try a.Slice[u8](16)
    WriteLeF32(mut ubytes[..], 0, 1.0)
    WriteLeF32(mut ubytes[..], 1, 0.9)
    WriteLeF32(mut ubytes[..], 2, 0.8)
    WriteLeF32(mut ubytes[..], 3, 1.0)
    try dev.WriteBuffer(&ub, 0, ubytes[..])

    bg := try dev.NewBindGroup(&bgl, &[
        BindEntry(binding: 0, bound: Bound.Buffer(b: &ub, offset: 0, size: 16)),
        BindEntry(binding: 1, bound: Bound.View(v: &src_v)),
        BindEntry(binding: 2, bound: Bound.Sampler(s: &smp)),
    ], "g_itq_bg")
    defer bg.Close(dev)

    var no_dyn: [0]u32 = []
    var enc := try dev.Encoder("g_itq_enc")
    onerr enc.Abandon()
    cols := [ColorAttachment(
        target: rt_v,
        resolve: none,
        load: Load.Clear(r: 0.1, g: 0.1, b: 0.2, a: 1.0),
        store: Store.Store,
    )]
    var rp := enc.RenderPass(&PassDesc(colors: &cols, depth: none, label: "g_itq"))
    rp.SetPipeline(&pipe)
    rp.SetBindGroup(0, &bg, &no_dyn)
    rp.SetVertexBuffer(0, &vb, 0)
    rp.SetIndexBuffer(&ib, IndexFormat.Uint16, 0)
    rp.DrawIndexed(6, 1, 0, 0, 0)
    rp.End()
    try enc.Submit()
    return try DevReadImage(a, io, dev, rt, GoldenWidth, GoldenHeight)
}

RenderSceneDepthCubes(
    a: &Arena,
    io: Io,
    dev: mut Device,
    rt: &Texture,
    rt_v: &TextureView,
): Error!image.Image from a {
    var dd := DefaultTextureDesc
    dd.format = TextureFormat.Depth32Float
    dd.width = GoldenWidth
    dd.height = GoldenHeight
    dd.usage = TextureUsage(
        copy_src: false,
        copy_dst: false,
        sampled: true,
        render_target: true,
        storage: false,
        sealed: 0,
    )
    dtex := try dev.NewTexture(dd)
    defer dtex.Close(dev)
    var dv_d := DefaultViewDesc
    dv_d.aspect = Aspect.Depth
    dv := try dev.NewView(&dtex, dv_d)
    defer dv.Close(dev)

    vs := try LoadShaderPair(
        a,
        dev,
        DepthCubeVsSpirvZ,
        DepthCubeVsDxilZ,
        Stage.Vertex,
        "VsMain",
        "g_dc_vs",
    )
    defer vs.Close(dev)
    ps := try LoadShaderPair(
        a,
        dev,
        DepthCubePsSpirvZ,
        DepthCubePsDxilZ,
        Stage.Fragment,
        "PsMain",
        "g_dc_ps",
    )
    defer ps.Close(dev)
    bgl := try dev.NewBindGroupLayout(&[
        LayoutEntry(binding: 0, visibility: Visibility(vertex: true, fragment: false, compute: false), kind: BindingKind.Uniform(dynamic: false, min_size: 64)),
    ], "g_dc_bgl")
    defer bgl.Close(dev)
    pl := try dev.NewPipelineLayout(&[&bgl], 16, "g_dc_pl")
    defer pl.Close(dev)
    attrs := [
        VertexAttribute(location: 0, format: VertexFormat.Float32x3, offset: 0),
        VertexAttribute(location: 1, format: VertexFormat.Float32x3, offset: 12),
    ]
    vls := [VertexLayout(stride: 24, step: StepMode.Vertex, attributes: &attrs)]
    tgts := [ColorOf(TextureFormat.Rgba8Unorm)]
    var pd := DefaultRenderPipeline
    pd.vertex_layouts = &vls
    pd.targets = &tgts
    pd.depth = some(DepthOf(TextureFormat.Depth32Float, Compare.Less))
    pipe := try dev.NewRenderPipeline(io, &pl, &vs, some(&ps), pd)
    defer pipe.Close(dev)

    var vu := NoBufferUsage
    vu.vertex = true
    vu.copy_dst = true
    vb := try dev.NewBuffer(12 * 24, vu, "g_dc_vb")
    defer vb.Close(dev)
    var vbytes := try a.Slice[u8](12 * 24)
    // Quad A: slopes in X from z=0.2 (left) to z=0.8 (right), red-orange.
    // Quad B: slopes in X from z=0.8 (left) to z=0.2 (right), green-cyan -> crosses Quad A at x=0!
    xs: [6]f32 = [-0.8, 0.8, -0.8, 0.8, 0.8, -0.8]
    ys: [6]f32 = [-0.8, -0.8, 0.8, -0.8, 0.8, 0.8]
    for vi in 0..6 {
        za: f32 = if xs[vi] < 0.0 { 0.2 } else { 0.8 }
        zb: f32 = if xs[vi] < 0.0 { 0.8 } else { 0.2 }
        o1 := vi * 6
        WriteLeF32(mut vbytes[..], o1, xs[vi])
        WriteLeF32(mut vbytes[..], o1 + 1, ys[vi])
        WriteLeF32(mut vbytes[..], o1 + 2, za)
        WriteLeF32(mut vbytes[..], o1 + 3, 0.9)
        WriteLeF32(mut vbytes[..], o1 + 4, 0.2)
        WriteLeF32(mut vbytes[..], o1 + 5, 0.1)

        o2 := (6 + vi) * 6
        WriteLeF32(mut vbytes[..], o2, xs[vi])
        WriteLeF32(mut vbytes[..], o2 + 1, ys[vi] * 0.7)
        WriteLeF32(mut vbytes[..], o2 + 2, zb)
        WriteLeF32(mut vbytes[..], o2 + 3, 0.1)
        WriteLeF32(mut vbytes[..], o2 + 4, 0.85)
        WriteLeF32(mut vbytes[..], o2 + 5, 0.6)
    }
    try dev.WriteBuffer(&vb, 0, vbytes[..])

    var uu := NoBufferUsage
    uu.uniform = true
    uu.copy_dst = true
    ub := try dev.NewBuffer(256, uu, "g_dc_ub")
    defer ub.Close(dev)
    var mvp := try a.Slice[u8](64)
    WriteLeF32(mut mvp[..], 0, 1.0)
    WriteLeF32(mut mvp[..], 5, 1.0)
    WriteLeF32(mut mvp[..], 10, 1.0)
    WriteLeF32(mut mvp[..], 15, 1.0)
    try dev.WriteBuffer(&ub, 0, mvp[..])
    bg := try dev.NewBindGroup(
        &bgl,
        &[BindEntry(binding: 0, bound: Bound.Buffer(b: &ub, offset: 0, size: 64))],
        "g_dc_bg",
    )
    defer bg.Close(dev)

    var imm := try a.Slice[u8](16)
    for k in 0..4 {
        WriteLeF32(mut imm[..], k, 1.0)
    }
    var no_dyn: [0]u32 = []
    var enc := try dev.Encoder("g_dc_enc")
    onerr enc.Abandon()
    cols := [ColorAttachment(
        target: rt_v,
        resolve: none,
        load: Load.Clear(r: 0.05, g: 0.05, b: 0.1, a: 1.0),
        store: Store.Store,
    )]
    da := DepthAttachment(
        target: &dv,
        depth_load: LoadDepth.Clear(depth: 1.0),
        depth_store: Store.Store,
        stencil_load: LoadStencil.DontCare,
        stencil_store: Store.Discard,
        read_only: false,
    )
    var rp := enc.RenderPass(&PassDesc(colors: &cols, depth: some(da), label: "g_dc"))
    rp.SetPipeline(&pipe)
    rp.SetBindGroup(0, &bg, &no_dyn)
    rp.SetImmediates(0, imm[..])
    rp.SetVertexBuffer(0, &vb, 0)
    rp.Draw(6, 1, 0, 0)
    rp.Draw(6, 1, 6, 0)
    rp.End()
    try enc.Submit()
    return try DevReadImage(a, io, dev, rt, GoldenWidth, GoldenHeight)
}

RenderSceneInstancing(
    a: &Arena,
    io: Io,
    dev: mut Device,
    rt: &Texture,
    rt_v: &TextureView,
): Error!image.Image from a {
    vs := try LoadShaderPair(
        a,
        dev,
        InstancedVsSpirvZ,
        InstancedVsDxilZ,
        Stage.Vertex,
        "VsMain",
        "g_in_vs",
    )
    defer vs.Close(dev)
    ps := try LoadShaderPair(
        a,
        dev,
        InstancedPsSpirvZ,
        InstancedPsDxilZ,
        Stage.Fragment,
        "PsMain",
        "g_in_ps",
    )
    defer ps.Close(dev)
    bgl := try dev.NewBindGroupLayout(&[
        LayoutEntry(binding: 0, visibility: Visibility(vertex: true, fragment: false, compute: false), kind: BindingKind.Storage(read_only: true, min_size: 16, stride: 16)),
    ], "g_in_bgl")
    defer bgl.Close(dev)
    pl := try dev.NewPipelineLayout(&[&bgl], 0, "g_in_pl")
    defer pl.Close(dev)
    tgts := [ColorOf(TextureFormat.Rgba8Unorm)]
    var pd := DefaultRenderPipeline
    pd.targets = &tgts
    pd.topology = Topology.TriangleStrip
    pipe := try dev.NewRenderPipeline(io, &pl, &vs, some(&ps), pd)
    defer pipe.Close(dev)

    var su := NoBufferUsage
    su.storage = true
    su.copy_dst = true
    sb := try dev.NewBuffer(256, su, "g_in_sb")
    defer sb.Close(dev)
    var sdata := try a.Slice[u8](256)
    for row in 0..4 {
        for col in 0..4 {
            idx := row * 4 + col
            cx := -0.6 + Cast[f32](col) * 0.4
            cy := -0.6 + Cast[f32](row) * 0.4
            bval := Cast[f32](idx) / 15.0
            WriteLeF32(mut sdata[..], idx * 4, cx)
            WriteLeF32(mut sdata[..], idx * 4 + 1, cy)
            WriteLeF32(mut sdata[..], idx * 4 + 2, bval)
            WriteLeF32(mut sdata[..], idx * 4 + 3, 1.0)
        }
    }
    try dev.WriteBuffer(&sb, 0, sdata[..])
    bg := try dev.NewBindGroup(
        &bgl,
        &[BindEntry(binding: 0, bound: Bound.Buffer(b: &sb, offset: 0, size: 256))],
        "g_in_bg",
    )
    defer bg.Close(dev)

    var no_dyn: [0]u32 = []
    var enc := try dev.Encoder("g_in_enc")
    onerr enc.Abandon()
    cols := [ColorAttachment(
        target: rt_v,
        resolve: none,
        load: Load.Clear(r: 0.0, g: 0.0, b: 0.0, a: 1.0),
        store: Store.Store,
    )]
    var rp := enc.RenderPass(&PassDesc(colors: &cols, depth: none, label: "g_in"))
    rp.SetPipeline(&pipe)
    rp.SetBindGroup(0, &bg, &no_dyn)
    rp.Draw(4, 16, 0, 0)
    rp.End()
    try enc.Submit()
    return try DevReadImage(a, io, dev, rt, GoldenWidth, GoldenHeight)
}

RenderSceneMsaaResolve(
    a: &Arena,
    io: Io,
    dev: mut Device,
    rt: &Texture,
    rt_v: &TextureView,
): Error!image.Image from a {
    ms_tex := try DevNewRtTex(dev, GoldenWidth, GoldenHeight, 1, 4, "g_ms_tex")
    defer ms_tex.Close(dev)
    ms_v := try dev.NewView(&ms_tex, DefaultViewDesc)
    defer ms_v.Close(dev)

    vs := try LoadShaderPair(a, dev, TriVsSpirvZ, TriVsDxilZ, Stage.Vertex, "VsMain", "g_ms_vs")
    defer vs.Close(dev)
    ps := try LoadShaderPair(a, dev, TriPsSpirvZ, TriPsDxilZ, Stage.Fragment, "PsMain", "g_ms_ps")
    defer ps.Close(dev)
    var empty_bgls: [0]&BindGroupLayout = []
    pl := try dev.NewPipelineLayout(&empty_bgls, 0, "g_ms_pl")
    defer pl.Close(dev)
    tgts := [ColorOf(TextureFormat.Rgba8Unorm)]
    var pd := DefaultRenderPipeline
    pd.targets = &tgts
    pd.samples = 4
    pipe := try dev.NewRenderPipeline(io, &pl, &vs, some(&ps), pd)
    defer pipe.Close(dev)

    var enc := try dev.Encoder("g_ms_enc")
    onerr enc.Abandon()
    cols := [ColorAttachment(
        target: &ms_v,
        resolve: some(rt_v),
        load: Load.Clear(r: 0.05, g: 0.05, b: 0.1, a: 1.0),
        store: Store.Discard,
    )]
    var rp := enc.RenderPass(&PassDesc(colors: &cols, depth: none, label: "g_ms"))
    rp.SetPipeline(&pipe)
    rp.Draw(3, 1, 0, 0)
    rp.End()
    try enc.Submit()
    return try DevReadImage(a, io, dev, rt, GoldenWidth, GoldenHeight)
}

RenderSceneBlending(
    a: &Arena,
    io: Io,
    dev: mut Device,
    rt: &Texture,
    rt_v: &TextureView,
): Error!image.Image from a {
    vs := try LoadShaderPair(
        a,
        dev,
        BlendMsaaVsSpirvZ,
        BlendMsaaVsDxilZ,
        Stage.Vertex,
        "VsMain",
        "g_bl_vs",
    )
    defer vs.Close(dev)
    ps := try LoadShaderPair(
        a,
        dev,
        BlendMsaaPsSpirvZ,
        BlendMsaaPsDxilZ,
        Stage.Fragment,
        "PsMain",
        "g_bl_ps",
    )
    defer ps.Close(dev)
    var empty_bgls: [0]&BindGroupLayout = []
    pl := try dev.NewPipelineLayout(&empty_bgls, 16, "g_bl_pl")
    defer pl.Close(dev)
    attrs := [VertexAttribute(location: 0, format: VertexFormat.Float32x2, offset: 0)]
    vls := [VertexLayout(stride: 8, step: StepMode.Vertex, attributes: &attrs)]
    tgts := [ColorTarget(
        format: TextureFormat.Rgba8Unorm,
        blend: some(BlendOver),
        write: WriteAll,
        sealed: 0,
    )]
    var pd := DefaultRenderPipeline
    pd.vertex_layouts = &vls
    pd.targets = &tgts
    pipe := try dev.NewRenderPipeline(io, &pl, &vs, some(&ps), pd)
    defer pipe.Close(dev)

    var vu := NoBufferUsage
    vu.vertex = true
    vu.copy_dst = true
    vb := try dev.NewBuffer(48, vu, "g_bl_vb")
    defer vb.Close(dev)
    var vbytes := try a.Slice[u8](48)
    DevWriteFullQuad6(mut vbytes[..])
    try dev.WriteBuffer(&vb, 0, vbytes[..])

    var imm := try a.Slice[u8](16)
    var enc := try dev.Encoder("g_bl_enc")
    onerr enc.Abandon()
    cols := [ColorAttachment(
        target: rt_v,
        resolve: none,
        load: Load.Clear(r: 0.1, g: 0.2, b: 0.3, a: 1.0),
        store: Store.Store,
    )]
    var rp := enc.RenderPass(&PassDesc(colors: &cols, depth: none, label: "g_bl"))
    rp.SetPipeline(&pipe)
    rp.SetVertexBuffer(0, &vb, 0)

    WriteLeF32(mut imm[..], 0, 0.5)
    WriteLeF32(mut imm[..], 1, 0.0)
    WriteLeF32(mut imm[..], 2, 0.0)
    WriteLeF32(mut imm[..], 3, 0.5)
    rp.SetImmediates(0, imm[..])
    rp.SetViewport(4.0, 4.0, 40.0, 40.0, 0.0, 1.0)
    rp.Draw(6, 1, 0, 0)

    WriteLeF32(mut imm[..], 0, 0.0)
    WriteLeF32(mut imm[..], 1, 0.5)
    WriteLeF32(mut imm[..], 2, 0.0)
    WriteLeF32(mut imm[..], 3, 0.5)
    rp.SetImmediates(0, imm[..])
    rp.SetViewport(20.0, 12.0, 40.0, 40.0, 0.0, 1.0)
    rp.Draw(6, 1, 0, 0)

    WriteLeF32(mut imm[..], 0, 0.0)
    WriteLeF32(mut imm[..], 1, 0.0)
    WriteLeF32(mut imm[..], 2, 0.5)
    WriteLeF32(mut imm[..], 3, 0.5)
    rp.SetImmediates(0, imm[..])
    rp.SetViewport(12.0, 20.0, 40.0, 40.0, 0.0, 1.0)
    rp.Draw(6, 1, 0, 0)

    rp.End()
    try enc.Submit()
    return try DevReadImage(a, io, dev, rt, GoldenWidth, GoldenHeight)
}

RenderGoldenScene(a: &Arena, io: Io, dev: mut Device, idx: int): Error!image.Image from a {
    rt := try DevNewRtTex(dev, GoldenWidth, GoldenHeight, 1, 1, "g_rt")
    defer rt.Close(dev)
    rt_v := try dev.NewView(&rt, DefaultViewDesc)
    defer rt_v.Close(dev)

    return match idx {
        0 { try RenderSceneTriangle(a, io, dev, &rt, &rt_v) }
        1 { try RenderSceneIndexedTexturedQuad(a, io, dev, &rt, &rt_v) }
        2 { try RenderSceneDepthCubes(a, io, dev, &rt, &rt_v) }
        3 { try RenderSceneInstancing(a, io, dev, &rt, &rt_v) }
        4 { try RenderSceneMsaaResolve(a, io, dev, &rt, &rt_v) }
        5 { try RenderSceneBlending(a, io, dev, &rt, &rt_v) }
        6 { try RenderSceneMipChain(a, io, dev, &rt, &rt_v) }
        7 { try RenderSceneDepthSample(a, io, dev, &rt, &rt_v) }
        _ { try RenderSceneComputePost(a, io, dev, &rt, &rt_v) }
    }
}

test "gpu dump warp goldens" (sys: &System) {
    out_dir := match rt.Env("MK_GPU_DUMP_GOLDENS") {
        some(d) { d }
        none {
            _ = sys.Print("skip: MK_GPU_DUMP_GOLDENS not set\n") else {}
            return
        }
    }
    if Target.os != Os.Windows {
        _ = sys.Print("skip: requires Windows WARP\n") else {}
        return
    }
    var dev := try OpenDeviceForKind(sys.heap, sys.io, "warp", DebugMode.Strict)
    defer AssertCleanLeaks(sys, dev)

    for i in 0..GoldenSceneCount {
        img := try RenderGoldenScene(sys.arena, sys.io, mut dev, i)
        png := try image.EncodePng(sys.arena, img)
        name := GoldenSceneName(i)
        path := try sys.arena.Fmt("{d}/{n}.png", (d: out_dir, n: name))
        try fs.WriteAll(sys.io, path, png)
    }
}
