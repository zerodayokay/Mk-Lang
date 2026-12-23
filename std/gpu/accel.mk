// Why: a compute shader can trace rays only through acceleration structures,
// which a program has to size, own and keep alive like any other resource.
//
// What: BuildPreference, TriangleCounts, BottomLevelDesc, BottomLevel,
// TopLevelDesc, TopLevel, AccelSizes, and their Device creation and Close
// methods. Encoder's build calls are in accelbuild.mk.
//
// How: both levels share one slot table. An entry owns the native structure
// and the buffer it lives in, and a top level holds a reference to every
// bottom level of its last build.

import std.gpu.dx
import std.gpu.vk

/// What a build optimises for.
export open enum BuildPreference {
    /// Faster rays, slower builds: geometry built once and traced often.
    FastTrace
    /// Faster builds, slower rays: geometry rebuilt almost every frame.
    FastBuild
}

/// The size of one triangle geometry: its vertices and its u32 indices,
/// three to a triangle.
export struct TriangleCounts {
    export vertices: int
    export indices: int
}

/// The largest build a bottom level must hold. Start from
/// DefaultBottomLevelDesc and set geometries.
export struct BottomLevelDesc {
    /// One entry per geometry, 1 to 65,536 of them. A build may use fewer
    /// geometries, and fewer vertices and indices in each.
    export geometries: []TriangleCounts
    export prefer: BuildPreference
    /// Allows UpdateBottomLevel, at some cost in memory and ray speed.
    export updatable: bool
    export label: str
    sealed: u8
}

/// No geometry yet, FastTrace, not updatable.
export const DefaultBottomLevelDesc: BottomLevelDesc = BottomLevelDesc(
    geometries: [],
    prefer: BuildPreference.FastTrace,
    updatable: false,
    label: "",
    sealed: 0,
)

/// The largest build a top level must hold. Start from DefaultTopLevelDesc.
export struct TopLevelDesc {
    /// 1 to 16,777,215.
    export max_instances: int
    export prefer: BuildPreference
    export label: str
    sealed: u8
}

/// One instance, FastTrace.
export const DefaultTopLevelDesc: TopLevelDesc = TopLevelDesc(
    max_instances: 1,
    prefer: BuildPreference.FastTrace,
    label: "",
    sealed: 0,
)

/// The bytes an acceleration structure takes, each a multiple of 256.
export struct AccelSizes {
    /// Device memory the structure holds while it lives.
    export result: int
    /// Scratch memory a build reads and writes.
    export build_scratch: int
    /// Scratch memory an update reads and writes; 0 when not updatable.
    export update_scratch: int
}

/// Triangles in their own space, ready for instances to place. Linear: end it
/// with Close.
export linear struct BottomLevel {
    slot: u32
    generation: u32
    device: u32
}

/// Instances of bottom levels: what a shader traces. Linear: end it with Close.
export linear struct TopLevel {
    slot: u32
    generation: u32
    device: u32
}

// Limits both APIs guarantee, but for the geometry count: each geometry is a
// command of the stream, which holds a million.
const MaxGeometries: int = 65536
const MaxPrimitives: int = 536870911
const MaxInstances: int = 16777215
const MaxVertices: int = 0xFFFFFFFF
const MaxTopLevelsPerStage: int = 16
const AccelAlignment: int = 256

struct AccelEntry {
    kind: AccelKind
    // The largest counts a build may use, then the last build's counts.
    reserved: HeapList[TriangleCounts]
    built: HeapList[TriangleCounts]
    max_instances: int
    // A top level's bottom levels, each once, each with a reference.
    bottoms: HeapList[u32]
    sizes: AccelSizes
    // DeviceState.build_count at the last build or update; 0 before the first.
    build: u64
    // The build_count at which a top level was last found up to date.
    checked: u64
    // The build that last collected this bottom level.
    collected: u64
    body: AccelBody
}

// The native structure, and the buffer it lives in.
struct AccelBody {
    buf_slot: u32
    native_handle: u64
    address: u64
}

// What every build of a structure states alike.
struct AccelKind {
    top: bool
    fast_trace: bool
    updatable: bool
}

AccelEntry.Free(self, a: &Alloc) {
    AccelEntry(reserved, built, bottoms, ..) := self
    reserved.Free(a)
    built.Free(a)
    bottoms.Free(a)
}

// What a build replaced, for Encoder.Abandon.
struct AccelUndo {
    slot: u32
    old_build: u64
    // Where its old lists start in CommandStream.old_counts and old_bottoms.
    counts_at: int
    bottoms_at: int
}

// An instance as both APIs read it: the matrix, then index and mask, then
// flags, then the bottom level's address.
struct InstanceRecord {
    transform: [12]f32
    index_mask: u32
    flags: u32
    bottom: u64
}

