// Why: a build with a bad address, range or handle hangs the GPU rather than
// failing, so each has to be refused before anything is recorded, and the
// stream has to go on as if the call had not been made.
//
// What: every refusal of a build, an update and a trace, each followed by a
// good trace, on the stub and on every adapter with ray queries; the rules
// of creation and binding; how long the stub keeps what a build uses; and
// what a device without the feature answers.
//
// How: RefuseBuild, RefuseUpdate and RefuseTop each spoil one thing in a call
// that is otherwise good. Buffers fit their contents exactly, so the smallest
// step past a range is refused too.

import std.mem

const MaxInt: int = 9223372036854775807
// The largest offsets that still have the alignment asked of them.
const LastOffset: int = MaxInt - 3
const LastScratch: int = MaxInt - 255

// Good arguments, and the bad ones that need an object of their own.
struct RefusalKit {
    mesh: &TestMesh
    scratch: &Buffer
    // Two geometries of one triangle: built and updatable, built and not
    // updatable, updatable and never built.
    bottom: &BottomLevel
    rigid: &BottomLevel
    unbuilt: &BottomLevel
    // Two instances.
    top: &TopLevel
    // A buffer with neither usage of a build.
    plain: &Buffer
    // The same things of another device.
    other_mesh: &TestMesh
    other_scratch: &Buffer
    other_bottom: &BottomLevel
    other_top: &TopLevel
}

// Makes the nth bad BuildBottomLevel call; false when there is none.
RefuseBuild(enc: mut Encoder, k: &RefusalKit, n: int): bool {
    good := k.mesh.Geometry()
    var gs := [good, good, good]
    var count := 2
    var b := k.bottom
    var scratch := k.scratch
    var at := 0
    var want := Misuse.RangeOutOfBounds
    var want_at := 1
    match n {
        0 {
            b = k.other_bottom
            want = Misuse.StaleHandle
            want_at = -1
        }
        1 {
            count = 0
            want = Misuse.LimitExceeded
            want_at = -1
        }
        2 {
            count = 3
            want = Misuse.LimitExceeded
            want_at = -1
        }
        3 {
            gs[1].vertex_count = 4
            want = Misuse.LimitExceeded
        }
        4 {
            gs[1].vertex_count = 0
            want = Misuse.LimitExceeded
        }
        5 {
            gs[1].index_count = 6
            want = Misuse.LimitExceeded
        }
        6 {
            gs[1].index_count = 2
            want = Misuse.LimitExceeded
        }
        7 {
            gs[1].index_count = 0
            want = Misuse.LimitExceeded
        }
        8 {
            gs[1].vertices = &k.other_mesh.vb
            want = Misuse.StaleHandle
        }
        9 {
            gs[1].indices = &k.other_mesh.ib
            want = Misuse.StaleHandle
        }
        10 {
            gs[1].vertices = k.plain
            want = Misuse.BadUsage
        }
        11 {
            gs[1].indices = k.plain
            want = Misuse.BadUsage
        }
        12 {
            gs[1].vertex_offset = 2
            want = Misuse.AlignmentOffset
        }
        13 {
            gs[1].index_offset = 2
            want = Misuse.AlignmentOffset
        }
        14 {
            gs[1].vertex_stride = 8
            want = Misuse.BadLayout
        }
        15 {
            gs[1].vertex_stride = 14
            want = Misuse.BadLayout
        }
        16 {
            gs[1].vertex_stride = LastOffset
            want = Misuse.BadLayout
        }
        17 { gs[1].vertex_stride = 16 }
        18 { gs[1].vertex_offset = 4 }
        19 { gs[1].vertex_offset = -4 }
        20 { gs[1].vertex_offset = LastOffset }
        21 { gs[1].index_offset = 4 }
        22 { gs[1].index_offset = -4 }
        23 { gs[1].index_offset = LastOffset }
        24 {
            scratch = k.other_scratch
            want = Misuse.StaleHandle
            want_at = -1
        }
        25 {
            scratch = &k.mesh.vb
            want = Misuse.BadUsage
            want_at = -1
        }
        26 {
            at = 128
            want = Misuse.AlignmentOffset
            want_at = -1
        }
        27 {
            at = -256
            want_at = -1
        }
        28 {
            at = TestScratchBytes
            want_at = -1
        }
        29 {
            at = LastScratch
            want_at = -1
        }
        _ { return false }
    }
    enc.BuildBottomLevel(b, gs[..count], scratch, at) else e {
        CheckInvalidAt(e, want, want_at)
        return true
    }
    Assert(false)
    return true
}

