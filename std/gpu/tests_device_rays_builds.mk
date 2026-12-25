// Why: a structure that is updated, rebuilt or given back while rays still
// use it is right only if every step waits for the one before it, and the
// memory of each goes when its last user is done.
//
// What: device tests of builds over time: moved and rebuilt geometry within
// one stream and across submissions, changed connectivity, several
// geometries, closed structures, abandoned builds, and a long alternation of
// updates and rebuilds that must leave nothing behind.
//
// How: a kernel moves the vertices on the GPU between builds, so nothing but
// barriers orders the steps. The rays then tell which geometry each trace saw.

import std.gpu.dx
import std.mem

// Squares in the strip whose builds have to fit the sizes reported for them.
const StripSquares: int = 500

// Adds an offset to the positions of a mesh, on the GPU.
linear struct MoveRig {
    cs: Shader
    bgl: BindGroupLayout
    pl: PipelineLayout
    pipe: ComputePipeline
}

MoveRig.New(sys: &System, dev: mut Device): Error!MoveRig {
    cs := try LoadShaderPair(
        sys.arena,
        dev,
        ShiftCsSpirvZ,
        ShiftCsDxilZ,
        Stage.Compute,
        "CsMain",
        "move_cs",
    )
    onerr cs.Close(dev)
    bgl := try dev.NewBindGroupLayout(&[StorageEntry(0, false, 4)], "move_bgl")
    onerr bgl.Close(dev)
    pl := try dev.NewPipelineLayout(&[&bgl], 16, "move_pl")
    onerr pl.Close(dev)
    pipe := try dev.NewComputePipeline(sys.io, &pl, &cs, "move_pipe")
    return MoveRig(cs, bgl, pl, pipe)
}

MoveRig.Close(self, dev: mut Device) {
    MoveRig(cs, bgl, pl, pipe) := self
    cs.Close(dev)
    bgl.Close(dev)
    pl.Close(dev)
    pipe.Close(dev)
}

MoveRig.Bind(&self, dev: mut Device, mesh: &TestMesh): Error!BindGroup {
    return try dev.NewBindGroup(&self.bgl, &[BindEntry(
        binding: 0,
        bound: Bound.Buffer(b: &mesh.vb, offset: 0, size: mesh.vertices * 12),
    )], "move_bg")
}

MoveRig.Move(&self, enc: mut Encoder, bg: &BindGroup, vertices: int, by: [3]f32) {
    var no_dyn: [0]u32 = []
    var imm: [16]u8 = [0; 16]
    for i in 0..3 {
        WriteLeF32(mut imm, i, by[i])
    }
    WriteLeU32(mut imm, 3, Cast[u32](vertices))
    var cp := enc.ComputePass("move")
    cp.SetPipeline(&self.pipe)
    cp.SetBindGroup(0, bg, &no_dyn)
    cp.SetImmediates(0, &imm)
    cp.Dispatch(vertices, 1, 1)
    cp.End()
}

PlaceOnce(bottom: &BottomLevel): Instance from bottom {
    return Instance(transform: IdentityPlacement, index: 7, mask: 0xFF, bottom)
}

LiveNative(dev: &Device): int {
    match &dev.state.Ref().native {
        .Vk(v) { return v.LiveNativeForTest() }
        .Stub(s) { return s.live_native }
        .Dx(d) { return d.LiveNativeForTest() }
    }
}

// Waits until everything given back is gone. It cannot fail, so it may follow
// the Close of a handle that an error would otherwise have to close.
Idle(sys: &System, dev: mut Device) {
    dev.WaitIdle(sys.io) else {
        Assert(false)
    }
}

// Builds top over a new bottom level, traces it, and closes the bottom level
// and its mesh while that work may not even have started.
SubmitAndClose(
    dev: mut Device,
    rig: &RayRig,
    top: &TopLevel,
    bg: &BindGroup,
): Error!void {
    mesh := try TestMesh.New(dev, &FlatTriangle, &OneFace)
    defer mesh.Close(dev)
    bottom := try NewTestBottom(dev, &[mesh.Counts()], false)
    defer bottom.Close(dev)
    var enc := try dev.Encoder("pending")
    onerr enc.Abandon()
    try enc.BuildBottomLevel(&bottom, &[mesh.Geometry()], &rig.scratch, 0)
    try enc.BuildTopLevel(top, &[PlaceOnce(&bottom)], &rig.scratch, 0)
    rig.Trace(mut enc, bg, 1, 0)
    try enc.Submit()
}

