// Why: acceleration structures are built by the GPU, in the order recorded,
// from memory that other commands write, and a wrong build is a hung device.
//
// What: TriangleGeometry, Instance, Encoder.BuildBottomLevel,
// UpdateBottomLevel and BuildTopLevel, and the check a dispatch makes on the
// top levels it traces.
//
// How: every rule is checked before anything changes. A build then moves the
// memory it touches through the state tracker, writes its records, and keeps
// what it replaced in the stream until Submit or Abandon.

import std.math
import std.mem

/// One opaque triangle geometry of a build: f32 x, y, z positions and u32
/// indices in buffers with accel_input usage. Every index must be below
/// vertex_count and every position finite. The library cannot see either. An
/// index past the end makes the build itself invalid: the GPU reads memory
/// outside the geometry, and the device may be lost. Check indices that come
/// from outside the program before they are uploaded.
export struct TriangleGeometry {
    export vertices: &Buffer
    /// Where the first position starts, a multiple of 4.
    export vertex_offset: int
    /// Bytes from one position to the next: at least 12, a multiple of 4.
    export vertex_stride: int
    export vertex_count: int
    export indices: &Buffer
    /// Where the first index starts, a multiple of 4.
    export index_offset: int
    /// Three to a triangle.
    export index_count: int
}

/// One placed bottom level.
export struct Instance {
    /// Object to world, three rows of four: the fourth column is the
    /// translation. Finite and not singular.
    export transform: [12]f32
    /// What the shader reads as the instance ID: below 16,777,216.
    export index: u32
    /// A ray sees the instance when its own mask shares a bit with this one.
    export mask: u8
    export bottom: &BottomLevel
}

/// Builds b from geometries, replacing what it held: geometries may differ in
/// number, counts and connectivity from the last build, within what b was made
/// for. Reads the buffers when the GPU runs it, after every earlier command of
/// the stream that writes them. scratch has accel_scratch usage and
/// build_scratch bytes free at scratch_at, a multiple of 256; later builds may
/// use the same bytes. Every top level that holds b must be built again before
/// it is traced.
/// Errors, before anything is recorded: Invalid(misuse, at), at the geometry
/// or -1: StaleHandle, LimitExceeded (counts past the reservation),
/// BadUsage, AlignmentOffset, BadLayout (stride), RangeOutOfBounds;
/// DeviceLost; OutOfMemory, after which Submit refuses the stream.
/// O(geometries); allocates only while the stream warms up.
export Encoder.BuildBottomLevel(
    mut self,
    b: &BottomLevel,
    geometries: []TriangleGeometry,
    scratch: &Buffer,
    scratch_at: int,
): Error!void {
    try self.RecordBottomLevel(b, geometries, scratch, scratch_at, false)
}

/// Moves the vertices of b's last build to new positions, in update_scratch
/// bytes: cheaper than a build, but rays slow down as the shape drifts from
/// the built one. The geometries have the counts of the last build and the
/// same index values; buffers, offsets and strides may differ.
/// Errors: those of BuildBottomLevel, NotUpdatable, NotBuilt, and
/// GeometryMismatch, at the geometry or -1, for other counts. O(geometries);
/// allocates only while the stream warms up.
export Encoder.UpdateBottomLevel(
    mut self,
    b: &BottomLevel,
    geometries: []TriangleGeometry,
    scratch: &Buffer,
    scratch_at: int,
): Error!void {
    try self.RecordBottomLevel(b, geometries, scratch, scratch_at, true)
}