// Makes the nth bad UpdateBottomLevel call; false when there is none. The
// buffers and the scratch are checked as RefuseBuild does.
RefuseUpdate(enc: mut Encoder, k: &RefusalKit, n: int): bool {
    good := k.mesh.Geometry()
    var gs := [good, good, good]
    var count := 2
    var b := k.bottom
    var at := 0
    var want := Misuse.GeometryMismatch
    var want_at := -1
    match n {
        0 {
            b = k.rigid
            want = Misuse.NotUpdatable
        }
        1 {
            b = k.unbuilt
            want = Misuse.NotBuilt
        }
        2 { count = 1 }
        3 { count = 3 }
        4 {
            gs[1].vertex_count = 2
            want_at = 1
        }
        5 {
            gs[1].index_count = 0
            want_at = 1
        }
        6 {
            gs[1].vertices = k.plain
            want = Misuse.BadUsage
            want_at = 1
        }
        7 {
            gs[1].index_offset = 4
            want = Misuse.RangeOutOfBounds
            want_at = 1
        }
        8 {
            at = 128
            want = Misuse.AlignmentOffset
        }
        9 {
            b = k.other_bottom
            want = Misuse.StaleHandle
        }
        _ { return false }
    }
    enc.UpdateBottomLevel(b, gs[..count], k.scratch, at) else e {
        CheckInvalidAt(e, want, want_at)
        return true
    }
    Assert(false)
    return true
}

// Makes the nth bad BuildTopLevel call; false when there is none.
RefuseTop(enc: mut Encoder, k: &RefusalKit, n: int): bool {
    good := PlaceOnce(k.bottom)
    var placed := [good, good, good]
    var count := 2
    var t := k.top
    var scratch := k.scratch
    var at := 0
    var want := Misuse.BadTransform
    var want_at := 1
    match n {
        0 {
            t = k.other_top
            want = Misuse.StaleHandle
            want_at = -1
        }
        1 {
            count = 3
            want = Misuse.LimitExceeded
            want_at = -1
        }
        2 {
            placed[1].bottom = k.other_bottom
            want = Misuse.StaleHandle
        }
        3 {
            placed[1].bottom = k.unbuilt
            want = Misuse.NotBuilt
        }
        4 {
            placed[1].index = 0x1000000
            want = Misuse.LimitExceeded
        }
        5 { placed[1].transform[0] = f32.FromBits(0x7FC00000) }
        6 { placed[1].transform[3] = f32.FromBits(0x7F800000) }
        7 { placed[1].transform = [0.0; 12] }
        // The z axis flattened, then two equal rows, then three rows of which
        // the last is twice the second less the first.
        8 { placed[1].transform[10] = 0.0 }
        9 { placed[1].transform = [0.3, 0.7, 0.1, 0.0, 0.3, 0.7, 0.1, 5.0, 0.9, 0.2, 0.6, 0.0] }
        10 { placed[1].transform = [1.0, 2.0, 3.0, 0.0, 4.0, 5.0, 6.0, 0.0, 7.0, 8.0, 9.0, 0.0] }
        11 {
            scratch = k.plain
            want = Misuse.BadUsage
            want_at = -1
        }
        12 {
            at = 128
            want = Misuse.AlignmentOffset
            want_at = -1
        }
        13 {
            at = LastScratch
            want = Misuse.RangeOutOfBounds
            want_at = -1
        }
        _ { return false }
    }
    enc.BuildTopLevel(t, placed[..count], scratch, at) else e {
        CheckInvalidAt(e, want, want_at)
        return true
    }
    Assert(false)
    return true
}

// With hits, waits for the last submitted trace and checks that its ray met
// the triangle.
CheckHit(sys: &System, dev: mut Device, rig: &RayRig, hits: bool): Error!void {
    if hits {
        h := try rig.Hits(sys, dev)
        Assert(HitAt(h[0], 5.0, 0.25, 0.5))
    }
}