// Moves the mesh, brings the structures after it and traces into results
// 4 * step on. Step 1 updates the bottom level, the others build it.
RecordMoveStep(
    enc: mut Encoder,
    rig: &RayRig,
    move: &MoveRig,
    move_bg: &BindGroup,
    mesh: &TestMesh,
    bottom: &BottomLevel,
    top: &TopLevel,
    bg: &BindGroup,
    step: int,
): Error!void {
    by: [3][3]f32 = [[0.0, 0.0, 0.0], [100.0, 0.0, 1.0], [-50.0, 0.0, 0.0]]
    move.Move(enc, move_bg, mesh.vertices, by[step])
    if step == 1 {
        try enc.UpdateBottomLevel(bottom, &[mesh.Geometry()], &rig.scratch, 0)
    } else {
        try enc.BuildBottomLevel(bottom, &[mesh.Geometry()], &rig.scratch, 0)
    }
    try enc.BuildTopLevel(top, &[PlaceOnce(bottom)], &rig.scratch, 0)
    rig.Trace(enc, bg, 3, step * 4)
}

test "device rays: every trace sees the vertices moved before it and none moved after it" (sys: &System) {
    adapters := RayAdapters(sys)
    for ai in 0..adapters.Len() {
        var dev := try OpenRayDevice(sys, sys.heap, adapters[ai].id)
        defer AssertCleanLeaks(sys, dev)
        rig := try RayRig.New(sys, mut dev)
        defer rig.Close(mut dev)
        move := try MoveRig.New(sys, mut dev)
        defer move.Close(mut dev)
        mesh := try TestMesh.New(mut dev, &FlatTriangle, &OneFace)
        defer mesh.Close(mut dev)
        bottom := try NewTestBottom(mut dev, &[mesh.Counts()], true)
        defer bottom.Close(mut dev)
        top := try NewTestTop(mut dev, 1)
        defer top.Close(mut dev)
        bg := try rig.Bind(mut dev, &top)
        defer bg.Close(mut dev)
        move_bg := try move.Bind(mut dev, &mesh)
        defer move_bg.Close(mut dev)

        // Over the triangle as step 0, 1 and 2 leave it; the update takes it
        // far outside the bounds of the first build.
        rays := [RayDown(1.0, 2.0), RayDown(101.0, 2.0), RayDown(51.0, 2.0)]
        try dev.WriteBuffer(&rig.rays, 0, mem.SliceAsBytes(rays[..]))
        for split in [false, true] {
            try dev.WriteBuffer(&mesh.vb, 0, mem.SliceAsBytes(FlatTriangle[..]))
            if split {
                for step in 0..3 {
                    var enc := try dev.Encoder("one_step")
                    onerr enc.Abandon()
                    try RecordMoveStep(
                        mut enc,
                        &rig,
                        &move,
                        &move_bg,
                        &mesh,
                        &bottom,
                        &top,
                        &bg,
                        step,
                    )
                    try enc.Submit()
                }
            } else {
                var enc := try dev.Encoder("all_steps")
                onerr enc.Abandon()
                for step in 0..3 {
                    try RecordMoveStep(
                        mut enc,
                        &rig,
                        &move,
                        &move_bg,
                        &mesh,
                        &bottom,
                        &top,
                        &bg,
                        step,
                    )
                }
                try enc.Submit()
            }
            h := try rig.Hits(sys, mut dev)
            heights: [3]f64 = [5.0, 4.0, 4.0]
            for step in 0..3 {
                for ray in 0..3 {
                    got := h[step * 4 + ray]
                    if ray == step {
                        Assert(HitAt(got, heights[step], 0.25, 0.5))
                    } else {
                        Assert(Missed(got))
                    }
                }
            }
        }
    }
}