// The rule one geometry's counts obey, alone and against a reservation.
CountsFit(c: TriangleCounts, most: TriangleCounts): bool {
    return c.vertices >= 1 && c.vertices <= most.vertices && c.indices >= 3 && c.indices % 3 == 0 && c.indices <= most.indices
}

ValidateBottomLevelDesc(d: &BottomLevelDesc): Invalid!void {
    n := d.geometries.Len()
    if n < 1 || n > MaxGeometries {
        fail Invalid(misuse: Misuse.LimitExceeded, at: -1)
    }
    var left := MaxPrimitives
    for i in 0..n {
        most := TriangleCounts(vertices: MaxVertices, indices: left * 3)
        if !CountsFit(d.geometries[i], most) {
            fail Invalid(misuse: Misuse.LimitExceeded, at: i)
        }
        left -= d.geometries[i].indices / 3
    }
}

ValidateTopLevelDesc(d: &TopLevelDesc): Invalid!void {
    if d.max_instances < 1 || d.max_instances > MaxInstances {
        fail Invalid(misuse: Misuse.LimitExceeded, at: -1)
    }
}

BottomKind(d: &BottomLevelDesc): AccelKind {
    return AccelKind(
        top: false,
        fast_trace: d.prefer == BuildPreference.FastTrace,
        updatable: d.updatable,
    )
}

TopKind(d: &TopLevelDesc): AccelKind {
    return AccelKind(
        top: true,
        fast_trace: d.prefer == BuildPreference.FastTrace,
        updatable: false,
    )
}

Device.CheckRayQuery(&self): Error!void {
    try self.CheckAlive()
    if !self.Features().ray_query {
        fail Missing(feature: Feature.RayQuery)
    }
}

/// The memory a bottom level made with d takes, so a program can hold to a
/// budget before it allocates. Errors: Missing(RayQuery),
/// Invalid(LimitExceeded, at: geometry) for a count below one triangle, an
/// index count that is not whole triangles, or more than 536,870,911
/// triangles in all, DeviceLost, OutOfMemory. One driver query,
/// O(geometries); allocates only for the call.
export Device.BottomLevelSizes(&self, d: BottomLevelDesc): Error!AccelSizes {
    try self.CheckRayQuery()
    try ValidateBottomLevelDesc(&d)
    return try self.NativeAccelSizes(BottomKind(&d), d.geometries, 0)
}

/// The memory a top level made with d takes. Errors: Missing(RayQuery),
/// Invalid(LimitExceeded), DeviceLost, OutOfMemory. One driver query, O(1);
/// allocates only for the call.
export Device.TopLevelSizes(&self, d: TopLevelDesc): Error!AccelSizes {
    try self.CheckRayQuery()
    try ValidateTopLevelDesc(&d)
    no_geometries: [0]TriangleCounts = []
    return try self.NativeAccelSizes(TopKind(&d), &no_geometries, d.max_instances)
}

/// Makes a bottom level with room for d. It holds nothing until
/// Encoder.BuildBottomLevel. Errors: those of BottomLevelSizes,
/// Invalid(LimitExceeded, at: -1) for a result past max_buffer_size,
/// OutOfDeviceMemory. Allocates the result bytes of device memory, and
/// O(geometries) from the device's heap.
export Device.NewBottomLevel(mut self, d: BottomLevelDesc): Error!BottomLevel {
    sizes := self.BottomLevelSizes(d) else e {
        self.SyncDxOnError(e)
        fail e
    }
    self.SyncDxOnOk()
    a := self.heap.Alloc()
    var reserved := try HeapList[TriangleCounts].WithCapacity(a, d.geometries.Len())
    onerr reserved.Free(a)
    try reserved.Extend(a, d.geometries)
    built := try HeapList[TriangleCounts].WithCapacity(a, d.geometries.Len())
    onerr built.Free(a)
    body := try self.NewAccelBody(sizes.result, false, d.label)
    entry := AccelEntry(
        kind: BottomKind(&d),
        reserved,
        built,
        bottoms: HeapList[u32].New(a),
        sizes,
        body,
        ..zero
    )
    (slot, generation) := self.AddAccel(entry) else fail OutOfMemory
    return BottomLevel(slot, generation, device: self.serial)
}

