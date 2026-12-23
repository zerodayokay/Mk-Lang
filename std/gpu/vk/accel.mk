// Why: ray queries need acceleration structures, which Vulkan sizes, creates
// and builds through an extension that takes buffers by GPU address.
//
// What: Device.AccelSizes, CreateAccel, DestroyAccel, ReserveGeometries and
// StageInstances, and the replay of the geometry and build records.
//
// How: a structure lives at offset 0 of its own buffer. A build arrives as
// one record per geometry and one closing record; replay collects the
// geometries in a list reserved at record time, so it never allocates.

import c.vulkan
import std.raw

// Every buffer a build takes by address is placed at least this strictly:
// the largest scratch alignment Vulkan lets a device ask for.
const AccelAlignment: u64 = 256

BufferAddress(st: &VkDeviceState, vk_buffer: u64): u64 {
    unsafe "st.device is live and vk_buffer is bound to memory" {
        var info := Zero[vulkan.VkBufferDeviceAddressInfo]()
        info.s_type = vulkan.VkStructureTypeBufferDeviceAddressInfo
        info.buffer = HandleFrom[vulkan.VkBufferT](vk_buffer)
        return st.dev_d.vk_get_buffer_device_address.Must()(
            HandleFrom[vulkan.VkDeviceT](st.device),
            raw.Of(&info),
        )
    }
}

// Opaque f32 triangles over the first count vertices; the addresses are 0
// when only the size is asked for.
TriangleGeometry(
    vertex_addr: u64,
    stride: u32,
    count: u32,
    index_addr: u64,
): vulkan.VkAccelerationStructureGeometryKhr {
    var vertices := Zero[vulkan.VkDeviceOrHostAddressConstKhr]()
    (mut vertices).SetDeviceAddress(vertex_addr)
    var indices := Zero[vulkan.VkDeviceOrHostAddressConstKhr]()
    (mut indices).SetDeviceAddress(index_addr)
    var tri := Zero[vulkan.VkAccelerationStructureGeometryTrianglesDataKhr]()
    tri.s_type = vulkan.VkStructureTypeAccelerationStructureGeometryTrianglesDataKhr
    tri.vertex_format = vulkan.VkFormatR32g32b32Sfloat
    tri.vertex_data = vertices
    tri.vertex_stride = u64(stride)
    // The highest index, not the number of vertices.
    tri.max_vertex = count - 1
    tri.index_type = vulkan.VkIndexTypeUint32
    tri.index_data = indices
    var geom := Zero[vulkan.VkAccelerationStructureGeometryKhr]()
    geom.s_type = vulkan.VkStructureTypeAccelerationStructureGeometryKhr
    geom.geometry_type = vulkan.VkGeometryTypeTrianglesKhr
    geom.flags = Cast[u32](vulkan.VkGeometryOpaqueBitKhr)
    (mut geom.geometry).SetTriangles(tri)
    return geom
}

InstanceGeometry(records_addr: u64): vulkan.VkAccelerationStructureGeometryKhr {
    var records := Zero[vulkan.VkDeviceOrHostAddressConstKhr]()
    (mut records).SetDeviceAddress(records_addr)
    var inst := Zero[vulkan.VkAccelerationStructureGeometryInstancesDataKhr]()
    inst.s_type = vulkan.VkStructureTypeAccelerationStructureGeometryInstancesDataKhr
    inst.data = records
    var geom := Zero[vulkan.VkAccelerationStructureGeometryKhr]()
    geom.s_type = vulkan.VkStructureTypeAccelerationStructureGeometryKhr
    geom.geometry_type = vulkan.VkGeometryTypeInstancesKhr
    geom.flags = Cast[u32](vulkan.VkGeometryOpaqueBitKhr)
    (mut geom.geometry).SetInstances(inst)
    return geom
}

// The part of a build that sizing and building must state alike.
BuildInfo(
    top: bool,
    fast_trace: bool,
    updatable: bool,
): vulkan.VkAccelerationStructureBuildGeometryInfoKhr {
    var info := Zero[vulkan.VkAccelerationStructureBuildGeometryInfoKhr]()
    info.s_type = vulkan.VkStructureTypeAccelerationStructureBuildGeometryInfoKhr
    info.type_ = if top { vulkan.VkAccelerationStructureTypeTopLevelKhr } else { vulkan.VkAccelerationStructureTypeBottomLevelKhr }
    prefer := if fast_trace { vulkan.VkBuildAccelerationStructurePreferFastTraceBitKhr } else { vulkan.VkBuildAccelerationStructurePreferFastBuildBitKhr }
    info.flags = Cast[u32](prefer)
    if updatable {
        info.flags |= Cast[u32](vulkan.VkBuildAccelerationStructureAllowUpdateBitKhr)
    }
    info.mode = vulkan.VkBuildAccelerationStructureModeBuildKhr
    return info
}

