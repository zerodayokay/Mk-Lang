// Why: D3D12 inline RayQuery (DXR Tier 1.1) requires ID3D12Device5 prebuild
// queries, ID3D12GraphicsCommandList4 acceleration structure builds, 16-byte
// aligned instance staging, and UAV-barriered AS buffers.
//
// What: QueryRayQuerySupport, AcquireRayInterfaces, BufferInitState,
// Device.AccelSizes, CreateAccel, DestroyAccel, ReserveGeometries,
// StageInstances, ReplayAccelGeometry, ReplayBuildAccel, LiveNativeForTest,
// and BufferAwaitsZero.
//
// How: each acceleration structure lives at offset 0 of its dedicated
// default-heap buffer in RAYTRACING_ACCELERATION_STRUCTURE state; builds arrive
// as OpAccelGeometry records followed by OpBuildAccel and reuse pre-reserved
// geometry scratch storage so replay never allocates.

import c.windows
import c.d3d12
import std.raw

const AccelAlignment: u64 = 256
const InstanceDescAlignment: u64 = 16

const BuildFlagTop: u16 = 1
const BuildFlagUpdate: u16 = 2
const BuildFlagUpdatable: u16 = 4
const BuildFlagFastTrace: u16 = 8

AlignAccelU64(bytes: u64): u64 {
    return (bytes + AccelAlignment - 1) & ~(AccelAlignment - 1)
}

/// Checks whether dev supports DXR Tier 1.1 and exposes ID3D12Device5.
QueryRayQuerySupport(dev: *d3d12.ID3D12Device): bool {
    if Target.os != Os.Windows || raw.IsNull(dev) {
        return false
    }
    unsafe "dev is a live ID3D12Device" {
        var o5 := Zero[d3d12.D3d12FeatureDataD3d12Options5]()
        if (*dev).CheckFeatureSupport(
            d3d12.D3d12FeatureD3d12Options5,
            raw.PtrCast[d3d12.D3d12FeatureDataD3d12Options5, void](raw.OfMut(mut o5)),
            Cast[windows.Uint](SizeOf[d3d12.D3d12FeatureDataD3d12Options5]()),
        ) < 0 || o5.raytracing_tier < d3d12.D3d12RaytracingTier11 {
            return false
        }
        var d5_ptr: *void = raw.Null[void]()
        qhr := (*dev).QueryInterface(raw.Of(&d3d12.IidID3D12Device5), raw.OfMut(mut d5_ptr))
        if qhr < 0 || raw.IsNull(d5_ptr) {
            return false
        }
        d5 := raw.PtrCast[void, d3d12.ID3D12Device5](d5_ptr)
        _ = (*d5).Release()
    }
    return true
}

/// Queries ID3D12Device5 on dev and ID3D12GraphicsCommandList4 on cmd; releases
/// any partial acquisition if either fails.
AcquireRayInterfaces(
    dev: *d3d12.ID3D12Device,
    cmd: *d3d12.ID3D12GraphicsCommandList,
    out_dev5: mut *d3d12.ID3D12Device5,
    out_cmd4: mut *d3d12.ID3D12GraphicsCommandList4,
): bool {
    *out_dev5 = raw.Null[d3d12.ID3D12Device5]()
    *out_cmd4 = raw.Null[d3d12.ID3D12GraphicsCommandList4]()
    if Target.os != Os.Windows || raw.IsNull(dev) || raw.IsNull(cmd) {
        return false
    }
    unsafe "dev and cmd are live ID3D12Device and ID3D12GraphicsCommandList" {
        var d5_ptr: *void = raw.Null[void]()
        if (*dev).QueryInterface(
            raw.Of(&d3d12.IidID3D12Device5),
            raw.OfMut(mut d5_ptr),
        ) < 0 || raw.IsNull(d5_ptr) {
            return false
        }
        d5 := raw.PtrCast[void, d3d12.ID3D12Device5](d5_ptr)
        var cl4_ptr: *void = raw.Null[void]()
        if (*cmd).QueryInterface(
            raw.Of(&d3d12.IidID3D12GraphicsCommandList4),
            raw.OfMut(mut cl4_ptr),
        ) < 0 || raw.IsNull(cl4_ptr) {
            _ = (*d5).Release()
            return false
        }
        *out_dev5 = d5
        *out_cmd4 = raw.PtrCast[void, d3d12.ID3D12GraphicsCommandList4](cl4_ptr)
    }
    return true
}

