// Why: a device must stay correct past the happy path: after it is lost,
// across a long run of frames, around driver calls that may touch the
// floating-point environment, and at the edges of copies and dynamic
// offsets.
//
// What: on the adapter MK_GPU_ADAPTER selects: device loss (every call then
// fails DeviceLost, every Close releases, a new Open works); MXCSR unchanged
// across Open, pipeline creation, submission and present; no heap
// allocation across 1,000 recorded and submitted frames; WriteBuffer
// ordered against submissions; odd-size texture copies; a dynamic uniform
// offset at the last aligned position of its buffer; and buffers and
// textures at the adapter's size limits.
//
// How: Device.LoseAt loses the device at each of its points (D3D12 really
// removes it, Vulkan is told so or finds a jumped counter while its work runs
// on); the counting heap of std.gpu.dx counts
// every allocation the device makes; results are read back and compared
// with what was written.

import std.core
import std.gpu.dx
import std.rt
import std.runtime
import std.window

IsDeviceLost(e: Error): bool {
    return match e {
        DeviceLost(..) { true }
        _ { false }
    }
}

// SelectedKind is the adapter the run selects, printing the skip reason when
// there is none.
SelectedKind(sys: &System): ?str {
    return match ActiveAdapterKind(sys.arena, sys.io) {
        some(k) { some(k) }
        none {
            _ = sys.Print("skip: no GPU adapter available\n") else {}
            none
        }
    }
}

// SubmitClear records one ClearBuffer of b and submits it.
SubmitClear(dev: mut Device, b: &Buffer): Error!void {
    var enc := try dev.Encoder("clear")
    onerr enc.Abandon()
    enc.ClearBuffer(b, 0, 256)
    try enc.Submit()
}

// The Lost helpers each make one call and report whether it failed with
// DeviceLost; a call that succeeds releases what it made.
SubmitLost(dev: mut Device, b: &Buffer): bool {
    SubmitClear(dev, b) else e return IsDeviceLost(e)
    return false
}

NewBufferLost(dev: mut Device): bool {
    var u := NoBufferUsage
    u.storage = true
    nb := dev.NewBuffer(256, u, "after_loss") else e return IsDeviceLost(e)
    nb.Close(dev)
    return false
}

EncoderLost(dev: mut Device): bool {
    var enc := dev.Encoder("after_loss") else e return IsDeviceLost(e)
    enc.Abandon()
    return false
}

WaitIdleLost(dev: mut Device, io: Io): bool {
    dev.WaitIdle(io) else e return IsDeviceLost(e)
    return false
}

MapLost(dev: mut Device, io: Io, b: &Buffer): bool {
    m := dev.MapRead(io, b, 0, 256) else e return IsDeviceLost(e)
    m.Unmap()
    return false
}

// Loses dev at point, whose allocation, submission or wait is the first call
// to follow, and reports whether the loss was met there: by the call itself or,
// for a submission, by the next one.
LostAt(sys: &System, dev: mut Device, b: &Buffer, rb: &Buffer, point: LossPoint): Error!bool {
    // Work the GPU may still have when the device is lost.
    for _ in 0..4 {
        try SubmitClear(dev, b)
    }
    try dev.LoseAt(point)
    match point {
        .Allocation { return NewBufferLost(dev) }
        .Submit {
            at_submit := SubmitLost(dev, b)
            return at_submit || WaitIdleLost(dev, sys.io)
        }
        _ {
            var enc := try dev.Encoder("read")
            onerr enc.Abandon()
            enc.CopyBuffer(b, 0, rb, 0, 256)
            try enc.Submit()
            return MapLost(dev, sys.io, rb)
        }
    }
}