test "device rays: a build may change the connectivity and the number of geometries" (sys: &System) {
    adapters := RayAdapters(sys)
    for ai in 0..adapters.Len() {
        var dev := try OpenRayDevice(sys, sys.heap, adapters[ai].id)
        defer AssertCleanLeaks(sys, dev)
        rig := try RayRig.New(sys, mut dev)
        defer rig.Close(mut dev)
        // A square split along the diagonal from (0,0), and then along the
        // other one.
        corners: [12]f32 = [0.0, 0.0, 0.0, 4.0, 0.0, 0.0, 4.0, 4.0, 0.0, 0.0, 4.0, 0.0]
        splits: [12]u32 = [0, 1, 2, 0, 2, 3, 1, 2, 3, 1, 3, 0]
        square := try TestMesh.New(mut dev, &corners, &splits)
        defer square.Close(mut dev)
        // FlatTriangle at x = 20: 8 bytes of something else first, then one
        // position in every 20 bytes. Its indices start at the second word.
        loose: [16]f32 = [
            9.0,
            9.0,
            20.0,
            0.0,
            0.0,
            9.0,
            9.0,
            24.0,
            0.0,
            0.0,
            9.0,
            9.0,
            20.0,
            4.0,
            0.0,
            9.0,
        ]
        loose_faces: [4]u32 = [77, 0, 1, 2]
        far := try TestMesh.New(mut dev, &loose, &loose_faces)
        defer far.Close(mut dev)
        var first := square.Geometry()
        first.index_count = 6
        second := TriangleGeometry(
            vertices: &far.vb,
            vertex_offset: 8,
            vertex_stride: 20,
            vertex_count: 3,
            indices: &far.ib,
            index_offset: 4,
            index_count: 3,
        )
        bottom := try NewTestBottom(mut dev, &[
            TriangleCounts(vertices: 4, indices: 6),
            TriangleCounts(vertices: 3, indices: 3),
        ], false)
        defer bottom.Close(mut dev)
        top := try NewTestTop(mut dev, 1)
        defer top.Close(mut dev)
        bg := try rig.Bind(mut dev, &top)
        defer bg.Close(mut dev)
        rays := [
            RayDown(3.0, 1.0),
            RayDown(1.0, 3.0),
            RayDown(3.0, 3.0),
            RayDown(1.0, 1.0),
            RayDown(21.0, 2.0),
        ]
        try dev.WriteBuffer(&rig.rays, 0, mem.SliceAsBytes(rays[..]))

        var enc := try dev.Encoder("connectivity")
        onerr enc.Abandon()
        try enc.BuildBottomLevel(&bottom, &[first, second], &rig.scratch, 0)
        try enc.BuildTopLevel(&top, &[PlaceOnce(&bottom)], &rig.scratch, 0)
        rig.Trace(mut enc, &bg, rays.Len(), 0)
        var other := first
        other.index_offset = 24
        try enc.BuildBottomLevel(&bottom, &[other], &rig.scratch, 0)
        try enc.BuildTopLevel(&top, &[PlaceOnce(&bottom)], &rig.scratch, 0)
        rig.Trace(mut enc, &bg, rays.Len(), 5)
        // The same diagonal with only the triangle away from (0,0).
        other.index_count = 3
        try enc.BuildBottomLevel(&bottom, &[other], &rig.scratch, 0)
        try enc.BuildTopLevel(&top, &[PlaceOnce(&bottom)], &rig.scratch, 0)
        rig.Trace(mut enc, &bg, rays.Len(), 10)
        try enc.Submit()

        h := try rig.Hits(sys, mut dev)
        Assert(HitAt(h[0], 5.0, 0.5, 0.25) && h[0].geometry == 0 && h[0].face == 0)
        Assert(HitAt(h[1], 5.0, 0.25, 0.5) && h[1].geometry == 0 && h[1].face == 1)
        Assert(HitAt(h[4], 5.0, 0.25, 0.5) && h[4].geometry == 1 && h[4].face == 0)
        // (3,3) in (4,0) (4,4) (0,4), and (1,1) in (4,0) (0,4) (0,0).
        Assert(HitAt(h[7], 5.0, 0.5, 0.25) && h[7].geometry == 0 && h[7].face == 0)
        Assert(HitAt(h[8], 5.0, 0.25, 0.5) && h[8].geometry == 0 && h[8].face == 1)
        Assert(Missed(h[9]))
        Assert(HitAt(h[12], 5.0, 0.5, 0.25) && h[12].face == 0)
        Assert(Missed(h[13]))
        Assert(Missed(h[14]))
    }
}