BufferInitState(spec: &BufferSpec): d3d12.D3d12ResourceStates {
    if spec.accel_store {
        return d3d12.D3d12ResourceStateRaytracingAccelerationStructure
    }
    if spec.map_write {
        return d3d12.D3d12ResourceStateGenericRead
    }
    if spec.map_read {
        return d3d12.D3d12ResourceStateCopyDest
    }
    return d3d12.D3d12ResourceStateCommon
}

MakeTriangleGeometryDesc(
    vertex_va: u64,
    stride: u64,
    vertex_count: u32,
    index_va: u64,
    index_count: u32,
): d3d12.D3d12RaytracingGeometryDesc {
    tri := d3d12.D3d12RaytracingGeometryTrianglesDesc(
        transform3x4: 0,
        index_format: DxgiFormatR32Uint,
        vertex_format: DxgiFormatR32g32b32Float,
        index_count: Cast[windows.Uint](index_count),
        vertex_count: Cast[windows.Uint](vertex_count),
        index_buffer: index_va,
        vertex_buffer: d3d12.D3d12GpuVirtualAddressAndStride(
            start_address: vertex_va,
            stride_in_bytes: stride,
        ),
    )
    var g := Zero[d3d12.D3d12RaytracingGeometryDesc]()
    g.type_ = d3d12.D3d12RaytracingGeometryTypeTriangles
    g.flags = d3d12.D3d12RaytracingGeometryFlagOpaque
    (mut g.anon0).SetTriangles(tri)
    return g
}

AccelBuildFlags(
    fast_trace: bool,
    updatable: bool,
    update: bool,
): d3d12.D3d12RaytracingAccelerationStructureBuildFlags {
    var flags := if fast_trace {
        d3d12.D3d12RaytracingAccelerationStructureBuildFlagPreferFastTrace
    } else {
        d3d12.D3d12RaytracingAccelerationStructureBuildFlagPreferFastBuild
    }
    if updatable {
        flags |= d3d12.D3d12RaytracingAccelerationStructureBuildFlagAllowUpdate
    }
    if update {
        flags |= d3d12.D3d12RaytracingAccelerationStructureBuildFlagPerformUpdate
    }
    return flags
}

struct PrebuildInfoArgs {
    dev: *d3d12.ID3D12Device
    dev5: *d3d12.ID3D12Device5
    inputs: d3d12.D3d12BuildRaytracingAccelerationStructureInputs
    out_info: d3d12.D3d12RaytracingAccelerationStructurePrebuildInfo
    rem_hr: windows.Hresult
}

PrebuildInfoSys(arg: *u8) {
    if Target.os != Os.Windows {
        return
    }
    unsafe "arg points to live PrebuildInfoArgs with live ID3D12Device5" {
        p := raw.PtrCast[u8, PrebuildInfoArgs](arg)
        (*(*p).dev5).GetRaytracingAccelerationStructurePrebuildInfo(
            raw.Of(&(*p).inputs),
            raw.OfMut(mut (*p).out_info),
        )
        if (*p).out_info.result_data_max_size_in_bytes == 0 && !raw.IsNull((*p).dev) {
            (*p).rem_hr = (*(*p).dev).GetDeviceRemovedReason()
        }
    }
}