Encoder.RecordBottomLevel(
    mut self,
    b: &BottomLevel,
    geometries: []TriangleGeometry,
    scratch: &Buffer,
    scratch_at: int,
    update: bool,
): Error!void {
    try self.dev.CheckAlive()
    serial := self.dev.serial
    a := self.dev.heap.Alloc()
    st := self.dev.state.Mut()
    try CheckBottomBuild(&st, serial, b, geometries, scratch, scratch_at, update)
    match mut st.native {
        .Vk(v) { try v.ReserveGeometries(geometries.Len()) }
        .Dx(d) { try d.ReserveGeometries(geometries.Len()) }
        .Stub(..) {}
    }
    try StartBuild(a, st, b.slot)
    bstart := st.stream.barriers.Len()
    onerr self.RecordMisuse(Misuse.LimitExceeded)

    for i in 0..geometries.Len() {
        g := &geometries[i]
        self.TransitionBuf(g.vertices.slot, ResAccelInput)
        self.TransitionBuf(g.indices.slot, ResAccelInput)
        now := self.dev.state.Mut()
        try now.accels.GetMut(b.slot).built.Push(
            a,
            TriangleCounts(vertices: g.vertex_count, indices: g.index_count),
        )
        // The backend gathers these until the build record that follows them.
        _ = try now.stream.WriteSlice(a, mut now.chunk_pool, &[
            PackHdr(OpAccelGeometry, 6, 0, Cast[u32](g.vertex_count)),
            now.buffers.Get(g.vertices.slot).native_handle,
            Cast[u64](g.vertex_offset),
            now.buffers.Get(g.indices.slot).native_handle,
            Cast[u64](g.index_offset),
            PackU32Pair(Cast[u32](g.vertex_stride), Cast[u32](g.index_count)),
        ])
    }
    mode := if update { BuildFlagUpdate } else { 0 }
    try self.RecordBuild(b.slot, mode, geometries.Len(), 0, scratch, scratch_at, bstart)
}

/// Builds t from instances, replacing what it held; with none, every ray
/// misses. t keeps each bottom level alive until its next build or its end.
/// scratch and scratch_at are as in BuildBottomLevel, with t's build_scratch.
/// Errors, before anything is recorded: Invalid(misuse, at), at the instance
/// or -1: StaleHandle, LimitExceeded (more than max_instances, or an index
/// past 24 bits), NotBuilt (a bottom level), BadTransform, BadUsage,
/// AlignmentOffset, RangeOutOfBounds; DeviceLost; OutOfDeviceMemory;
/// OutOfMemory, after which Submit refuses the stream. O(instances): copies
/// 64 bytes of each into the upload ring; allocates only during warm-up.
export Encoder.BuildTopLevel(
    mut self,
    t: &TopLevel,
    instances: []Instance,
    scratch: &Buffer,
    scratch_at: int,
): Error!void {
    try self.dev.CheckAlive()
    serial := self.dev.serial
    a := self.dev.heap.Alloc()
    st := self.dev.state.Mut()
    try CheckTopBuild(&st, serial, t, instances, scratch, scratch_at)
    st.instance_records.Clear()
    for i in 0..instances.Len() {
        inst := &instances[i]
        try st.instance_records.Push(a, InstanceRecord(
            transform: inst.transform,
            index_mask: inst.index | (u32(inst.mask) << 24),
            flags: 0,
            bottom: st.accels.Get(inst.bottom.slot).body.address,
        ))
    }
    if instances.Len() == 0 {
        // A build of no instances still names an address.
        try st.instance_records.Push(a, Zero[InstanceRecord]())
    }
    records := try self.dev.NativeStageInstances()
    onerr self.RecordMisuse(Misuse.LimitExceeded)
    now := self.dev.state.Mut()
    try StartBuild(a, now, t.slot)
    build := now.build_count
    bstart := now.stream.barriers.Len()
    for i in 0..instances.Len() {
        slot := instances[i].bottom.slot
        if now.accels.Get(slot).collected == build {
            continue
        }
        now.accels.GetMut(slot).collected = build
        try now.accels.GetMut(t.slot).bottoms.Push(a, slot)
        now.accels.IncRef(slot)
        UseAccel(a, now, slot, ResAccelRead)
    }
    try self.RecordBuild(t.slot, 0, instances.Len(), records, scratch, scratch_at, bstart)
}

