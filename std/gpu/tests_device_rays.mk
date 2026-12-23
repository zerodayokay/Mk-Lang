// Why: whether a ray finds a triangle depends on the driver, the bounds it
// built and the barriers around them, so only traced rays can show that
// builds, updates and instances are right.
//
// What: the kernel, buffers and meshes every ray test shares, and device
// tests of what a ray reports: one triangle, then placed instances. The tests
// of builds over time are in tests_device_rays_builds.mk.
//
// How: a kernel traces one ray per group and writes what it hit. Expected
// distances, barycentrics and facings are worked out by hand from triangles
// with small whole coordinates.

import std.math
import std.mem

const MaxTestRays: int = 16
// Room for every build of these tests; they all start at offset 0 of it.
const TestScratchBytes: int = 1024 * 1024

// One ray as the kernel reads it.
struct TestRay {
    origin: [3]f32
    t_min: f32
    dir: [3]f32
    t_max: f32
    mask: u32
    pad: [3]u32
}

// One result as the kernel writes it; all zero for a miss.
struct TestHit {
    kind: u32
    t: f32
    u: f32
    v: f32
    index: u32
    geometry: u32
    face: u32
    front: u32
}

// A ray down the z axis from height 5 over (x, y), as most tests use.
RayDown(x: f32, y: f32): TestRay {
    return TestRay(
        origin: [x, y, 5.0],
        t_min: 0.0,
        dir: [0.0, 0.0, -1.0],
        t_max: 100.0,
        mask: 0xFF,
        ..zero
    )
}

// The pipeline and the buffers every ray test traces with. The scratch
// buffer serves all builds, so each has to wait for the one before it.
linear struct RayRig {
    cs: Shader
    bgl: BindGroupLayout
    pl: PipelineLayout
    pipe: ComputePipeline
    rays: Buffer
    hits: Buffer
    readback: Buffer
    scratch: Buffer
}

RayRig.New(sys: &System, dev: mut Device): Error!RayRig {
    cs := try LoadShaderPair(
        sys.arena,
        dev,
        RayQueryCsSpirvZ,
        RayQueryCsDxilZ,
        Stage.Compute,
        "CsMain",
        "ray_cs",
    )
    onerr cs.Close(dev)
    ray_bytes := SizeOf[TestRay]()
    hit_bytes := SizeOf[TestHit]()
    compute := Visibility(vertex: false, fragment: false, compute: true)
    bgl := try dev.NewBindGroupLayout(&[
        LayoutEntry(binding: 0, visibility: compute, kind: BindingKind.TopLevel),
        LayoutEntry(
            binding: 1,
            visibility: compute,
            kind: BindingKind.Storage(read_only: true, min_size: ray_bytes, stride: ray_bytes),
        ),
        LayoutEntry(
            binding: 2,
            visibility: compute,
            kind: BindingKind.Storage(read_only: false, min_size: hit_bytes, stride: hit_bytes),
        ),
    ], "ray_bgl")
    onerr bgl.Close(dev)
    pl := try dev.NewPipelineLayout(&[&bgl], 0, "ray_pl")
    onerr pl.Close(dev)
    pipe := try dev.NewComputePipeline(sys.io, &pl, &cs, "ray_pipe")
    onerr pipe.Close(dev)
    rays := try NewStorageBuffer(dev, MaxTestRays * ray_bytes, "rays")
    onerr rays.Close(dev)
    hits := try NewStorageBuffer(dev, MaxTestRays * hit_bytes, "hits")
    onerr hits.Close(dev)
    readback := try NewReadbackBuffer(dev, MaxTestRays * hit_bytes, "hits_rb")
    onerr readback.Close(dev)
    scratch := try NewScratch(dev, TestScratchBytes)
    return RayRig(cs, bgl, pl, pipe, rays, hits, readback, scratch)
}

RayRig.Close(self, dev: mut Device) {
    RayRig(cs, bgl, pl, pipe, rays, hits, readback, scratch) := self
    cs.Close(dev)
    bgl.Close(dev)
    pl.Close(dev)
    pipe.Close(dev)
    rays.Close(dev)
    hits.Close(dev)
    readback.Close(dev)
    scratch.Close(dev)
}