test "device loss: at allocation, submit and completion, then Close and a new Open" (sys: &System) {
    kind := match SelectedKind(sys) {
        some(k) { k }
        none { return }
    }
    for point in [LossPoint.Allocation, LossPoint.Submit, LossPoint.Completion] {
        var dev := try OpenDeviceForKind(sys.heap, sys.io, kind, DebugMode.Validate)
        onerr dev.Abandon(sys.io)
        b := try NewStorageBuffer(mut dev, 256, "loss_b")
        onerr b.Close(mut dev)
        rb := try NewReadbackBuffer(mut dev, 256, "loss_rb")
        onerr rb.Close(mut dev)
        Assert(try LostAt(sys, mut dev, &b, &rb, point))
        // Once a call has reported the loss, every call does.
        Assert(NewBufferLost(mut dev))
        Assert(EncoderLost(mut dev))
        Assert(SubmitLost(mut dev, &b))
        Assert(WaitIdleLost(mut dev, sys.io))
        Assert(MapLost(mut dev, sys.io, &rb))
        b.Close(mut dev)
        rb.Close(mut dev)
        vulkan := dev.Backend() == Backend.Vulkan
        l := dev.Close(sys.io)
        Assert(l.native == 0)
        // Close waited for the work a device told to be lost still had.
        Assert(!vulkan || l.errors == 0)

        var again := try OpenDeviceForKind(sys.heap, sys.io, kind, DebugMode.Validate)
        onerr again.Abandon(sys.io)
        b2 := try NewStorageBuffer(mut again, 256, "reopen_b")
        onerr b2.Close(mut again)
        try SubmitClear(mut again, &b2)
        try again.WaitIdle(sys.io)
        b2.Close(mut again)
        AssertCleanLeaks(sys, again)
    }
}

// PresentLoop shows n cleared frames on sc; false when the window is
// hidden and nothing can be shown.
PresentLoop(io: Io, dev: mut Device, sc: mut Swapchain, n: int): Error!bool {
    var shown := 0
    for _ in 0..n * 4 {
        if shown == n {
            break
        }
        match try dev.Acquire(io, sc) {
            .Ready(frame) {
                onerr frame.Abandon()
                var enc := try dev.Encoder("present")
                onerr enc.Abandon()
                cols := [ColorAttachment(
                    target: frame.View(),
                    resolve: none,
                    load: Load.Clear(r: 0.2, g: 0.3, b: 0.4, a: 1.0),
                    store: Store.Store,
                )]
                var rp := enc.RenderPass(&PassDesc(colors: &cols, depth: none, label: "present"))
                rp.End()
                try enc.Submit()
                _ = try dev.Present(io, frame)
                shown += 1
            }
            .Outdated { try dev.Resize(io, sc, 64, 64) }
            .Hidden { return false }
        }
    }
    return shown == n
}

// PresentFrames shows n cleared frames on a hidden window, or returns false
// when presentation is unavailable (no window station or surface).
PresentFrames(sys: &System, dev: mut Device, n: int): Error!bool {
    if Target.os == Os.Windows {
        return try PresentWinFrames(sys.io, dev, n)
    }
    var opts := window.DefaultWindowOptions
    opts.visible = false
    opts.width = 64
    opts.height = 64
    w := window.Open(sys.io, opts) else return false
    var sc := dev.NewSwapchain(sys.io, &w, DefaultSwapchainOptions) else e {
        w.Close()
        if IsDeviceLost(e) {
            fail e
        }
        return false
    }
    shown := PresentLoop(sys.io, dev, mut sc, n) else e {
        sc.Close(sys.io, dev)
        w.Close()
        fail e
    }
    sc.Close(sys.io, dev)
    w.Close()
    return shown
}

PresentWinFrames(io: Io, dev: mut Device, n: int): Error!bool {
    hwnd := dx.CreateHiddenTestHwnd()
    if hwnd == 0 {
        return false
    }
    defer dx.DestroyHiddenTestHwnd(hwnd)
    var sc := dev.NewSwapchainFromNative(io, hwnd, 0, 64, 64, DefaultSwapchainOptions) else e {
        if IsDeviceLost(e) {
            fail e
        }
        return false
    }
    defer sc.Close(io, dev)
    return try PresentLoop(io, dev, mut sc, n)
}