// Ends a build: orders it after what touched its scratch and structure, emits
// the barriers from bstart on, and writes the record that runs it.
Encoder.RecordBuild(
    mut self,
    slot: u32,
    mode: u16,
    count: int,
    records: u64,
    scratch: &Buffer,
    scratch_at: int,
    bstart: int,
): OutOfMemory!void {
    a := self.dev.heap.Alloc()
    st := self.dev.state.Mut()
    UseAccelMemory(a, st, scratch.slot, ResAccelBuild)
    UseAccel(a, st, slot, ResAccelBuild)
    self.EmitBarriers(bstart)
    now := self.dev.state.Mut()
    e := now.accels.Get(slot)
    top := if e.kind.top { BuildFlagTop } else { 0 }
    updatable := if e.kind.updatable { BuildFlagUpdatable } else { 0 }
    fast_trace := if e.kind.fast_trace { BuildFlagFastTrace } else { 0 }
    _ = try now.stream.WriteSlice(a, mut now.chunk_pool, &[
        PackHdr(OpBuildAccel, 5, mode | top | updatable | fast_trace, Cast[u32](count)),
        e.body.native_handle,
        now.buffers.Get(scratch.slot).native_handle,
        Cast[u64](scratch_at),
        records,
    ])
}

Device.NativeStageInstances(mut self): Error!u64 {
    a := self.heap.Alloc()
    st := self.state.Mut()
    match mut st.native {
        .Stub(..) { return 0 }
        .Vk(v) {
            bytes := mem.SliceAsBytes(st.instance_records.Items())
            return v.StageInstances(bytes) else e fail self.RecordNativeVkError(e)
        }
        .Dx(d) {
            bytes := mem.SliceAsBytes(st.instance_records.Items())
            addr := d.StageInstances(bytes) else e {
                SyncDxMessages(a, st)
                ge := MapDxError(e)
                RecordDxFailure(st, ge)
                fail ge
            }
            SyncDxMessages(a, st)
            return addr
        }
    }
}

// Numbers the build of slot that comes next, and moves what the last one left
// into the stream. The structure's own lists keep their room, so giving it
// back cannot fail.
StartBuild(a: &Alloc, st: mut DeviceState, slot: u32): OutOfMemory!void {
    s := mut st.stream
    e := st.accels.GetMut(slot)
    try s.old_counts.Reserve(a, e.built.Len())
    try s.old_bottoms.Reserve(a, e.bottoms.Len())
    try s.builds.Push(a, AccelUndo(
        slot,
        old_build: e.build,
        counts_at: s.old_counts.Len(),
        bottoms_at: s.old_bottoms.Len(),
    ))
    try s.old_counts.Extend(a, e.built.Items())
    try s.old_bottoms.Extend(a, e.bottoms.Items())
    e.built.Clear()
    e.bottoms.Clear()
    st.build_count += 1
    e.build = st.build_count
}

// Gives every structure built in an abandoned stream back what it held.
Device.UndoBuilds(mut self) {
    a := self.heap.Alloc()
    for u := self.state.Mut().stream.builds.Pop() {
        for slot := self.state.Mut().accels.GetMut(u.slot).bottoms.Pop() {
            self.DecRefAndQueue(DefAccel, slot)
        }
        st := self.state.Mut()
        s := mut st.stream
        e := st.accels.GetMut(u.slot)
        e.built.Clear()
        e.built.Extend(a, s.old_counts.Items()[u.counts_at..]) else {}
        e.bottoms.Extend(a, s.old_bottoms.Items()[u.bottoms_at..]) else {}
        s.old_counts.Truncate(u.counts_at)
        s.old_bottoms.Truncate(u.bottoms_at)
        e.build = u.old_build
        e.checked = 0
    }
}

// Lets go of the bottom levels that the top level builds of submission serial
// replaced: earlier work, up to that submission, may still trace them.
Device.ReleaseReplacedBottoms(mut self, serial: u64) {
    for i in 0..self.state.Ref().stream.old_bottoms.Len() {
        slot := self.state.Ref().stream.old_bottoms[i]
        self.state.Mut().accels.StampUse(slot, serial)
        self.DecRefAndQueue(DefAccel, slot)
    }
}