RayRig.Bind(&self, dev: mut Device, top: &TopLevel): Error!BindGroup {
    return try dev.NewBindGroup(&self.bgl, &[
        BindEntry(binding: 0, bound: Bound.TopLevel(t: top)),
        BindEntry(
            binding: 1,
            bound: Bound.Buffer(b: &self.rays, offset: 0, size: MaxTestRays * SizeOf[TestRay]()),
        ),
        BindEntry(
            binding: 2,
            bound: Bound.Buffer(b: &self.hits, offset: 0, size: MaxTestRays * SizeOf[TestHit]()),
        ),
    ], "ray_bg")
}

// Records n traces of the rays last written, and the copy that brings the
// hits back as results at to at + n.
RayRig.Trace(&self, enc: mut Encoder, bg: &BindGroup, n: int, at: int) {
    var no_dyn: [0]u32 = []
    var cp := enc.ComputePass("trace")
    cp.SetPipeline(&self.pipe)
    cp.SetBindGroup(0, bg, &no_dyn)
    cp.Dispatch(n, 1, 1)
    cp.End()
    hit_bytes := SizeOf[TestHit]()
    enc.CopyBuffer(&self.hits, 0, &self.readback, at * hit_bytes, n * hit_bytes)
}

RayRig.Hits(&self, sys: &System, dev: mut Device): Error![MaxTestRays]TestHit {
    mr := try dev.MapRead(sys.io, &self.readback, 0, MaxTestRays * SizeOf[TestHit]())
    b := mr.Bytes()
    var out: [MaxTestRays]TestHit = [Zero[TestHit](); MaxTestRays]
    for i in 0..MaxTestRays {
        w := i * 8
        out[i] = TestHit(
            kind: ReadLeU32(b, w),
            t: ReadLeF32(b, w + 1),
            u: ReadLeF32(b, w + 2),
            v: ReadLeF32(b, w + 3),
            index: ReadLeU32(b, w + 4),
            geometry: ReadLeU32(b, w + 5),
            face: ReadLeU32(b, w + 6),
            front: ReadLeU32(b, w + 7),
        )
    }
    mr.Unmap()
    return out
}

// Whether h is a hit at distance t with weights u and v of the second and
// third vertex.
HitAt(h: TestHit, t: f64, u: f64, v: f64): bool {
    near := math.Abs(f64(h.t) - t) < 1e-4 && math.Abs(f64(h.u) - u) < 1e-4 && math.Abs(f64(h.v) - v) < 1e-4
    return h.kind == 1 && near
}

Missed(h: TestHit): bool {
    return h.kind == 0
}

NewGeometryBuffer(dev: mut Device, bytes: []u8, label: str): Error!Buffer {
    var u := NoBufferUsage
    u.accel_input = true
    u.storage = true
    u.copy_dst = true
    b := try dev.NewBuffer(bytes.Len(), u, label)
    onerr b.Close(dev)
    try dev.WriteBuffer(&b, 0, bytes)
    return b
}

NewScratch(dev: mut Device, size: int): Error!Buffer {
    var u := NoBufferUsage
    u.accel_scratch = true
    return try dev.NewBuffer(size, u, "scratch")
}

// Tightly packed positions with their indices.
linear struct TestMesh {
    vb: Buffer
    ib: Buffer
    vertices: int
    indices: int
}

TestMesh.New(dev: mut Device, positions: []f32, indices: []u32): Error!TestMesh {
    vb := try NewGeometryBuffer(dev, mem.SliceAsBytes(positions), "mesh_vb")
    onerr vb.Close(dev)
    ib := try NewGeometryBuffer(dev, mem.SliceAsBytes(indices), "mesh_ib")
    return TestMesh(vb, ib, vertices: positions.Len() / 3, indices: indices.Len())
}

TestMesh.Close(self, dev: mut Device) {
    TestMesh(vb, ib, ..) := self
    vb.Close(dev)
    ib.Close(dev)
}

TestMesh.Counts(&self): TriangleCounts {
    return TriangleCounts(vertices: self.vertices, indices: self.indices)
}

TestMesh.Geometry(&self): TriangleGeometry from self {
    return TriangleGeometry(
        vertices: &self.vb,
        vertex_offset: 0,
        vertex_stride: 12,
        vertex_count: self.vertices,
        indices: &self.ib,
        index_offset: 0,
        index_count: self.indices,
    )
}

NewTestBottom(dev: mut Device, counts: []TriangleCounts, updatable: bool): Error!BottomLevel {
    var d := DefaultBottomLevelDesc
    d.geometries = counts
    d.updatable = updatable
    d.label = "bottom"
    return try dev.NewBottomLevel(d)
}