/// Asks the driver what an acceleration structure of shape d needs. O(geometries);
/// allocates two lists for the call.
export Device.AccelSizes(&self, d: AccelDesc): OutOfMemory!AccelSizes {
    var ar := try Arena.New(self.heap)
    defer ar.Free()
    st := self.state.Ref()
    n := if d.top { 1 } else { d.geometries.Len() }
    var geoms := try List[vulkan.VkAccelerationStructureGeometryKhr].WithCapacity(&ar, n)
    var most := try List[u32].WithCapacity(&ar, n)
    if d.top {
        try geoms.Push(InstanceGeometry(0))
        try most.Push(Cast[u32](d.instances))
    }
    for i in 0..d.geometries.Len() {
        g := &d.geometries[i]
        try geoms.Push(TriangleGeometry(0, 12, Cast[u32](g.vertices), 0))
        try most.Push(Cast[u32](g.triangles))
    }
    unsafe "st.device is live and both lists hold n entries" {
        var info := BuildInfo(d.top, d.fast_trace, d.updatable)
        info.geometry_count = Cast[u32](n)
        info.p_geometries = raw.Data(geoms.Items())
        var sizes := Zero[vulkan.VkAccelerationStructureBuildSizesInfoKhr]()
        sizes.s_type = vulkan.VkStructureTypeAccelerationStructureBuildSizesInfoKhr
        st.dev_d.vk_get_acceleration_structure_build_sizes_khr.Must()(
            HandleFrom[vulkan.VkDeviceT](st.device),
            vulkan.VkAccelerationStructureBuildTypeDeviceKhr,
            raw.Of(&info),
            raw.Data(most.Items()),
            raw.OfMut(mut sizes),
        )
        return AccelSizes(
            result: sizes.acceleration_structure_size,
            build_scratch: sizes.build_scratch_size,
            update_scratch: sizes.update_scratch_size,
        )
    }
}

AllocAccelSlot(st: mut VkDeviceState, a: &Alloc, rec: VkAccelRec): OutOfMemory!u64 {
    if st.accels.Len() == 0 {
        try st.accels.Push(a, Zero[VkAccelRec]())
    }
    for i in 1..st.accels.Len() {
        if !st.accels[i].alive {
            st.accels[i] = rec
            return Cast[u64](i)
        }
    }
    id := Cast[u64](st.accels.Len())
    try st.accels.Push(a, rec)
    return id
}

/// Creates an unbuilt acceleration structure over the first size bytes of
/// buf_id, which must outlive it. Returns its backend ID and GPU address.
export Device.CreateAccel(
    mut self,
    buf_id: u64,
    size: int,
    top: bool,
    label: str,
): Error!(id: u64, address: u64) {
    a := self.heap.Alloc()
    st := self.state.Mut()
    if st.lost { fail DeviceLost(reason: st.loss_reason) }
    unsafe "st.device is live and buf_id is a live buffer of at least size bytes" {
        dev := HandleFrom[vulkan.VkDeviceT](st.device)
        var ci := Zero[vulkan.VkAccelerationStructureCreateInfoKhr]()
        ci.s_type = vulkan.VkStructureTypeAccelerationStructureCreateInfoKhr
        ci.buffer = HandleFrom[vulkan.VkBufferT](st.buffers[Cast[int](buf_id)].vk_buffer)
        ci.size = Cast[u64](size)
        ci.type_ = if top { vulkan.VkAccelerationStructureTypeTopLevelKhr } else { vulkan.VkAccelerationStructureTypeBottomLevelKhr }
        var accel: vulkan.VkAccelerationStructureKhr = raw.Null[vulkan.VkAccelerationStructureKhrT]()
        r := st.dev_d.vk_create_acceleration_structure_khr.Must()(
            dev,
            raw.Of(&ci),
            raw.Null[vulkan.VkAllocationCallbacks](),
            raw.OfMut(mut accel),
        )
        if r != vulkan.VkSuccess {
            if IsDeviceLostResult(r) { st.lost = true }
            fail MapVkError(r, CallCreateBuffer)
        }
        st.live_native += 1
        id := AllocAccelSlot(st, a, VkAccelRec(alive: true, vk_accel: HandleAddr(accel))) else e {
            st.dev_d.vk_destroy_acceleration_structure_khr.Must()(
                dev,
                accel,
                raw.Null[vulkan.VkAllocationCallbacks](),
            )
            st.live_native -= 1
            fail e
        }
        SetVkObjectName(
            &st,
            vulkan.VkObjectTypeAccelerationStructureKhr,
            HandleAddr(accel),
            label,
        )
        var info := Zero[vulkan.VkAccelerationStructureDeviceAddressInfoKhr]()
        info.s_type = vulkan.VkStructureTypeAccelerationStructureDeviceAddressInfoKhr
        info.acceleration_structure = accel
        address := st.dev_d.vk_get_acceleration_structure_device_address_khr.Must()(
            dev,
            raw.Of(&info),
        )
        return (id, address)
    }
}