UseAccelMemory(a: &Alloc, st: mut DeviceState, buf_slot: u32, need: u16) {
    UseBuffer(mut st.buffers, mut st.stream, buf_slot, st.serials.next)
    buf := st.buffers.GetMut(buf_slot)
    TransitionAccel(
        a,
        buf_slot,
        mut buf.state,
        need,
        mut st.stream.barriers,
        mut st.stream.undo,
    ) else {
        st.stream.RecordError(Misuse.LimitExceeded, st.stream.cmd_count)
    }
}

UseAccel(a: &Alloc, st: mut DeviceState, slot: u32, need: u16) {
    st.accels.StampUse(slot, st.serials.next)
    UseAccelMemory(a, st, st.accels.Get(slot).body.buf_slot, need)
}

// Moves every top level that a dispatch may trace to the state for reading.
// Records a misuse and returns false when one was never built, or is older
// than one of its bottom levels.
TraceTopLevels(a: &Alloc, st: mut DeviceState): bool {
    for gi in 0..st.pass_shadow.layout_group_count {
        group := st.pass_shadow.groups[gi]
        for i in 0..st.bind_groups.Get(group).tops.Len() {
            slot := st.bind_groups.Get(group).tops[i]
            match UntraceableBecause(&st, slot) {
                some(m) {
                    st.stream.RecordError(m, st.stream.cmd_count)
                    return false
                }
                none {}
            }
            st.accels.GetMut(slot).checked = st.build_count
            UseAccel(a, st, slot, ResAccelRead)
        }
    }
    return true
}

UntraceableBecause(st: &DeviceState, top: u32): ?Misuse {
    e := st.accels.Get(top)
    if e.build == 0 {
        return some(Misuse.NotBuilt)
    }
    // Nothing was built since the last look.
    if e.checked == st.build_count {
        return none
    }
    for i in 0..e.bottoms.Len() {
        if st.accels.Get(e.bottoms[i]).build > e.build {
            return some(Misuse.StaleTopLevel)
        }
    }
    return none
}

CheckBottomBuild(
    st: &DeviceState,
    serial: u32,
    b: &BottomLevel,
    geometries: []TriangleGeometry,
    scratch: &Buffer,
    scratch_at: int,
    update: bool,
): Invalid!void {
    if b.device != serial || !st.accels.IsLive(b.slot, b.generation) {
        fail Invalid(misuse: Misuse.StaleHandle, at: -1)
    }
    e := st.accels.Get(b.slot)
    n := geometries.Len()
    if update {
        if !e.kind.updatable {
            fail Invalid(misuse: Misuse.NotUpdatable, at: -1)
        }
        if e.build == 0 {
            fail Invalid(misuse: Misuse.NotBuilt, at: -1)
        }
        if n != e.built.Len() {
            fail Invalid(misuse: Misuse.GeometryMismatch, at: -1)
        }
    } else if n < 1 || n > e.reserved.Len() {
        fail Invalid(misuse: Misuse.LimitExceeded, at: -1)
    }
    for i in 0..n {
        g := &geometries[i]
        counts := TriangleCounts(vertices: g.vertex_count, indices: g.index_count)
        if update {
            last := e.built[i]
            if counts.vertices != last.vertices || counts.indices != last.indices {
                fail Invalid(misuse: Misuse.GeometryMismatch, at: i)
            }
        } else if !CountsFit(counts, e.reserved[i]) {
            fail Invalid(misuse: Misuse.LimitExceeded, at: i)
        }
        CheckGeometryBuffers(st, serial, g) else m fail Invalid(misuse: m.misuse, at: i)
    }
    need := if update { e.sizes.update_scratch } else { e.sizes.build_scratch }
    try CheckScratch(st, serial, scratch, scratch_at, need)
}