// Makes every bad call on dev, each in a stream that then traces. The stub
// runs no shader, so there hits is false and the stream only has to submit.
CheckRefusals(sys: &System, dev: mut Device, other: mut Device, hits: bool): Error!void {
    rig := try RayRig.New(sys, dev)
    defer rig.Close(dev)
    mesh := try TestMesh.New(dev, &FlatTriangle, &OneFace)
    defer mesh.Close(dev)
    pair := [mesh.Counts(), mesh.Counts()]
    bottom := try NewTestBottom(dev, &pair, true)
    defer bottom.Close(dev)
    rigid := try NewTestBottom(dev, &pair, false)
    defer rigid.Close(dev)
    unbuilt := try NewTestBottom(dev, &pair, true)
    defer unbuilt.Close(dev)
    top := try NewTestTop(dev, 2)
    defer top.Close(dev)
    idle_top := try NewTestTop(dev, 1)
    defer idle_top.Close(dev)
    plain := try NewStorageBuffer(dev, 4096, "plain")
    defer plain.Close(dev)
    bg := try rig.Bind(dev, &top)
    defer bg.Close(dev)
    idle_bg := try rig.Bind(dev, &idle_top)
    defer idle_bg.Close(dev)
    other_mesh := try TestMesh.New(other, &FlatTriangle, &OneFace)
    defer other_mesh.Close(other)
    other_scratch := try NewScratch(other, 65536)
    defer other_scratch.Close(other)
    other_bottom := try NewTestBottom(other, &pair, true)
    defer other_bottom.Close(other)
    other_top := try NewTestTop(other, 1)
    defer other_top.Close(other)
    kit := RefusalKit(
        mesh: &mesh,
        scratch: &rig.scratch,
        bottom: &bottom,
        rigid: &rigid,
        unbuilt: &unbuilt,
        top: &top,
        plain: &plain,
        other_mesh: &other_mesh,
        other_scratch: &other_scratch,
        other_bottom: &other_bottom,
        other_top: &other_top,
    )
    rays := [RayDown(1.0, 2.0)]
    try dev.WriteBuffer(&rig.rays, 0, mem.SliceAsBytes(rays[..]))
    faces := [mesh.Geometry(), mesh.Geometry()]
    var enc := try dev.Encoder("good")
    onerr enc.Abandon()
    try {
        enc.BuildBottomLevel(&bottom, &faces, &rig.scratch, 0)
        enc.BuildBottomLevel(&rigid, &faces, &rig.scratch, 0)
        enc.BuildTopLevel(&top, &[PlaceOnce(&bottom)], &rig.scratch, 0)
        enc.Submit()
    }

    for kind in 0..3 {
        var n := 0
        var more := true
        for more {
            var bad := try dev.Encoder("refused")
            onerr bad.Abandon()
            more = match kind {
                0 { RefuseBuild(mut bad, &kit, n) }
                1 { RefuseUpdate(mut bad, &kit, n) }
                _ { RefuseTop(mut bad, &kit, n) }
            }
            rig.Trace(mut bad, &bg, 1, 0)
            try bad.Submit()
            try CheckHit(sys, dev, &rig, hits)
            n += 1
        }
        // Each table ends where its function says, not earlier.
        Assert(n - 1 == [30, 10, 14][kind])
    }

    // A top level that was never built.
    idle := try dev.Encoder("never_built")
    ExpectTraceMisuse(&rig, &idle_bg, idle, Misuse.NotBuilt)
    // One that is older than its bottom level: moved in the same stream,
    // which is then abandoned with its update, and moved in an earlier one.
    var same := try dev.Encoder("same_stream")
    onerr same.Abandon()
    try same.UpdateBottomLevel(&bottom, &faces, &rig.scratch, 0)
    ExpectTraceMisuse(&rig, &bg, same, Misuse.StaleTopLevel)
    var undone := try dev.Encoder("undone")
    onerr undone.Abandon()
    rig.Trace(mut undone, &bg, 1, 0)
    try undone.Submit()
    try CheckHit(sys, dev, &rig, hits)
    var moved := try dev.Encoder("moved")
    onerr moved.Abandon()
    try moved.BuildBottomLevel(&bottom, &faces, &rig.scratch, 0)
    try moved.Submit()
    late := try dev.Encoder("late")
    ExpectTraceMisuse(&rig, &bg, late, Misuse.StaleTopLevel)
    // Built and traced in a stream that is abandoned, it is still older.
    var dropped := try dev.Encoder("dropped")
    dropped.BuildTopLevel(&top, &[PlaceOnce(&bottom)], &rig.scratch, 0) else {
        Assert(false)
    }
    rig.Trace(mut dropped, &bg, 1, 0)
    dropped.Abandon()
    later := try dev.Encoder("later")
    ExpectTraceMisuse(&rig, &bg, later, Misuse.StaleTopLevel)
    var built := try dev.Encoder("built_again")
    onerr built.Abandon()
    try built.BuildTopLevel(&top, &[PlaceOnce(&bottom)], &rig.scratch, 0)
    rig.Trace(mut built, &bg, 1, 0)
    try built.Submit()
    try CheckHit(sys, dev, &rig, hits)
}