NewTestTop(dev: mut Device, instances: int): Error!TopLevel {
    var d := DefaultTopLevelDesc
    d.max_instances = instances
    d.label = "top"
    return try dev.NewTopLevel(d)
}

const IdentityPlacement: [12]f32 = [1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0]

// The triangle (0,0,0) (4,0,0) (0,4,0), whose normal points up the z axis.
const FlatTriangle: [9]f32 = [0.0, 0.0, 0.0, 4.0, 0.0, 0.0, 0.0, 4.0, 0.0]
const OneFace: [3]u32 = [0, 1, 2]

RayFeatures(): Features {
    var f := NoFeatures
    f.ray_query = true
    return f
}

HasRayQuery(f: &Features): bool {
    return f.ray_query
}

OpenRayDevice(sys: &System, heap: &Heap, id: AdapterId): Error!Device from heap {
    return try OpenStrict(sys, heap, id, RayFeatures())
}

RayAdapters(sys: &System): List[AdapterInfo] from sys.arena {
    return AdaptersWith(sys, HasRayQuery)
}

test "device rays: one triangle gives distance, barycentrics, ids and facing" (sys: &System) {
    adapters := RayAdapters(sys)
    for ai in 0..adapters.Len() {
        var dev := try OpenRayDevice(sys, sys.heap, adapters[ai].id)
        defer AssertCleanLeaks(sys, dev)
        rig := try RayRig.New(sys, mut dev)
        defer rig.Close(mut dev)
        mesh := try TestMesh.New(mut dev, &FlatTriangle, &OneFace)
        defer mesh.Close(mut dev)
        bottom := try NewTestBottom(mut dev, &[mesh.Counts()], false)
        defer bottom.Close(mut dev)
        top := try NewTestTop(mut dev, 1)
        defer top.Close(mut dev)
        bg := try rig.Bind(mut dev, &top)
        defer bg.Close(mut dev)

        // From above, from below, past the long edge, and with no mask bit.
        var rays: [4]TestRay = [RayDown(1.0, 2.0); 4]
        rays[1].origin = [1.0, 2.0, -3.0]
        rays[1].dir = [0.0, 0.0, 1.0]
        rays[2].origin = [3.0, 3.0, 5.0]
        rays[3].mask = 0
        try dev.WriteBuffer(&rig.rays, 0, mem.SliceAsBytes(rays[..]))

        var enc := try dev.Encoder("one_triangle")
        onerr enc.Abandon()
        try enc.BuildBottomLevel(&bottom, &[mesh.Geometry()], &rig.scratch, 0)
        placed := [Instance(
            transform: IdentityPlacement,
            index: 0xABCDEF,
            mask: 0xFF,
            bottom: &bottom,
        )]
        try enc.BuildTopLevel(&top, &placed, &rig.scratch, 0)
        rig.Trace(mut enc, &bg, rays.Len(), 0)
        try enc.Submit()

        h := try rig.Hits(sys, mut dev)
        // (1,2) = 1/4 of the edge to (4,0) and 1/2 of the edge to (0,4).
        Assert(HitAt(h[0], 5.0, 0.25, 0.5))
        Assert(h[0].index == 0xABCDEF && h[0].geometry == 0 && h[0].face == 0)
        Assert(h[0].front == 1)
        Assert(HitAt(h[1], 3.0, 0.25, 0.5))
        Assert(h[1].front == 0)
        Assert(Missed(h[2]))
        Assert(Missed(h[3]))
    }
}