/// Queries D3D12 prebuild sizes for a BLAS or TLAS, rounded up to 256-byte alignment.
export Device.AccelSizes(&self, d: AccelDesc): Error!AccelSizes {
    if Target.os != Os.Windows {
        fail Unsupported
    }
    if self.lost {
        fail DxFail(kind: self.loss_reason, code: 0, call: CallCreateResource, at: -1)
    }
    if !self.ray_query || raw.IsNull(self.dev5) {
        fail DxFail(kind: ErrKind.MissingRayQuery, code: 0, call: CallCreateResource, at: -1)
    }
    var ar := try Arena.New(self.heap)
    defer ar.Free()

    var inputs := Zero[d3d12.D3d12BuildRaytracingAccelerationStructureInputs]()
    inputs.flags = AccelBuildFlags(d.fast_trace, d.updatable, false)
    inputs.descs_layout = d3d12.D3d12ElementsLayoutArray
    var geoms := List[d3d12.D3d12RaytracingGeometryDesc].New(&ar)
    if d.top {
        inputs.type_ = d3d12.D3d12RaytracingAccelerationStructureTypeTopLevel
        inputs.num_descs = Cast[windows.Uint](d.instances)
        (mut inputs.anon0).SetInstanceDescs(0)
    } else {
        n := d.geometries.Len()
        try geoms.Reserve(n)
        for i in 0..n {
            g := &d.geometries[i]
            try geoms.Push(MakeTriangleGeometryDesc(
                0,
                12,
                Cast[u32](g.vertices),
                0,
                Cast[u32](g.triangles * 3),
            ))
        }
        inputs.type_ = d3d12.D3d12RaytracingAccelerationStructureTypeBottomLevel
        inputs.num_descs = Cast[windows.Uint](n)
        (mut inputs.anon0).SetPGeometryDescs(raw.Data(geoms.Items()))
    }
    var args := PrebuildInfoArgs(
        dev: self.dev,
        dev5: self.dev5,
        inputs,
        out_info: Zero[d3d12.D3d12RaytracingAccelerationStructurePrebuildInfo](),
        rem_hr: HresultSOk,
    )
    SysRun(mut args, PrebuildInfoSys)
    if args.out_info.result_data_max_size_in_bytes == 0 {
        if args.rem_hr != HresultSOk {
            fail DxFail(
                kind: LossKindFromHr(args.rem_hr),
                code: i64(args.rem_hr),
                call: CallCreateResource,
                at: -1,
            )
        }
        fail DxFail(kind: ErrKind.Driver, code: 0, call: CallCreateResource, at: -1)
    }
    return AccelSizes(
        result: AlignAccelU64(args.out_info.result_data_max_size_in_bytes),
        build_scratch: AlignAccelU64(args.out_info.scratch_data_size_in_bytes),
        update_scratch: if d.updatable { AlignAccelU64(args.out_info.update_scratch_data_size_in_bytes) } else { 0 },
    )
}

/// Registers an acceleration structure backed by buf_nh (already created in
/// RAYTRACING_ACCELERATION_STRUCTURE state) and returns its handle and GPU VA.
export Device.CreateAccel(
    mut self,
    buf_nh: u64,
    size: int,
    top: bool,
    label: str,
): Error!(id: u64, address: u64) {
    _ = size
    _ = label
    if Target.os != Os.Windows {
        fail Unsupported
    }
    if self.lost {
        fail DxFail(kind: self.loss_reason, code: 0, call: CallCreateResource, at: -1)
    }
    if !self.ray_query || raw.IsNull(self.dev5) {
        fail DxFail(kind: ErrKind.MissingRayQuery, code: 0, call: CallCreateResource, at: -1)
    }
    if buf_nh == 0 {
        fail DxFail(kind: ErrKind.Driver, code: 0, call: CallCreateResource, at: -1)
    }
    var gpu_va: u64 = 0
    unsafe "buf_nh is a live DxBuffer" {
        bp := raw.FromAddr[DxBuffer](Trunc[uint](buf_nh))
        gpu_va = (*bp).gpu_va
    }
    a := self.heap.Alloc()
    id := try AllocRec(a, DxAccel(buf_nh, gpu_va, top))
    self.live_native += 1
    return (id, address: gpu_va)
}

/// Destroys a D3D12 acceleration structure handle; its backing buffer is closed separately.
export Device.DestroyAccel(mut self, id: u64) {
    if Target.os != Os.Windows || id == 0 {
        return
    }
    _ = FreeRec[DxAccel](self.heap.Alloc(), id)
    if self.live_native > 0 {
        self.live_native -= 1
    }
}

/// Pre-allocates geometry descriptor storage so replay never allocates.
export Device.ReserveGeometries(mut self, n: int): OutOfMemory!void {
    a := self.heap.Alloc()
    if self.accel_geoms.Len() < n {
        try self.accel_geoms.Resize(a, n, Zero[d3d12.D3d12RaytracingGeometryDesc]())
    }
}

/// Copies 64-byte D3D12_RAYTRACING_INSTANCE_DESC records into the upload ring
/// aligned to 16 bytes and returns their GPU virtual address.
export Device.StageInstances(mut self, records: []u8): Error!u64 {
    if Target.os != Os.Windows {
        fail Unsupported
    }
    if self.lost {
        fail DxFail(kind: self.loss_reason, code: 0, call: CallMap, at: -1)
    }
    if !self.ray_query {
        fail DxFail(kind: ErrKind.MissingRayQuery, code: 0, call: CallMap, at: -1)
    }
    n := records.Len()
    if n == 0 {
        return 0
    }
    (cpu, off, gpu_va, ..) := try self.AllocUploadSpan(Cast[u64](n), InstanceDescAlignment, true)
    unsafe "cpu points to n writable upload bytes and records has n bytes" {
        raw.Copy(cpu, raw.Data(records), n)
    }
    return gpu_va + off
}