ExpectTraceMisuse(rig: &RayRig, bg: &BindGroup, enc_in: Encoder, want: Misuse) {
    var enc := enc_in
    rig.Trace(mut enc, bg, 1, 0)
    ExpectSubmitMisuse(enc, want)
}

OpenRayStub(heap: &Heap): Error!Device from heap {
    var o := DefaultDeviceOptions
    o.features.ray_query = true
    return try OpenStub(heap, o)
}

test "validate acceleration structure builds: each refusal leaves the stream as it was" (sys: &System) {
    var dev := try OpenRayStub(sys.heap)
    defer {
        Assert(dev.Close(sys.io).native == 0)
    }
    var other := try OpenRayStub(sys.heap)
    defer {
        Assert(other.Close(sys.io).native == 0)
    }
    try CheckRefusals(sys, mut dev, mut other, false)
}

test "device rays: a trace works after every refused build, update and trace" (sys: &System) {
    adapters := RayAdapters(sys)
    for ai in 0..adapters.Len() {
        var dev := try OpenRayDevice(sys, sys.heap, adapters[ai].id)
        defer AssertCleanLeaks(sys, dev)
        var other := try OpenRayDevice(sys, sys.heap, adapters[ai].id)
        defer AssertCleanLeaks(sys, other)
        try CheckRefusals(sys, mut dev, mut other, true)
    }
}

// Builds a bottom level and closes it with its scratch and mesh. Returns how
// many native objects there were before the first Close.
BuildAndClose(sys: &System, dev: mut Device): Error!int {
    mesh := try TestMesh.New(dev, &FlatTriangle, &OneFace)
    defer mesh.Close(dev)
    scratch := try NewScratch(dev, TestScratchBytes)
    defer scratch.Close(dev)
    bottom := try NewTestBottom(dev, &[mesh.Counts()], false)
    defer bottom.Close(dev)
    // Only the build uses them from here on, not their creation.
    try dev.WaitIdle(sys.io)
    var enc := try dev.Encoder("build")
    onerr enc.Abandon()
    try enc.BuildBottomLevel(&bottom, &[mesh.Geometry()], &scratch, 0)
    try enc.Submit()
    return LiveNative(&dev)
}

test "a bottom level, its scratch and its mesh outlive the build that uses them" (sys: &System) {
    var dev := try OpenRayStub(sys.heap)
    defer {
        Assert(dev.Close(sys.io).native == 0)
    }
    before := LiveNative(&dev)
    held := try BuildAndClose(sys, mut dev)
    // The structure, its buffer, the scratch and the two buffers of the mesh.
    Assert(held == before + 5)
    Assert(LiveNative(&dev) == held)
    try dev.WaitIdle(sys.io)
    Assert(LiveNative(&dev) == before)
}

test "a bottom level outlives the submission that takes it out of its top level" (sys: &System) {
    var dev := try OpenRayStub(sys.heap)
    defer {
        Assert(dev.Close(sys.io).native == 0)
    }
    rig := try RayRig.New(sys, mut dev)
    defer rig.Close(mut dev)
    top := try NewTestTop(mut dev, 1)
    defer top.Close(mut dev)
    bg := try rig.Bind(mut dev, &top)
    defer bg.Close(mut dev)
    try dev.WaitIdle(sys.io)
    with_top := LiveNative(&dev)
    try SubmitAndClose(mut dev, &rig, &top, &bg)
    try dev.WaitIdle(sys.io)
    // Only the top level holds the bottom level now.
    Assert(LiveNative(&dev) == with_top + 2)

    var traced := try dev.Encoder("traced")
    onerr traced.Abandon()
    rig.Trace(mut traced, &bg, 1, 0)
    try traced.Submit()
    none_placed: [0]Instance = []
    var enc := try dev.Encoder("replaced")
    onerr enc.Abandon()
    try enc.BuildTopLevel(&top, &none_placed, &rig.scratch, 0)
    try enc.Submit()
    // The trace before it may still run.
    Assert(LiveNative(&dev) == with_top + 2)
    try dev.WaitIdle(sys.io)
    Assert(LiveNative(&dev) == with_top)
}