test "device rays: instances of one triangle are placed, masked and numbered apart" (sys: &System) {
    adapters := RayAdapters(sys)
    for ai in 0..adapters.Len() {
        var dev := try OpenRayDevice(sys, sys.heap, adapters[ai].id)
        defer AssertCleanLeaks(sys, dev)
        rig := try RayRig.New(sys, mut dev)
        defer rig.Close(mut dev)
        mesh := try TestMesh.New(mut dev, &FlatTriangle, &OneFace)
        defer mesh.Close(mut dev)
        bottom := try NewTestBottom(mut dev, &[mesh.Counts()], false)
        defer bottom.Close(mut dev)
        top := try NewTestTop(mut dev, 8)
        defer top.Close(mut dev)
        bg := try rig.Bind(mut dev, &top)
        defer bg.Close(mut dev)

        // Every ray below aims at the image of (1, 2, 0), so the weights are
        // 1/4 and 1/2 wherever the instance put the triangle.
        placements: [8][12]f32 = [
            // As it is.
            [1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0],
            // Moved to (10, 0, -2).
            [1.0, 0.0, 0.0, 10.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, -2.0],
            // A quarter turn about z, x to y, then moved to (30, 0, 0).
            [0.0, -1.0, 0.0, 30.0, 1.0, 0.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0],
            // Mirrored in x, then moved to (50, 0, 0).
            [-1.0, 0.0, 0.0, 50.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0],
            // Scaled by (2, 0.5, 3), then moved to (70, 0, 1).
            [2.0, 0.0, 0.0, 70.0, 0.0, 0.5, 0.0, 0.0, 0.0, 0.0, 3.0, 1.0],
            // A half turn about x, then moved to (90, 0, 0): seen from below.
            [1.0, 0.0, 0.0, 90.0, 0.0, -1.0, 0.0, 0.0, 0.0, 0.0, -1.0, 0.0],
            // Two layers over each other at (110, 0), heights 2 and 0.
            [1.0, 0.0, 0.0, 110.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 2.0],
            [1.0, 0.0, 0.0, 110.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0],
        ]
        masks: [8]u8 = [0xFF, 0x02, 0xFF, 0xFF, 0xFF, 0xFF, 0x10, 0x20]
        var placed := [Instance(
            transform: IdentityPlacement,
            index: 100,
            mask: 0xFF,
            bottom: &bottom,
        ); 8]
        for i in 0..placed.Len() {
            placed[i].transform = placements[i]
            placed[i].index += Cast[u32](i)
            placed[i].mask = masks[i]
        }

        var rays: [13]TestRay = [RayDown(1.0, 2.0); 13]
        rays[1] = RayDown(11.0, 2.0)
        rays[2] = RayDown(28.0, 1.0)
        rays[3] = RayDown(49.0, 2.0)
        rays[4] = RayDown(72.0, 1.0)
        rays[5] = RayDown(91.0, -2.0)
        // The layers from above, from below, and with a mask that sees only
        // the lower one.
        rays[6] = RayDown(111.0, 2.0)
        rays[7] = RayDown(111.0, 2.0)
        rays[7].origin[2] = -5.0
        rays[7].dir[2] = 1.0
        rays[8] = RayDown(111.0, 2.0)
        rays[8].mask = 0x20
        // Masks that share no bit, then one bit, with instance 1.
        rays[9] = RayDown(11.0, 2.0)
        rays[9].mask = 0xFD
        rays[10] = RayDown(11.0, 2.0)
        rays[10].mask = 0x03
        // Where the mirrored triangle would be without its mirror.
        rays[11] = RayDown(51.0, 2.0)
        rays[12] = RayDown(49.0, 2.0)
        rays[12].origin[2] = -5.0
        rays[12].dir[2] = 1.0
        try dev.WriteBuffer(&rig.rays, 0, mem.SliceAsBytes(rays[..]))

        var enc := try dev.Encoder("instances")
        onerr enc.Abandon()
        try enc.BuildBottomLevel(&bottom, &[mesh.Geometry()], &rig.scratch, 0)
        try enc.BuildTopLevel(&top, &placed, &rig.scratch, 0)
        rig.Trace(mut enc, &bg, rays.Len(), 0)
        try enc.Submit()

        h := try rig.Hits(sys, mut dev)
        heights: [5]f64 = [5.0, 7.0, 5.0, 5.0, 4.0]
        for i in 0..heights.Len() {
            Assert(HitAt(h[i], heights[i], 0.25, 0.5))
            // The ray runs against the normal in the triangle's own space, so
            // its front shows, the mirrored instance's too.
            Assert(h[i].front == 1 && h[i].index == Cast[u32](100 + i))
        }
        Assert(HitAt(h[5], 5.0, 0.25, 0.5) && h[5].index == 105 && h[5].front == 0)
        Assert(HitAt(h[6], 3.0, 0.25, 0.5) && h[6].index == 106 && h[6].front == 1)
        Assert(HitAt(h[7], 5.0, 0.25, 0.5) && h[7].index == 107 && h[7].front == 0)
        Assert(HitAt(h[8], 5.0, 0.25, 0.5) && h[8].index == 107 && h[8].front == 1)
        Assert(Missed(h[9]))
        Assert(HitAt(h[10], 7.0, 0.25, 0.5) && h[10].index == 101)
        Assert(Missed(h[11]))
        // The mirrored triangle from below shows its back.
        Assert(HitAt(h[12], 5.0, 0.25, 0.5) && h[12].index == 103 && h[12].front == 0)
    }
}