DestroyAccelRec(st: mut VkDeviceState, id: u64) {
    idx := Cast[int](id)
    if idx <= 0 || idx >= st.accels.Len() || !st.accels[idx].alive {
        return
    }
    rec := st.accels[idx]
    st.accels[idx].alive = false
    unsafe "st.device and rec.vk_accel are live" {
        st.dev_d.vk_destroy_acceleration_structure_khr.Must()(
            HandleFrom[vulkan.VkDeviceT](st.device),
            HandleFrom[vulkan.VkAccelerationStructureKhrT](rec.vk_accel),
            raw.Null[vulkan.VkAllocationCallbacks](),
        )
    }
    if st.live_native > 0 {
        st.live_native -= 1
    }
}

/// Destroys an acceleration structure; its buffer stays.
export Device.DestroyAccel(mut self, id: u64) {
    DestroyAccelRec(self.state.Mut(), id)
}

/// Makes room for a build of n geometries, which replay cannot allocate.
export Device.ReserveGeometries(mut self, n: int): OutOfMemory!void {
    a := self.heap.Alloc()
    st := self.state.Mut()
    if st.accel_geoms.Len() < n {
        try st.accel_geoms.Resize(a, n, Zero[vulkan.VkAccelerationStructureGeometryKhr]())
    }
    if st.accel_ranges.Len() < n {
        try st.accel_ranges.Resize(a, n, Zero[vulkan.VkAccelerationStructureBuildRangeInfoKhr]())
    }
}

/// Copies instance records into the upload ring and returns their GPU address,
/// with room for the one geometry they are to the build.
export Device.StageInstances(mut self, records: []u8): Error!u64 {
    try self.ReserveGeometries(1)
    a := self.heap.Alloc()
    st := self.state.Mut()
    if st.lost { fail DeviceLost(reason: st.loss_reason) }
    reg := try AllocUploadRegion(a, st, records, 16)
    return reg.address
}

// Adds one OpAccelGeometry record to the build that the next OpBuildAccel ends.
ReplayAccelGeometry(st: mut VkDeviceState, rs: mut ReplayState, words: []u64, wi: int) {
    vertices := st.buffers[Cast[int](words[wi + 1])].address + words[wi + 2]
    indices := st.buffers[Cast[int](words[wi + 3])].address + words[wi + 4]
    n := rs.accel_geom_count
    st.accel_geoms[n] = TriangleGeometry(
        vertices,
        UnpackLo32(words[wi + 5]),
        UnpackOpArg(words[wi]),
        indices,
    )
    st.accel_ranges[n] = vulkan.VkAccelerationStructureBuildRangeInfoKhr(
        primitive_count: UnpackHi32(words[wi + 5]) / 3,
        ..zero
    )
    rs.accel_geom_count = n + 1
}

ReplayBuildAccel(
    st: mut VkDeviceState,
    rs: mut ReplayState,
    cmd: vulkan.VkCommandBuffer,
    words: []u64,
    wi: int,
) {
    flags := UnpackOpFlags(words[wi])
    top := (flags & BuildFlagTop) != 0
    if top {
        st.accel_geoms[0] = InstanceGeometry(words[wi + 4])
        st.accel_ranges[0] = vulkan.VkAccelerationStructureBuildRangeInfoKhr(
            primitive_count: UnpackOpArg(words[wi]),
            ..zero
        )
        rs.accel_geom_count = 1
    }
    unsafe "cmd is recording and every address names a buffer the submission keeps" {
        accel := HandleFrom[vulkan.VkAccelerationStructureKhrT](st.accels[Cast[int](words[wi + 1])].vk_accel)
        var scratch := Zero[vulkan.VkDeviceOrHostAddressKhr]()
        (mut scratch).SetDeviceAddress(st.buffers[Cast[int](words[wi + 2])].address + words[wi + 3])
        var info := BuildInfo(
            top,
            (flags & BuildFlagFastTrace) != 0,
            (flags & BuildFlagUpdatable) != 0,
        )
        if (flags & BuildFlagUpdate) != 0 {
            info.mode = vulkan.VkBuildAccelerationStructureModeUpdateKhr
            info.src_acceleration_structure = accel
        }
        info.dst_acceleration_structure = accel
        info.geometry_count = Cast[u32](rs.accel_geom_count)
        info.p_geometries = raw.Data(st.accel_geoms.Items())
        info.scratch_data = scratch
        var ranges := raw.Data(st.accel_ranges.Items())
        st.dev_d.vk_cmd_build_acceleration_structures_khr.Must()(
            cmd,
            1,
            raw.Of(&info),
            raw.Of(&ranges),
        )
    }
    rs.accel_geom_count = 0
}