test "validate scratch sizes: a build and an update need what their size says" (sys: &System) {
    var dev := try OpenRayStub(sys.heap)
    defer {
        Assert(dev.Close(sys.io).native == 0)
    }
    // Enough triangles that a build needs more steps of 256 than an update.
    faces: [300]u32 = [0; 300]
    mesh := try TestMesh.New(mut dev, &FlatTriangle, &faces)
    defer mesh.Close(mut dev)
    counts := [mesh.Counts()]
    var d := DefaultBottomLevelDesc
    d.geometries = &counts
    d.updatable = true
    sizes := try dev.BottomLevelSizes(d)
    Assert(sizes.update_scratch > 256 && sizes.build_scratch > sizes.update_scratch)
    bottom := try dev.NewBottomLevel(d)
    defer bottom.Close(mut dev)
    for_build := try NewScratch(mut dev, sizes.build_scratch)
    defer for_build.Close(mut dev)
    under_build := try NewScratch(mut dev, sizes.build_scratch - 256)
    defer under_build.Close(mut dev)
    for_update := try NewScratch(mut dev, sizes.update_scratch)
    defer for_update.Close(mut dev)
    under_update := try NewScratch(mut dev, sizes.update_scratch - 256)
    defer under_update.Close(mut dev)
    geometries := [mesh.Geometry()]
    var enc := try dev.Encoder("scratch")
    onerr enc.Abandon()
    var refused := 0
    enc.BuildBottomLevel(&bottom, &geometries, &under_build, 0) else e {
        CheckInvalidAt(e, Misuse.RangeOutOfBounds, -1)
        refused += 1
    }
    try enc.BuildBottomLevel(&bottom, &geometries, &for_build, 0)
    enc.UpdateBottomLevel(&bottom, &geometries, &under_update, 0) else e {
        CheckInvalidAt(e, Misuse.RangeOutOfBounds, -1)
        refused += 1
    }
    try enc.UpdateBottomLevel(&bottom, &geometries, &for_update, 0)
    try enc.Submit()
    Assert(refused == 2)
}

ExpectBadBottom(dev: mut Device, geometries: []TriangleCounts, want_at: int) {
    var d := DefaultBottomLevelDesc
    d.geometries = geometries
    _ = dev.BottomLevelSizes(d) else e {
        CheckInvalidAt(e, Misuse.LimitExceeded, want_at)
        b := dev.NewBottomLevel(d) else e2 {
            CheckInvalidAt(e2, Misuse.LimitExceeded, want_at)
            return
        }
        b.Close(dev)
        Assert(false)
        return
    }
    Assert(false)
}

ExpectBadTop(dev: mut Device, instances: int) {
    var d := DefaultTopLevelDesc
    d.max_instances = instances
    _ = dev.TopLevelSizes(d) else e {
        CheckInvalidAt(e, Misuse.LimitExceeded, -1)
        t := dev.NewTopLevel(d) else e2 {
            CheckInvalidAt(e2, Misuse.LimitExceeded, -1)
            return
        }
        t.Close(dev)
        Assert(false)
        return
    }
    Assert(false)
}