/// Makes a top level with room for d.max_instances. It holds nothing until
/// Encoder.BuildTopLevel. Errors: those of TopLevelSizes,
/// Invalid(LimitExceeded) for a result past max_buffer_size,
/// OutOfDeviceMemory. Allocates the result bytes of device memory, and
/// O(max_instances) from the device's heap.
export Device.NewTopLevel(mut self, d: TopLevelDesc): Error!TopLevel {
    sizes := self.TopLevelSizes(d) else e {
        self.SyncDxOnError(e)
        fail e
    }
    self.SyncDxOnOk()
    a := self.heap.Alloc()
    bottoms := try HeapList[u32].WithCapacity(a, d.max_instances)
    onerr bottoms.Free(a)
    body := try self.NewAccelBody(sizes.result, true, d.label)
    entry := AccelEntry(
        kind: TopKind(&d),
        reserved: HeapList[TriangleCounts].New(a),
        built: HeapList[TriangleCounts].New(a),
        max_instances: d.max_instances,
        bottoms,
        sizes,
        body,
        ..zero
    )
    (slot, generation) := self.AddAccel(entry) else fail OutOfMemory
    return TopLevel(slot, generation, device: self.serial)
}

Device.SyncDxOnOk(mut self) {
    a := self.heap.Alloc()
    st := self.state.Mut()
    match &st.native {
        .Dx(..) { SyncDxMessages(a, st) }
        .Vk(..) | .Stub(..) {}
    }
}

Device.SyncDxOnError(mut self, e: Error) {
    a := self.heap.Alloc()
    st := self.state.Mut()
    match &st.native {
        .Dx(..) {
            SyncDxMessages(a, st)
            RecordDxFailure(st, e)
        }
        .Vk(..) | .Stub(..) {}
    }
}

Device.NewAccelBody(mut self, size: int, top: bool, label: str): Error!AccelBody {
    if size <= 0 || size > self.Limits().max_buffer_size {
        fail Invalid(misuse: Misuse.LimitExceeded, at: -1)
    }
    a := self.heap.Alloc()
    buf_nh := try self.NativeCreateAccelBuffer(size, label)
    (id, address) := self.NativeCreateAccel(buf_nh, size, top, label) else e {
        self.state.Mut().native.DestroyBuffer(a, buf_nh)
        fail e
    }
    st := self.state.Mut()
    buf := BufferEntry(
        size,
        usage: NoBufferUsage,
        state: BufState.New(false, ResCommon),
        native_handle: buf_nh,
        away: false,
    )
    match st.buffers.Alloc(a, buf) {
        .Ok(slot, ..) { return AccelBody(buf_slot: slot, native_handle: id, address) }
        .Oom(..) {
            st.native.DestroyAccel(id)
            st.native.DestroyBuffer(a, buf_nh)
            fail OutOfMemory
        }
    }
}

// The structure goes before the buffer it lives in.
Device.FreeAccelBody(mut self, body: AccelBody) {
    self.state.Mut().native.DestroyAccel(body.native_handle)
    self.DestroyBufferSlot(body.buf_slot)
}

// The slot entry got, or none when the table cannot grow; entry is then gone.
Device.AddAccel(mut self, entry: AccelEntry into self): ?(slot: u32, generation: u32) {
    a := self.heap.Alloc()
    match self.state.Mut().accels.Alloc(a, entry) {
        .Ok(slot, gen_) { return some((slot, generation: gen_)) }
        .Oom(val) {
            body := val.body
            val.Free(a)
            self.FreeAccelBody(body)
            return none
        }
    }
}

/// Gives the bottom level back; its memory goes when the GPU and every top
/// level built with it are done with it. Panics (code 12) given another
/// device. O(1).
export BottomLevel.Close(self, dev: mut Device) {
    BottomLevel(slot, generation, device) := self
    dev.CloseAccel(slot, generation, device)
}

/// Gives the top level back; its memory goes when the GPU and every bind
/// group are done with it, and with it its hold on its bottom levels. Panics
/// (code 12) given another device. O(1); a top level the GPU is done with
/// goes at once, in O(its bottom levels).
export TopLevel.Close(self, dev: mut Device) {
    TopLevel(slot, generation, device) := self
    dev.CloseAccel(slot, generation, device)
}

Device.CloseAccel(mut self, slot: u32, gen_: u32, device: u32) {
    if device != self.serial {
        Panic("gpu: a handle closed with another device")
    }
    st := self.state.Mut()
    if !st.accels.MarkUserClosed(slot, gen_) {
        return
    }
    lu := st.accels.LastUse(slot)
    self.QueueOrRelease(DefAccel, slot, lu)
}

Device.DestroyAccelSlot(mut self, slot: u32) {
    a := self.heap.Alloc()
    match self.state.Mut().accels.Release(a, slot) {
        some(e) {
            self.FreeAccelBody(e.body)
            for i in 0..e.bottoms.Len() {
                self.DecRefAndQueue(DefAccel, e.bottoms[i])
            }
            e.Free(a)
        }
        none {}
    }
}