// Appends one OpAccelGeometry record for the next OpBuildAccel on d.
ReplayAccelGeometry(d: *Device, geom_count: mut int, words: []u64, wi: int) {
    unsafe "d is a live Device with pre-reserved accel_geoms and live DxBuffer handles" {
        vb := raw.FromAddr[DxBuffer](Trunc[uint](words[wi + 1]))
        ib := raw.FromAddr[DxBuffer](Trunc[uint](words[wi + 3]))
        v_va := (*vb).gpu_va + words[wi + 2]
        i_va := (*ib).gpu_va + words[wi + 4]
        stride := u64(Lo32(words[wi + 5]))
        icount := Hi32(words[wi + 5])
        vcount := HdrArg(words[wi])
        n := *geom_count
        (*d).accel_geoms[n] = MakeTriangleGeometryDesc(v_va, stride, vcount, i_va, icount)
        *geom_count = n + 1
    }
}

// Replays OpBuildAccel via ID3D12GraphicsCommandList4::BuildRaytracingAccelerationStructure.
ReplayBuildAccel(d: *Device, geom_count: mut int, words: []u64, wi: int) {
    if Target.os != Os.Windows {
        *geom_count = 0
        return
    }
    w0 := words[wi]
    flags := HdrFlags(w0)
    top := (flags & BuildFlagTop) != 0
    is_update := (flags & BuildFlagUpdate) != 0
    updatable := (flags & BuildFlagUpdatable) != 0
    fast_trace := (flags & BuildFlagFastTrace) != 0
    unsafe "d.cmd_list4 is recording and accel/scratch handles are live for this submission" {
        cmd4 := (*d).cmd_list4
        if raw.IsNull(cmd4) {
            *geom_count = 0
            return
        }
        ap := raw.FromAddr[DxAccel](Trunc[uint](words[wi + 1]))
        sp := raw.FromAddr[DxBuffer](Trunc[uint](words[wi + 2]))
        dest_va := (*ap).gpu_va
        scratch_va := (*sp).gpu_va + words[wi + 3]

        var inputs := Zero[d3d12.D3d12BuildRaytracingAccelerationStructureInputs]()
        inputs.flags = AccelBuildFlags(fast_trace, updatable, is_update)
        inputs.descs_layout = d3d12.D3d12ElementsLayoutArray
        if top {
            inputs.type_ = d3d12.D3d12RaytracingAccelerationStructureTypeTopLevel
            inputs.num_descs = Cast[windows.Uint](HdrArg(w0))
            (mut inputs.anon0).SetInstanceDescs(words[wi + 4])
        } else {
            inputs.type_ = d3d12.D3d12RaytracingAccelerationStructureTypeBottomLevel
            inputs.num_descs = Cast[windows.Uint](*geom_count)
            (mut inputs.anon0).SetPGeometryDescs(raw.Data((*d).accel_geoms.Items()))
        }
        desc := d3d12.D3d12BuildRaytracingAccelerationStructureDesc(
            dest_acceleration_structure_data: dest_va,
            inputs,
            source_acceleration_structure_data: if is_update { dest_va } else { 0 },
            scratch_acceleration_structure_data: scratch_va,
        )
        (*cmd4).BuildRaytracingAccelerationStructure(
            raw.Of(&desc),
            0,
            raw.Null[d3d12.D3d12RaytracingAccelerationStructurePostbuildInfoDesc](),
        )
    }
    *geom_count = 0
}

/// Returns the number of live user-created native objects on this device.
export Device.LiveNativeForTest(&self): int {
    return self.live_native
}

/// Reports whether buffer nh has a pending pre-submit zeroing copy queued.
export Device.BufferAwaitsZero(&self, nh: u64): bool {
    if Target.os != Os.Windows || nh == 0 || self.pending_zeros.Len() == 0 {
        return false
    }
    unsafe "nh is a live DxBuffer" {
        res := (*raw.FromAddr[DxBuffer](Trunc[uint](nh))).res
        for i in 0..self.pending_zeros.Len() {
            if raw.Same(self.pending_zeros[i].res, res) {
                return true
            }
        }
    }
    return false
}