test "validate acceleration structure creation, sizes and placements" (sys: &System) {
    var dev := try OpenRayStub(sys.heap)
    defer {
        Assert(dev.Close(sys.io).native == 0)
    }
    one := TriangleCounts(vertices: 3, indices: 3)
    ExpectBadBottom(mut dev, &[], -1)
    many := try sys.arena.Slice[TriangleCounts](MaxGeometries + 1)
    for i in 0..many.Len() {
        many[i] = one
    }
    ExpectBadBottom(mut dev, many[..], -1)
    ExpectBadBottom(mut dev, &[one, TriangleCounts(vertices: 0, indices: 3)], 1)
    ExpectBadBottom(mut dev, &[one, TriangleCounts(vertices: MaxVertices + 1, indices: 3)], 1)
    ExpectBadBottom(mut dev, &[one, TriangleCounts(vertices: 3, indices: 0)], 1)
    ExpectBadBottom(mut dev, &[one, TriangleCounts(vertices: 3, indices: 4)], 1)
    ExpectBadBottom(mut dev, &[one, TriangleCounts(vertices: 3, indices: -3)], 1)
    // One triangle more than all geometries may have together.
    ExpectBadBottom(mut dev, &[
        one,
        TriangleCounts(vertices: 3, indices: MaxPrimitives * 3),
    ], 1)
    ExpectBadTop(mut dev, 0)
    ExpectBadTop(mut dev, -1)
    ExpectBadTop(mut dev, MaxInstances + 1)

    var d := DefaultBottomLevelDesc
    single := [one]
    d.geometries = &single
    fixed := try dev.BottomLevelSizes(d)
    d.updatable = true
    movable := try dev.BottomLevelSizes(d)
    Assert(fixed.result > 0 && fixed.result % 256 == 0 && fixed.build_scratch % 256 == 0)
    Assert(fixed.update_scratch == 0 && movable.update_scratch > 0)

    // Small, large and mirrored placements keep a volume.
    var m := IdentityPlacement
    scales: [3]f32 = [1e-10, 1e10, -1.0]
    for scale in scales {
        m[0] = scale
        m[5] = scale
        m[10] = scale
        Assert(IsPlacement(&m))
    }
}

test "validate top levels in layouts and bind groups" (sys: &System) {
    var dev := try OpenRayStub(sys.heap)
    defer {
        Assert(dev.Close(sys.io).native == 0)
    }
    var other := try OpenRayStub(sys.heap)
    defer {
        Assert(other.Close(sys.io).native == 0)
    }
    compute := Visibility(vertex: false, fragment: false, compute: true)
    traced := LayoutEntry(binding: 0, visibility: compute, kind: BindingKind.TopLevel)
    drawn := LayoutEntry(
        binding: 1,
        visibility: Visibility(vertex: false, fragment: true, compute: true),
        kind: BindingKind.TopLevel,
    )
    ExpectBadBgl(mut dev, &[traced, drawn], Misuse.BadLayout, 1)

    l := try dev.NewBindGroupLayout(&[traced, StorageEntry(1, true, 4)], "l")
    defer l.Close(mut dev)
    top := try NewTestTop(mut dev, 1)
    defer top.Close(mut dev)
    other_top := try NewTestTop(mut other, 1)
    defer other_top.Close(mut other)
    b := try NewStorageBuffer(mut dev, 64, "b")
    defer b.Close(mut dev)
    as_buffer := Bound.Buffer(b: &b, offset: 0, size: 64)
    as_top := Bound.TopLevel(t: &top)
    ExpectBadBg(
        mut dev,
        &l,
        &[BindEntry(binding: 0, bound: as_buffer), BindEntry(binding: 1, bound: as_buffer)],
        Misuse.BindMismatch,
        0,
    )
    ExpectBadBg(
        mut dev,
        &l,
        &[BindEntry(binding: 0, bound: as_top), BindEntry(binding: 1, bound: as_top)],
        Misuse.BindMismatch,
        1,
    )
    ExpectBadBg(
        mut dev,
        &l,
        &[
            BindEntry(binding: 0, bound: Bound.TopLevel(t: &other_top)),
            BindEntry(binding: 1, bound: as_buffer),
        ],
        Misuse.StaleHandle,
        0,
    )
    g := try dev.NewBindGroup(
        &l,
        &[BindEntry(binding: 0, bound: as_top), BindEntry(binding: 1, bound: as_buffer)],
        "g",
    )
    g.Close(mut dev)

    // Sixteen to a stage, and not one more.
    var entries: [16]LayoutEntry = [traced; 16]
    for i in 0..entries.Len() {
        entries[i].binding = i
    }
    full := try dev.NewBindGroupLayout(&entries, "full")
    defer full.Close(mut dev)
    full_pl := try dev.NewPipelineLayout(&[&full], 0, "full_pl")
    full_pl.Close(mut dev)
    one := try dev.NewBindGroupLayout(&[traced], "one")
    defer one.Close(mut dev)
    over_pl := dev.NewPipelineLayout(&[&full, &one], 0, "over_pl") else e {
        CheckInvalid(e, Misuse.LimitExceeded)
        return
    }
    over_pl.Close(mut dev)
    Assert(false)
}