// Shows frames on a window, then closes it and its swapchain in one order. A
// swapchain whose window went first still presents, to a hidden window.
CloseWindowAndSwapchain(io: Io, dev: mut Device, window_first: bool): Error!void {
    var opts := window.DefaultWindowOptions
    opts.visible = false
    opts.width = 64
    opts.height = 64
    w := window.Open(io, opts) else return
    var sc := dev.NewSwapchain(io, &w, DefaultSwapchainOptions) else e {
        w.Close()
        fail e
    }
    _ = PresentLoop(io, dev, mut sc, 2) else e {
        sc.Close(io, dev)
        w.Close()
        fail e
    }
    if window_first {
        w.Close()
        _ = PresentLoop(io, dev, mut sc, 2) else e {
            sc.Close(io, dev)
            fail e
        }
        sc.Close(io, dev)
    } else {
        sc.Close(io, dev)
        w.Close()
    }
}

test "device present: a window and its swapchain close in either order" (sys: &System) {
    kind := match SelectedKind(sys) {
        some(k) { k }
        none { return }
    }
    var dev := try OpenDeviceForKind(sys.heap, sys.io, kind, DebugMode.Strict)
    defer AssertCleanLeaks(sys, dev)
    for window_first in [false, true, false, true] {
        try CloseWindowAndSwapchain(sys.io, mut dev, window_first)
    }
}

// MxcsrControl is the environment part of MXCSR: the exception masks,
// rounding mode, flush-to-zero and denormals-are-zero (bits 6-15). Bits 0-5
// are sticky status flags that any inexact operation sets, Mk's own
// arithmetic included, so they are not compared.
MxcsrControl(): u32 {
    return dx.ReadMxcsr() & 0xFFC0
}

CheckDeviceMxcsr(sys: &System, kind: str): Error!void {
    // The environment matters on the path programs ship, so the device runs
    // without debug layers, which add their own code to every call.
    m0 := MxcsrControl()
    var dev := try OpenDeviceForKind(sys.heap, sys.io, kind, DebugMode.Off)
    defer AssertCleanLeaks(sys, dev)
    Assert(MxcsrControl() == m0)

    rt := try DevNewRtTex(mut dev, 64, 64, 1, 1, "mx_rt")
    defer rt.Close(mut dev)
    rt_v := try dev.NewView(&rt, DefaultViewDesc)
    defer rt_v.Close(mut dev)
    img := try RenderSceneTriangle(sys.arena, sys.io, mut dev, &rt, &rt_v)
    Assert(img.width == 64)
    Assert(MxcsrControl() == m0)

    if !(try PresentFrames(sys, mut dev, 3)) {
        _ = sys.Print("present step skipped: presentation unavailable\n") else {}
    }
    Assert(MxcsrControl() == m0)
}

CheckWinDeviceMxcsr(heap: &Heap, io: Io, kind: str): Error!void {
    var a := try Arena.New(heap)
    defer a.Free()
    sys := core.NewSystem(rt.Args(), io, &a, heap, rt.Proc())
    try CheckDeviceMxcsr(&sys, kind)
}

test "device MXCSR: unchanged across Open, pipeline creation, submit and present" (sys: &System) {
    if Target.arch != Arch.X64 {
        _ = sys.Print("skip: MXCSR is x86_64 only\n") else {}
        return
    }
    kind := match SelectedKind(sys) {
        some(k) { k }
        none { return }
    }
    if Target.os == Os.Windows {
        // The native test window must be created and destroyed on one thread.
        io := runtime.Dedicated(sys.io)
        try scope s := io.ScopeOf[Error]() {
            s.go CheckWinDeviceMxcsr(sys.heap, io, kind)
        }
        return
    }
    try CheckDeviceMxcsr(sys, kind)
}