test "device rays: builds stay inside the sizes reported, at an offset, for either preference" (sys: &System) {
    adapters := RayAdapters(sys)
    for ai in 0..adapters.Len() {
        for prefer in [BuildPreference.FastTrace, BuildPreference.FastBuild] {
            var dev := try OpenRayDevice(sys, sys.heap, adapters[ai].id)
            defer AssertCleanLeaks(sys, dev)
            rig := try RayRig.New(sys, mut dev)
            defer rig.Close(mut dev)
            // Enough triangles that every size is more than one step of 256:
            // a strip of squares along x, two triangles to a square.
            var corners := try sys.arena.Slice[f32]((StripSquares + 1) * 6)
            var faces := try sys.arena.Slice[u32](StripSquares * 6)
            for i in 0..(StripSquares + 1) {
                corners[i * 6] = Cast[f32](i)
                corners[i * 6 + 3] = Cast[f32](i)
                corners[i * 6 + 4] = 1.0
            }
            for i in 0..StripSquares {
                low := Cast[u32](i * 2)
                quad := [low, low + 2, low + 1, low + 1, low + 2, low + 3]
                (mut faces[(i * 6)..(i * 6 + 6)]).CopyFrom(&quad)
            }
            strip := try TestMesh.New(mut dev, corners[..], faces[..])
            defer strip.Close(mut dev)
            move := try MoveRig.New(sys, mut dev)
            defer move.Close(mut dev)
            move_bg := try move.Bind(mut dev, &strip)
            defer move_bg.Close(mut dev)

            counts := [strip.Counts()]
            var bd := DefaultBottomLevelDesc
            bd.geometries = &counts
            bd.updatable = true
            bd.prefer = prefer
            var td := DefaultTopLevelDesc
            td.max_instances = 64
            td.prefer = prefer
            low_sizes := try dev.BottomLevelSizes(bd)
            top_sizes := try dev.TopLevelSizes(td)
            Assert(low_sizes.result > 256 && low_sizes.build_scratch > 0 && low_sizes.update_scratch > 0)
            // One scratch buffer to a use, with exactly the reported bytes
            // behind the offset, so that one more would be past its end.
            for_build := try NewScratch(mut dev, 256 + low_sizes.build_scratch)
            defer for_build.Close(mut dev)
            for_update := try NewScratch(mut dev, 256 + low_sizes.update_scratch)
            defer for_update.Close(mut dev)
            for_top := try NewScratch(mut dev, 256 + top_sizes.build_scratch)
            defer for_top.Close(mut dev)
            bottom := try dev.NewBottomLevel(bd)
            defer bottom.Close(mut dev)
            top := try dev.NewTopLevel(td)
            defer top.Close(mut dev)
            bg := try rig.Bind(mut dev, &top)
            defer bg.Close(mut dev)

            // 64 strips, each 2 above the last in y. The rays meet the first
            // square of the first strip and the last square of the last one.
            var placed := [PlaceOnce(&bottom); 64]
            for i in 0..placed.Len() {
                placed[i].transform[7] = Cast[f32](i * 2)
                placed[i].index = Cast[u32](i)
            }
            far := Cast[f32](StripSquares - 1)
            rays := [RayDown(0.25, 0.25), RayDown(far + 0.75, 126.75)]
            try dev.WriteBuffer(&rig.rays, 0, mem.SliceAsBytes(rays[..]))

            var enc := try dev.Encoder("exact_sizes")
            onerr enc.Abandon()
            try enc.BuildBottomLevel(&bottom, &[strip.Geometry()], &for_build, 256)
            try enc.BuildTopLevel(&top, &placed, &for_top, 256)
            rig.Trace(mut enc, &bg, 2, 0)
            move.Move(mut enc, &move_bg, strip.vertices, [0.0, 0.0, 1.0])
            try enc.UpdateBottomLevel(&bottom, &[strip.Geometry()], &for_update, 256)
            try enc.BuildTopLevel(&top, &placed, &for_top, 256)
            rig.Trace(mut enc, &bg, 2, 2)
            try enc.Submit()

            // (0.25, 0.25) in (0,0) (1,0) (0,1), and (0.75, 0.75) in
            // (0,1) (1,0) (1,1): u (1,-1) + v (1,0) = (0.75, -0.25).
            h := try rig.Hits(sys, mut dev)
            last := Cast[u32](StripSquares * 2 - 1)
            for step in 0..2 {
                height := if step == 0 { 5.0 } else { 4.0 }
                near := h[step * 2]
                Assert(HitAt(near, height, 0.25, 0.25) && near.index == 0 && near.face == 0)
                end := h[step * 2 + 1]
                Assert(HitAt(end, height, 0.25, 0.5) && end.index == 63 && end.face == last)
            }
        }
    }
}