Device.NativeAccelSizes(
    &self,
    kind: AccelKind,
    geometries: []TriangleCounts,
    instances: int,
): Error!AccelSizes {
    (result, build_scratch, update_scratch) := match &self.state.Ref().native {
        .Stub(..) { StubAccelSizes(kind, geometries, instances) }
        .Vk(v) {
            var ar := try Arena.New(self.heap)
            defer ar.Free()
            var counts := try List[vk.GeometryCounts].WithCapacity(&ar, geometries.Len())
            for i in 0..geometries.Len() {
                g := geometries[i]
                try counts.Push(vk.GeometryCounts(vertices: g.vertices, triangles: g.indices / 3))
            }
            s := try v.AccelSizes(vk.AccelDesc(
                top: kind.top,
                fast_trace: kind.fast_trace,
                updatable: kind.updatable,
                geometries: counts.Items(),
                instances,
            ))
            (
                result: s.result,
                build_scratch: s.build_scratch,
                update_scratch: if kind.updatable { s.update_scratch } else { 0 },
            )
        }
        .Dx(d) {
            var ar := try Arena.New(self.heap)
            defer ar.Free()
            var counts := try List[dx.GeometryCounts].WithCapacity(&ar, geometries.Len())
            for i in 0..geometries.Len() {
                g := geometries[i]
                try counts.Push(dx.GeometryCounts(vertices: g.vertices, triangles: g.indices / 3))
            }
            s := d.AccelSizes(dx.AccelDesc(
                top: kind.top,
                fast_trace: kind.fast_trace,
                updatable: kind.updatable,
                geometries: counts.Items(),
                instances,
            )) else e fail MapDxError(e)
            (
                result: s.result,
                build_scratch: s.build_scratch,
                update_scratch: if kind.updatable { s.update_scratch } else { 0 },
            )
        }
    }
    return AccelSizes(
        result: AlignAccel(result),
        build_scratch: AlignAccel(build_scratch),
        update_scratch: AlignAccel(update_scratch),
    )
}

AlignAccel(bytes: u64): int {
    align := Cast[u64](AccelAlignment)
    return Cast[int]((bytes + align - 1) / align * align)
}

// Sizes that grow with the counts, for tests without a driver.
StubAccelSizes(
    kind: AccelKind,
    geometries: []TriangleCounts,
    instances: int,
): (result: u64, build_scratch: u64, update_scratch: u64) {
    var items := Cast[u64](instances)
    for i in 0..geometries.Len() {
        items += Cast[u64](geometries[i].indices / 3)
    }
    return (
        result: 64 + items * 64,
        build_scratch: 32 + items * 32,
        update_scratch: if kind.updatable { 16 + items * 16 } else { 0 },
    )
}

Device.NativeCreateAccelBuffer(mut self, size: int, label: str): Error!u64 {
    self.PassLossPoint(LossPoint.Allocation)
    a := self.heap.Alloc()
    st := self.state.Mut()
    match mut st.native {
        .Stub(s) { return s.CreateBuffer(a, size) else e fail self.RecordStubLoss(e) }
        .Vk(v) {
            return v.CreateBuffer(vk.BufferDesc(
                size,
                accel_store: true,
                label,
                ..zero
            )) else e fail self.RecordNativeVkError(e)
        }
        .Dx(d) {
            spec := dx.BufferSpec(
                size,
                accel_store: true,
                label,
                ..zero
            )
            nh := d.CreateBuffer(&spec) else e {
                SyncDxMessages(a, st)
                ge := MapDxError(e)
                RecordDxFailure(st, ge)
                fail ge
            }
            SyncDxMessages(a, st)
            return nh
        }
    }
}

Device.NativeCreateAccel(
    mut self,
    buf_nh: u64,
    size: int,
    top: bool,
    label: str,
): Error!(id: u64, address: u64) {
    a := self.heap.Alloc()
    st := self.state.Mut()
    match mut st.native {
        .Stub(s) {
            id := s.CreateAccel(buf_nh)
            return (id, address: id * 256)
        }
        .Vk(v) {
            return v.CreateAccel(buf_nh, size, top, label) else e fail self.RecordNativeVkError(e)
        }
        .Dx(d) {
            res := d.CreateAccel(buf_nh, size, top, label) else e {
                SyncDxMessages(a, st)
                ge := MapDxError(e)
                RecordDxFailure(st, ge)
                fail ge
            }
            SyncDxMessages(a, st)
            return res
        }
    }
}

Native.DestroyAccel(mut self, id: u64) {
    match mut self {
        .Stub(s) { s.DestroyAccel(id) }
        .Vk(v) { v.DestroyAccel(id) }
        .Dx(d) { d.DestroyAccel(id) }
    }
}