// Submits 1000 frames after some to warm up, at most 3 of them unfinished,
// and returns what the device took from its heap for them.
AllocationsOfFrames(sys: &System, kind: str, mode: DebugMode): Error!i64 {
    counts := dx.NewCountingHeapState(sys.heap.Alloc())
    heap := dx.MakeCountingHeap(&counts)
    var dev := try OpenDeviceForKind(&heap, sys.io, kind, mode)
    defer AssertCleanLeaks(sys, dev)

    rt := try DevNewRtTex(mut dev, 64, 64, 1, 1, "fr_rt")
    defer rt.Close(mut dev)
    rt_v := try dev.NewView(&rt, DefaultViewDesc)
    defer rt_v.Close(mut dev)
    vs := try LoadShaderPair(
        sys.arena,
        mut dev,
        TriVsSpirvZ,
        TriVsDxilZ,
        Stage.Vertex,
        "VsMain",
        "fr_vs",
    )
    defer vs.Close(mut dev)
    ps := try LoadShaderPair(
        sys.arena,
        mut dev,
        TriPsSpirvZ,
        TriPsDxilZ,
        Stage.Fragment,
        "PsMain",
        "fr_ps",
    )
    defer ps.Close(mut dev)
    var empty_bgls: [0]&BindGroupLayout = []
    pl := try dev.NewPipelineLayout(&empty_bgls, 0, "fr_pl")
    defer pl.Close(mut dev)
    tgts := [ColorOf(TextureFormat.Rgba8Unorm)]
    var pd := DefaultRenderPipeline
    pd.targets = &tgts
    pipe := try dev.NewRenderPipeline(sys.io, &pl, &vs, some(&ps), pd)
    defer pipe.Close(mut dev)

    // Warm-up frames grow the stream chunks, deferred lists and staging to
    // their steady size; after that a frame must reuse what exists.
    var before: i64 = 0
    for f in 0..1032 {
        if f == 32 {
            try dev.WaitIdle(sys.io)
            before = dx.CountingHeapAllocs(&counts).allocs
        }
        var enc := try dev.Encoder("frame")
        onerr enc.Abandon()
        cols := [ColorAttachment(
            target: &rt_v,
            resolve: none,
            load: Load.Clear(r: 0.0, g: 0.0, b: 0.0, a: 1.0),
            store: Store.Store,
        )]
        var rp := enc.RenderPass(&PassDesc(colors: &cols, depth: none, label: "frame"))
        rp.SetPipeline(&pipe)
        rp.Draw(3, 1, 0, 0)
        rp.End()
        try enc.Submit()
        if f % 3 == 2 {
            try dev.WaitIdle(sys.io)
        }
    }
    try dev.WaitIdle(sys.io)
    return dx.CountingHeapAllocs(&counts).allocs - before
}

test "device frames: 1000 recorded and submitted frames allocate nothing" (sys: &System) {
    kind := match SelectedKind(sys) {
        some(k) { k }
        none { return }
    }
    // The debug layer checks the same frames, but the device keeps its
    // messages: D3D12 reports each command allocator, which a slow frame adds.
    _ = try AllocationsOfFrames(sys, kind, DebugMode.Strict)
    n := try AllocationsOfFrames(sys, kind, DebugMode.Off)
    _ = sys.Print("device heap allocations across 1000 frames: {n}\n", (n)) else {}
    Assert(n == 0)
}