test "device rays: two million triangles fit in one structure and its scratch" (sys: &System) {
    adapters := RayAdapters(sys)
    for ai in 0..adapters.Len() {
        var dev := try OpenRayDevice(sys, sys.heap, adapters[ai].id)
        defer AssertCleanLeaks(sys, dev)
        // A square grid of 1,024 by 1,024 vertices, two triangles to a cell.
        counts := [TriangleCounts(vertices: 1048576, indices: 6279174)]
        var d := DefaultBottomLevelDesc
        d.geometries = &counts
        sizes := try dev.BottomLevelSizes(d)
        _ = sys.Print(
            "result {r}, scratch {s}\n",
            (r: sizes.result, s: sizes.build_scratch),
        ) else {}
        bottom := try dev.NewBottomLevel(d)
        defer bottom.Close(mut dev)
        scratch := try NewScratch(mut dev, sizes.build_scratch)
        defer scratch.Close(mut dev)
    }
}

test "device rays: instance records lie on multiples of 16, whatever was uploaded before" (sys: &System) {
    adapters := RayAdapters(sys)
    for ai in 0..adapters.Len() {
        var dev := try OpenRayDevice(sys, sys.heap, adapters[ai].id)
        defer AssertCleanLeaks(sys, dev)
        // A small neighbour, so that the upload ring starts inside its block.
        var u := NoBufferUsage
        u.map_write = true
        u.copy_src = true
        small := try dev.NewBuffer(4, u, "small")
        defer small.Close(mut dev)
        record: [64]u8 = [0; 64]
        match mut dev.state.Mut().native {
            .Vk(v) {
                first := try v.StageInstances(record[0..4])
                second := try v.StageInstances(&record)
                Assert(first % 256 == 0 && second == first + 16)
            }
            .Dx(d) {
                first := try d.StageInstances(record[0..4])
                second := try d.StageInstances(&record)
                Assert(first % 256 == 0 && second == first + 16)
            }
            .Stub(..) { Assert(false) }
        }
    }
}

test "device rays: a top level built from nothing is all misses, also as the first build" (sys: &System) {
    adapters := RayAdapters(sys)
    for ai in 0..adapters.Len() {
        var dev := try OpenRayDevice(sys, sys.heap, adapters[ai].id)
        defer AssertCleanLeaks(sys, dev)
        rig := try RayRig.New(sys, mut dev)
        defer rig.Close(mut dev)
        rays := [RayDown(1.0, 2.0)]
        try dev.WriteBuffer(&rig.rays, 0, mem.SliceAsBytes(rays[..]))
        top := try NewTestTop(mut dev, 1)
        defer top.Close(mut dev)
        bg := try rig.Bind(mut dev, &top)
        defer bg.Close(mut dev)
        none_placed: [0]Instance = []
        var enc := try dev.Encoder("empty")
        onerr enc.Abandon()
        try enc.BuildTopLevel(&top, &none_placed, &rig.scratch, 0)
        rig.Trace(mut enc, &bg, 1, 0)
        try enc.Submit()
        h := try rig.Hits(sys, mut dev)
        Assert(Missed(h[0]))
    }
}