// g's counts are already in their bounds, so nothing here overflows.
CheckGeometryBuffers(st: &DeviceState, serial: u32, g: &TriangleGeometry): Invalid!void {
    vsize := try CheckAccelBuffer(st, serial, g.vertices, false)
    isize := try CheckAccelBuffer(st, serial, g.indices, false)
    if g.vertex_offset % 4 != 0 || g.index_offset % 4 != 0 {
        fail Invalid(misuse: Misuse.AlignmentOffset, at: -1)
    }
    if g.vertex_stride < 12 || g.vertex_stride % 4 != 0 || g.vertex_stride > st.limits.max_buffer_size {
        fail Invalid(misuse: Misuse.BadLayout, at: -1)
    }
    if g.vertex_offset < 0 || g.index_offset < 0 || g.vertex_offset > vsize - 12 || g.index_offset > isize {
        fail Invalid(misuse: Misuse.RangeOutOfBounds, at: -1)
    }
    last := (vsize - 12 - g.vertex_offset) / g.vertex_stride
    if g.vertex_count - 1 > last || g.index_count > (isize - g.index_offset) / 4 {
        fail Invalid(misuse: Misuse.RangeOutOfBounds, at: -1)
    }
}

CheckTopBuild(
    st: &DeviceState,
    serial: u32,
    t: &TopLevel,
    instances: []Instance,
    scratch: &Buffer,
    scratch_at: int,
): Invalid!void {
    if t.device != serial || !st.accels.IsLive(t.slot, t.generation) {
        fail Invalid(misuse: Misuse.StaleHandle, at: -1)
    }
    e := st.accels.Get(t.slot)
    if instances.Len() > e.max_instances {
        fail Invalid(misuse: Misuse.LimitExceeded, at: -1)
    }
    for i in 0..instances.Len() {
        inst := &instances[i]
        b := inst.bottom
        if b.device != serial || !st.accels.IsLive(b.slot, b.generation) {
            fail Invalid(misuse: Misuse.StaleHandle, at: i)
        }
        if st.accels.Get(b.slot).build == 0 {
            fail Invalid(misuse: Misuse.NotBuilt, at: i)
        }
        if inst.index > 0xFFFFFF {
            fail Invalid(misuse: Misuse.LimitExceeded, at: i)
        }
        if !IsPlacement(&inst.transform) {
            fail Invalid(misuse: Misuse.BadTransform, at: i)
        }
    }
    try CheckScratch(st, serial, scratch, scratch_at, e.sizes.build_scratch)
}

CheckScratch(
    st: &DeviceState,
    serial: u32,
    scratch: &Buffer,
    at: int,
    need: int,
): Invalid!void {
    size := try CheckAccelBuffer(st, serial, scratch, true)
    if at % AccelAlignment != 0 {
        fail Invalid(misuse: Misuse.AlignmentOffset, at: -1)
    }
    if at < 0 || at > size || need > size - at {
        fail Invalid(misuse: Misuse.RangeOutOfBounds, at: -1)
    }
}

// The size of b, which is a build's scratch or one of its inputs.
CheckAccelBuffer(st: &DeviceState, serial: u32, b: &Buffer, scratch: bool): Invalid!int {
    if b.device != serial || !st.buffers.IsLive(b.slot, b.generation) {
        fail Invalid(misuse: Misuse.StaleHandle, at: -1)
    }
    e := st.buffers.Get(b.slot)
    ok := if scratch { e.usage.accel_scratch } else { e.usage.accel_input }
    if !ok {
        fail Invalid(misuse: Misuse.BadUsage, at: -1)
    }
    return e.size
}

// Whether the rows of m are finite and keep a volume: rays are traced through
// the inverse. A determinant within the rounding of its own terms counts as 0.
IsPlacement(m: &[12]f32): bool {
    for i in 0..12 {
        if !math.IsFiniteF32(m[i]) {
            return false
        }
    }
    var det := 0.0
    var size := 0.0
    for c in 0..3 {
        c1 := (c + 1) % 3
        c2 := (c + 2) % 3
        plus := f64(m[c]) * f64(m[4 + c1]) * f64(m[8 + c2])
        minus := f64(m[c]) * f64(m[4 + c2]) * f64(m[8 + c1])
        det += plus - minus
        size += math.Abs(plus) + math.Abs(minus)
    }
    return math.Abs(det) > size * SingularBelow
}

// 2 to the power -50: eight times the rounding of one f64 operation.
const SingularBelow: f64 = 8.881784197001252e-16