test "device writes: WriteBuffer ordered against submissions, odd-size texture copies" (sys: &System) {
    kind := match SelectedKind(sys) {
        some(k) { k }
        none { return }
    }
    var dev := try OpenDeviceForKind(sys.heap, sys.io, kind, DebugMode.Strict)
    defer AssertCleanLeaks(sys, dev)

    // Two writes to one range around a submitted copy: the copy sees the
    // first write and a second copy the second, so a write may not land
    // before the work submitted ahead of it.
    b := try NewStorageBuffer(mut dev, 256, "wr_b")
    defer b.Close(mut dev)
    rb := try NewReadbackBuffer(mut dev, 768, "wr_rb")
    defer rb.Close(mut dev)
    var first := try sys.arena.Slice[u8](256)
    var second := try sys.arena.Slice[u8](256)
    for i in 0..256 {
        first[i] = Trunc[u8](i)
        second[i] = Trunc[u8](255 - i)
    }
    try dev.WriteBuffer(&b, 0, first[..])
    try dev.WriteBuffer(&b, 64, second[64..128])
    var e1 := try dev.Encoder("wr1")
    onerr e1.Abandon()
    e1.CopyBuffer(&b, 0, &rb, 0, 256)
    try e1.Submit()
    try dev.WriteBuffer(&b, 0, second[..])
    var e2 := try dev.Encoder("wr2")
    onerr e2.Abandon()
    e2.CopyBuffer(&b, 0, &rb, 256, 256)
    try e2.Submit()
    var in_stream := try dev.Encoder("in-stream write")
    onerr in_stream.Abandon()
    try in_stream.WriteBuffer(&b, 0, first[..])
    in_stream.CopyBuffer(&b, 0, &rb, 512, 256)
    try in_stream.Submit()
    {
        mr := try dev.MapRead(sys.io, &rb, 0, 768)
        defer mr.Unmap()
        got := mr.Bytes()
        for i in 0..256 {
            want_first := if i >= 64 && i < 128 { second[i] } else { first[i] }
            Assert(got[i] == want_first)
            Assert(got[256 + i] == second[i])
            Assert(got[512 + i] == first[i])
        }
    }

    // A 13x7 texture: rows of 52 bytes, neither a multiple of 256 nor of 4
    // texels, written tight and read back both tight and through a buffer
    // with 256-byte rows at a non-zero offset.
    var td := DefaultTextureDesc
    td.width = 13
    td.height = 7
    td.layers = 2
    td.usage.copy_dst = true
    td.usage.copy_src = true
    td.usage.render_target = true
    tex := try dev.NewTexture(td)
    defer tex.Close(mut dev)
    var vd := DefaultViewDesc
    vd.first_layer = 1
    layer_view := try dev.NewView(&tex, vd)
    defer layer_view.Close(mut dev)
    var layer_enc := try dev.Encoder("different layer states")
    onerr layer_enc.Abandon()
    colors := [ColorAttachment(
        target: &layer_view,
        resolve: none,
        load: Load.Clear(r: 0.0, g: 0.0, b: 0.0, a: 1.0),
        store: Store.Store,
    )]
    desc := PassDesc(colors: &colors, depth: none, label: "layer 1")
    var layer_pass := layer_enc.RenderPass(&desc)
    layer_pass.End()
    try layer_enc.Submit()

    var px := try sys.arena.Slice[u8](13 * 7 * 4 * 2)
    for i in 0..px.Len() {
        px[i] = Trunc[u8](i * 7 + 3)
    }
    region := TextureRegion(texture: &tex, mip: 0, layer: 0, x: 0, y: 0, aspect: Aspect.All)
    size := Extent(width: 13, height: 7, layers: 2)
    try dev.WriteTexture(region, px[..], size)
    tight := try dev.ReadTexture(sys.arena, sys.io, region, size)
    Assert(tight.Len() == px.Len())
    for i in 0..px.Len() {
        Assert(tight[i] == px[i])
    }
    tb := try NewReadbackBuffer(mut dev, 512 + 256 * 7, "odd_rb")
    defer tb.Close(mut dev)
    var e3 := try dev.Encoder("odd")
    onerr e3.Abandon()
    e3.CopyTextureToBuffer(
        region,
        &tb,
        DataLayout(offset: 512, bytes_per_row: 256, rows_per_layer: 7),
        Extent(width: 13, height: 7, layers: 1),
    )
    try e3.Submit()
    mt := try dev.MapRead(sys.io, &tb, 0, 512 + 256 * 7)
    tbytes := mt.Bytes()
    for y in 0..7 {
        for x in 0..52 {
            Assert(tbytes[512 + y * 256 + x] == px[y * 52 + x])
        }
    }
    mt.Unmap()
}

const DynUniformBytes: int = 1024