test "device rays: a closed structure lives until the last work and top level that use it" (sys: &System) {
    adapters := RayAdapters(sys)
    for ai in 0..adapters.Len() {
        var dev := try OpenRayDevice(sys, sys.heap, adapters[ai].id)
        defer AssertCleanLeaks(sys, dev)
        rig := try RayRig.New(sys, mut dev)
        defer rig.Close(mut dev)
        rays := [RayDown(1.0, 2.0)]
        try dev.WriteBuffer(&rig.rays, 0, mem.SliceAsBytes(rays[..]))
        try dev.WaitIdle(sys.io)
        baseline := LiveNative(&dev)

        top := try NewTestTop(mut dev, 1)
        onerr top.Close(mut dev)
        bg := try rig.Bind(mut dev, &top)
        onerr bg.Close(mut dev)
        with_top := LiveNative(&dev)
        try SubmitAndClose(mut dev, &rig, &top, &bg)
        try dev.WaitIdle(sys.io)
        Assert(LiveNative(&dev) > with_top)

        // The top level still traces what it was built from.
        var again := try dev.Encoder("held")
        onerr again.Abandon()
        rig.Trace(mut again, &bg, 1, 1)
        try again.Submit()
        h := try rig.Hits(sys, mut dev)
        Assert(HitAt(h[0], 5.0, 0.25, 0.5) && HitAt(h[1], 5.0, 0.25, 0.5))

        // Built from nothing, it lets the bottom level go.
        none_placed: [0]Instance = []
        var empty := try dev.Encoder("empty")
        onerr empty.Abandon()
        try empty.BuildTopLevel(&top, &none_placed, &rig.scratch, 0)
        rig.Trace(mut empty, &bg, 1, 0)
        try empty.Submit()
        g := try rig.Hits(sys, mut dev)
        Assert(Missed(g[0]))
        try dev.WaitIdle(sys.io)
        Assert(LiveNative(&dev) == with_top)

        // The bind group outlives the handle it was made from.
        top.Close(mut dev)
        Idle(sys, mut dev)
        Assert(LiveNative(&dev) == with_top)
        bg.Close(mut dev)
        Idle(sys, mut dev)
        Assert(LiveNative(&dev) == baseline)
    }
}

test "device rays: an abandoned stream leaves every structure as it was" (sys: &System) {
    adapters := RayAdapters(sys)
    for ai in 0..adapters.Len() {
        var dev := try OpenRayDevice(sys, sys.heap, adapters[ai].id)
        defer AssertCleanLeaks(sys, dev)
        rig := try RayRig.New(sys, mut dev)
        defer rig.Close(mut dev)
        rays := [RayDown(1.0, 2.0)]
        try dev.WriteBuffer(&rig.rays, 0, mem.SliceAsBytes(rays[..]))
        mesh := try TestMesh.New(mut dev, &FlatTriangle, &OneFace)
        defer mesh.Close(mut dev)
        bottom := try NewTestBottom(mut dev, &[mesh.Counts()], true)
        defer bottom.Close(mut dev)
        top := try NewTestTop(mut dev, 2)
        defer top.Close(mut dev)
        bg := try rig.Bind(mut dev, &top)
        defer bg.Close(mut dev)
        var enc := try dev.Encoder("kept")
        onerr enc.Abandon()
        try {
            enc.BuildBottomLevel(&bottom, &[mesh.Geometry()], &rig.scratch, 0)
            enc.BuildTopLevel(&top, &[PlaceOnce(&bottom)], &rig.scratch, 0)
            enc.Submit()
            dev.WaitIdle(sys.io)
        }
        baseline := LiveNative(&dev)

        unused := try NewTestBottom(mut dev, &[mesh.Counts()], false)
        onerr unused.Close(mut dev)
        var dropped := try dev.Encoder("dropped")
        dropped.BuildBottomLevel(&unused, &[mesh.Geometry()], &rig.scratch, 0) else {
            Assert(false)
        }
        dropped.BuildTopLevel(
            &top,
            &[PlaceOnce(&unused), PlaceOnce(&bottom)],
            &rig.scratch,
            0,
        ) else {
            Assert(false)
        }
        // Last, so that it would leave the top level out of date.
        dropped.UpdateBottomLevel(&bottom, &[mesh.Geometry()], &rig.scratch, 0) else {
            Assert(false)
        }
        dropped.Abandon()
        unused.Close(mut dev)

        var traced := try dev.Encoder("traced")
        onerr traced.Abandon()
        rig.Trace(mut traced, &bg, 1, 0)
        try traced.Submit()
        h := try rig.Hits(sys, mut dev)
        Assert(HitAt(h[0], 5.0, 0.25, 0.5) && h[0].index == 7)
        // The unused structure waited for the submission after its last use.
        Idle(sys, mut dev)
        Assert(LiveNative(&dev) == baseline)
    }
}