test "a device without ray queries refuses everything that needs them" (sys: &System) {
    var dev := try OpenStub(sys.heap, DefaultDeviceOptions)
    defer {
        Assert(dev.Close(sys.io).native == 0)
    }
    Assert(!dev.Features().ray_query)
    try CheckNoRayQuery(sys, mut dev)
}

// What Open gives for a feature the adapter lacks, and what a device opened
// without the feature answers, whether its adapter has it or not.
test "device rays: without the feature every way in answers Missing(RayQuery)" (sys: &System) {
    kind := match SelectedKind(sys) {
        some(k) { k }
        none { return }
    }
    var dev := try OpenDeviceForKind(sys.heap, sys.io, kind, DebugMode.Strict)
    defer AssertCleanLeaks(sys, dev)
    Assert(!dev.Features().ray_query)
    try CheckNoRayQuery(sys, mut dev)
    if !dev.Info().features.ray_query {
        var o := DefaultDeviceOptions
        o.backend = dev.Backend()
        o.adapter = some(dev.Info().id)
        o.software = kind.Eq(&"warp")
        o.features.ray_query = true
        with_rays := Open(sys.heap, sys.io, o) else e {
            CheckMissingRays(e)
            return
        }
        _ = with_rays.Close(sys.io)
        Assert(false)
    }
}

CheckMissingRays(e: Error) {
    match e {
        Missing(feature) { Assert(feature == Feature.RayQuery) }
        _ { Assert(false) }
    }
}

CheckNoRayQuery(sys: &System, dev: mut Device): Error!void {
    single := [TriangleCounts(vertices: 3, indices: 3)]
    var bd := DefaultBottomLevelDesc
    bd.geometries = &single
    var answers := 0
    _ = dev.BottomLevelSizes(bd) else e {
        CheckMissingRays(e)
        answers += 1
        Zero[AccelSizes]()
    }
    _ = dev.TopLevelSizes(DefaultTopLevelDesc) else e {
        CheckMissingRays(e)
        answers += 1
        Zero[AccelSizes]()
    }
    answers += MissingBottom(dev, bd)
    answers += MissingTop(dev)
    var input := NoBufferUsage
    input.accel_input = true
    answers += MissingBuffer(dev, input)
    var scratch := NoBufferUsage
    scratch.accel_scratch = true
    answers += MissingBuffer(dev, scratch)
    answers += MissingLayout(dev)
    code := ShaderCode(
        spirv: DecodeShader(sys.arena, RayQueryCsSpirvZ) else fail Unsupported,
        dxil: DecodeShader(sys.arena, RayQueryCsDxilZ) else fail Unsupported,
    )
    answers += MissingShader(dev, code)
    Assert(answers == 8)
}

MissingBottom(dev: mut Device, d: BottomLevelDesc): int {
    b := dev.NewBottomLevel(d) else e {
        CheckMissingRays(e)
        return 1
    }
    b.Close(dev)
    return 0
}

MissingTop(dev: mut Device): int {
    t := dev.NewTopLevel(DefaultTopLevelDesc) else e {
        CheckMissingRays(e)
        return 1
    }
    t.Close(dev)
    return 0
}

MissingBuffer(dev: mut Device, u: BufferUsage): int {
    b := dev.NewBuffer(256, u, "rays") else e {
        CheckMissingRays(e)
        return 1
    }
    b.Close(dev)
    return 0
}

MissingLayout(dev: mut Device): int {
    l := dev.NewBindGroupLayout(&[LayoutEntry(
        binding: 0,
        visibility: Visibility(vertex: false, fragment: false, compute: true),
        kind: BindingKind.TopLevel,
    )], "rays") else e {
        CheckMissingRays(e)
        return 1
    }
    l.Close(dev)
    return 0
}

MissingShader(dev: mut Device, code: ShaderCode): int {
    s := dev.NewShader(code, Stage.Compute, "CsMain", "rays") else e {
        CheckMissingRays(e)
        return 1
    }
    s.Close(dev)
    return 0
}