test "device dynamic offset: a uniform at the last aligned offset of its buffer" (sys: &System) {
    kind := match SelectedKind(sys) {
        some(k) { k }
        none { return }
    }
    var dev := try OpenDeviceForKind(sys.heap, sys.io, kind, DebugMode.Strict)
    defer AssertCleanLeaks(sys, dev)

    rt := try DevNewRtTex(mut dev, 64, 64, 1, 1, "dyn_rt")
    defer rt.Close(mut dev)
    rt_v := try dev.NewView(&rt, DefaultViewDesc)
    defer rt_v.Close(mut dev)
    vs := try LoadShaderPair(
        sys.arena,
        mut dev,
        QuadVsSpirvZ,
        QuadVsDxilZ,
        Stage.Vertex,
        "VsMain",
        "dyn_vs",
    )
    defer vs.Close(mut dev)
    ps := try LoadShaderPair(
        sys.arena,
        mut dev,
        QuadPsSpirvZ,
        QuadPsDxilZ,
        Stage.Fragment,
        "PsMain",
        "dyn_ps",
    )
    defer ps.Close(mut dev)
    bgl := try dev.NewBindGroupLayout(&[
        LayoutEntry(
            binding: 0,
            visibility: Visibility(vertex: false, fragment: true, compute: false),
            kind: BindingKind.Uniform(dynamic: true, min_size: 16),
        ),
    ], "dyn_bgl")
    defer bgl.Close(mut dev)
    pl := try dev.NewPipelineLayout(&[&bgl], 0, "dyn_pl")
    defer pl.Close(mut dev)
    attrs := [VertexAttribute(location: 0, format: VertexFormat.Float32x2, offset: 0)]
    vls := [VertexLayout(stride: 8, step: StepMode.Vertex, attributes: &attrs)]
    tgts := [ColorOf(TextureFormat.Rgba8Unorm)]
    var pd := DefaultRenderPipeline
    pd.vertex_layouts = &vls
    pd.targets = &tgts
    pipe := try dev.NewRenderPipeline(sys.io, &pl, &vs, some(&ps), pd)
    defer pipe.Close(mut dev)

    var vu := NoBufferUsage
    vu.vertex = true
    vu.copy_dst = true
    vb := try dev.NewBuffer(24, vu, "dyn_vb")
    defer vb.Close(mut dev)
    var vbytes := try sys.arena.Slice[u8](24)
    tri: [6]f32 = [-1.0, -1.0, 3.0, -1.0, -1.0, 3.0]
    for i in 0..6 {
        WriteLeF32(mut vbytes[..], i, tri[i])
    }
    try dev.WriteBuffer(&vb, 0, vbytes[..])

    // Four 256-byte slots; only the last holds the colour drawn, so a
    // wrong or clamped offset shows as another colour or as black.
    var uu := NoBufferUsage
    uu.uniform_dynamic = true
    uu.copy_dst = true
    ub := try dev.NewBuffer(DynUniformBytes, uu, "dyn_ub")
    defer ub.Close(mut dev)
    var ubytes := try sys.arena.Slice[u8](DynUniformBytes)
    for slot in 0..4 {
        g: f32 = if slot == 3 { 1.0 } else { 0.0 }
        WriteLeF32(mut ubytes[..], slot * 64, 0.0)
        WriteLeF32(mut ubytes[..], slot * 64 + 1, g)
        WriteLeF32(mut ubytes[..], slot * 64 + 2, 1.0 - g)
        WriteLeF32(mut ubytes[..], slot * 64 + 3, 1.0)
    }
    try dev.WriteBuffer(&ub, 0, ubytes[..])
    bg := try dev.NewBindGroup(
        &bgl,
        &[BindEntry(binding: 0, bound: Bound.Buffer(b: &ub, offset: 0, size: 16))],
        "dyn_bg",
    )
    defer bg.Close(mut dev)

    last := [Cast[u32](DynUniformBytes - 256)]
    var enc := try dev.Encoder("dyn_enc")
    onerr enc.Abandon()
    cols := [ColorAttachment(
        target: &rt_v,
        resolve: none,
        load: Load.Clear(r: 0.0, g: 0.0, b: 0.0, a: 1.0),
        store: Store.Store,
    )]
    var rp := enc.RenderPass(&PassDesc(colors: &cols, depth: none, label: "dyn"))
    rp.SetPipeline(&pipe)
    rp.SetBindGroup(0, &bg, &last)
    rp.SetVertexBuffer(0, &vb, 0)
    rp.Draw(3, 1, 0, 0)
    rp.End()
    try enc.Submit()
    img := try DevReadImage(sys.arena, sys.io, mut dev, &rt, 64, 64)
    c := (32 * 64 + 32) * 4
    Assert(img.data[c] == 0 && img.data[c + 1] == 255 && img.data[c + 2] == 0 && img.data[c + 3] == 255)
}