test "device rays: 600 frames of updates and rebuilds settle and leave nothing behind" (sys: &System) {
    adapters := RayAdapters(sys)
    for ai in 0..adapters.Len() {
        counts := dx.NewCountingHeapState(sys.heap.Alloc())
        heap := dx.MakeCountingHeap(&counts)
        var dev := try OpenRayDevice(sys, &heap, adapters[ai].id)
        defer AssertCleanLeaks(sys, dev)
        rig := try RayRig.New(sys, mut dev)
        defer rig.Close(mut dev)
        move := try MoveRig.New(sys, mut dev)
        defer move.Close(mut dev)
        mesh := try TestMesh.New(mut dev, &FlatTriangle, &OneFace)
        defer mesh.Close(mut dev)
        move_bg := try move.Bind(mut dev, &mesh)
        defer move_bg.Close(mut dev)
        rays := [RayDown(1.0, 2.0), RayDown(11.0, 2.0)]
        try dev.WriteBuffer(&rig.rays, 0, mem.SliceAsBytes(rays[..]))
        try dev.WaitIdle(sys.io)
        baseline := LiveNative(&dev)

        bottom := try NewTestBottom(mut dev, &[mesh.Counts()], true)
        onerr bottom.Close(mut dev)
        top := try NewTestTop(mut dev, 1)
        onerr top.Close(mut dev)
        bg := try rig.Bind(mut dev, &top)
        onerr bg.Close(mut dev)
        // First with up to four frames in flight. Each needs an upload chunk
        // of its own, and how many overlap depends on the GPU's pace, so a new
        // chunk may come late. Allocations count in the second half, where
        // every frame waits for its result.
        var before: i64 = 0
        for f in 0..600 {
            if f == 300 {
                try dev.WaitIdle(sys.io)
                before = dx.CountingHeapAllocs(&counts).allocs
            }
            var enc := try dev.Encoder("frame")
            onerr enc.Abandon()
            // Out to x = 10 in even frames, back in odd ones; every third
            // frame builds, so both moves meet both ways to follow them.
            out := f % 2 == 0
            move.Move(mut enc, &move_bg, 3, [if out { 10.0 } else { -10.0 }, 0.0, 0.0])
            if f % 3 == 0 {
                try enc.BuildBottomLevel(&bottom, &[mesh.Geometry()], &rig.scratch, 0)
            } else {
                try enc.UpdateBottomLevel(&bottom, &[mesh.Geometry()], &rig.scratch, 0)
            }
            try enc.BuildTopLevel(&top, &[PlaceOnce(&bottom)], &rig.scratch, 0)
            rig.Trace(mut enc, &bg, 2, 0)
            try enc.Submit()
            if f >= 300 || f % 4 == 3 {
                h := try rig.Hits(sys, mut dev)
                Assert(HitAt(h[if out { 1 } else { 0 }], 5.0, 0.25, 0.5))
                Assert(Missed(h[if out { 0 } else { 1 }]))
            }
        }
        try dev.WaitIdle(sys.io)
        Assert(dx.CountingHeapAllocs(&counts).allocs == before)
        bottom.Close(mut dev)
        top.Close(mut dev)
        bg.Close(mut dev)
        Idle(sys, mut dev)
        Assert(LiveNative(&dev) == baseline)
    }
}