TextureTooLarge(dev: mut Device, td: TextureDesc): bool {
    tex := dev.NewTexture(td) else e {
        return match e {
            OutOfDeviceMemory { true }
            _ { false }
        }
    }
    tex.Close(dev)
    return false
}

test "device versions: each adapter names its driver and API, and Open the same ones" (sys: &System) {
    kind := match SelectedKind(sys) {
        some(k) { k }
        none { return }
    }
    var dev := try OpenDeviceForKind(sys.heap, sys.io, kind, DebugMode.Off)
    defer AssertCleanLeaks(sys, dev)
    opened := dev.Info()
    all := try Adapters(sys.arena, sys.io, opened.id.backend)
    var found := false
    for ai in 0..all.Len() {
        ad := &all[ai]
        line := try sys.arena.Fmt("{ad}", (ad: *ad))
        _ = sys.Print("{line}\n", (line)) else {}
        Assert(ad.driver_version != 0 && line.StartsWith(ad.name))
        if ad.id.backend == Backend.D3d12 {
            Assert(ad.api_version >= 0xb000 && line.Has(", Direct3D 12 feature level 1"))
        } else {
            Assert(ad.api_version >> 22 == 1 && line.Has(", Vulkan 1."))
        }
        if ad.id.luid == opened.id.luid {
            Assert(ad.driver_version == opened.driver_version && ad.api_version == opened.api_version)
            Assert(line.Eq(&(try sys.arena.Fmt("{d}", (d: *opened)))))
            found = true
        }
    }
    Assert(found)
}

test "device limits: the largest buffer is the adapter's, and more is refused" (sys: &System) {
    kind := match SelectedKind(sys) {
        some(k) { k }
        none { return }
    }
    var dev := try OpenDeviceForKind(sys.heap, sys.io, kind, DebugMode.Strict)
    defer AssertCleanLeaks(sys, dev)
    lim := dev.Limits()
    portable := DefaultPortableLimits
    var u := NoBufferUsage
    u.storage = true
    u.copy_src = true
    u.copy_dst = true
    ExpectBadBuf(mut dev, lim.max_buffer_size + 1, u, Misuse.LimitExceeded)
    if dev.Backend() == Backend.D3d12 {
        Assert(lim.max_buffer_size >= portable.max_buffer_size && lim.max_buffer_size <= 2147483648)
        Assert(lim.max_storage_binding == portable.max_storage_binding)
    } else {
        _ = sys.Print(
            "buffer {b}, storage binding {s}\n",
            (b: lim.max_buffer_size, s: lim.max_storage_binding),
        ) else {}
        // What Vulkan 1.3 asks of every driver.
        Assert(lim.max_buffer_size >= 1073741824 && lim.max_buffer_size < 4294967296)
        Assert(lim.max_storage_binding >= 134217728)

        // 1 TiB of texels: within the texture limits, past any allocation.
        var td := DefaultTextureDesc
        td.format = TextureFormat.Rgba32Float
        td.width = lim.max_texture_size
        td.height = lim.max_texture_size
        td.layers = lim.max_texture_layers
        Assert(TextureTooLarge(mut dev, td))
    }

    if lim.max_buffer_size >= portable.max_buffer_size + 1024 {
        // A buffer past the portable size is zero to its end and written there.
        size := portable.max_buffer_size + 1024
        large := try dev.NewBuffer(size, u, "large")
        defer large.Close(mut dev)
        var ru := NoBufferUsage
        ru.map_read = true
        ru.copy_dst = true
        back := try dev.NewBuffer(32, ru, "large_back")
        defer back.Close(mut dev)
        ones: [16]u8 = [1; 16]
        try dev.WriteBuffer(&large, size - 16, &ones)
        var enc := try dev.Encoder("large")
        onerr enc.Abandon()
        enc.CopyBuffer(&large, size - 32, &back, 0, 32)
        try enc.Submit()
        m := try dev.MapRead(sys.io, &back, 0, 32)
        defer m.Unmap()
        for i in 0..32 {
            Assert(m.Bytes()[i] == if i < 16 { 0 } else { 1 })
        }
    }
}
