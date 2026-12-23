// Why: two devices of one adapter can use the same memory, but Vulkan names
// the way in after the operating system and asks for much to be repeated
// exactly by the device that opens it.
//
// What: Device.CreateSharedBuffer, OpenSharedBuffer, GiveBuffer, TakeBuffer
// and Identity, CloseSharedMemory, and the submission's part of a change of
// owner.
//
// How: every shared buffer has a dedicated allocation of an opaque handle
// type, which only the same driver on the same adapter opens. The memory
// belongs to one device at a time: a submission of the giver ends with the
// release to VK_QUEUE_FAMILY_EXTERNAL, and the taker's next one begins with
// the acquire. That the first is finished before the second is submitted is
// the caller's part; no semaphore crosses devices. A taker that only read
// gives nothing back, because it may be lost and have nothing to give with:
// the giver writes the memory without a look at the old bytes, and a second
// taker reads what the first one read.

import c.vulkan
import std.core
import std.raw
import std.sys

// What std.gpu lets a shared buffer be used for.
const SharedBufferUsages: u32 = Cast[u32](vulkan.VkBufferUsageTransferSrcBit) | Cast[u32](vulkan.VkBufferUsageTransferDstBit) | Cast[u32](vulkan.VkBufferUsageUniformBufferBit) | Cast[u32](vulkan.VkBufferUsageStorageBufferBit) | Cast[u32](vulkan.VkBufferUsageIndexBufferBit) | Cast[u32](vulkan.VkBufferUsageVertexBufferBit)

// The device extension that carries memory handles here, NUL-terminated, or
// "" on a system without one.
SharedMemoryExtension(): str {
    return match Target.os {
        .Windows { "VK_KHR_external_memory_win32\x00" }
        .Linux { "VK_KHR_external_memory_fd\x00" }
        _ { "" }
    }
}

SharedHandleType(): vulkan.VkExternalMemoryHandleTypeFlagBits {
    return if Target.os == core.Os.Windows { vulkan.VkExternalMemoryHandleTypeOpaqueWin32Bit } else { vulkan.VkExternalMemoryHandleTypeOpaqueFdBit }
}

// The memory of buf by sharing, which is not Sharing.None.
AllocSharedMem(
    st: mut VkDeviceState,
    req: &vulkan.VkMemoryRequirements,
    mem_type: u32,
    buf: u64,
    sharing: Sharing,
): Error!VkMemAlloc {
    var kind := mem_type
    var vkmem: u64 = 0
    match sharing {
        .None { fail Unsupported }
        .Give {
            try CheckAllocationSize(&st, req.size, kind)
            var give := Zero[vulkan.VkExportMemoryAllocateInfo]()
            give.s_type = vulkan.VkStructureTypeExportMemoryAllocateInfo
            give.handle_types = Cast[u32](SharedHandleType())
            unsafe "give outlives the call that reads it" {
                more := raw.PtrCast[vulkan.VkExportMemoryAllocateInfo, void](raw.Of(&give))
                vkmem = try AllocRawVkMemory(st, req.size, kind, buf, 0, false, more)
            }
        }
        .Take(mem) {
            kind = mem.mem_type
            if mem.size != req.size || kind >= 32 || (req.memory_type_bits & (u32(1) << kind)) == 0 {
                fail Driver(
                    code: i64(vulkan.VkErrorInvalidExternalHandle),
                    call: CallAllocateMemory,
                )
            }
            vkmem = try OpenRawVkMemory(st, &mem, buf)
        }
    }
    return VkMemAlloc(
        mem_type: kind,
        block_idx: -1,
        span_id: -1,
        dedicated_mem: vkmem,
        offset: 0,
        size: req.size,
        mapped_ptr: 0,
    )
}

OpenRawVkMemory(st: mut VkDeviceState, mem: &SharedMemory, buf: u64): Error!u64 {
    if Target.os == core.Os.Windows {
        unsafe "the import only reads the handle, which stays the caller's" {
            var take := Zero[vulkan.VkImportMemoryWin32HandleInfoKhr]()
            take.s_type = vulkan.VkStructureTypeImportMemoryWin32HandleInfoKhr
            take.handle_type = SharedHandleType()
            take.handle = raw.FromAddr[void](Trunc[uint](mem.handle))
            more := raw.PtrCast[vulkan.VkImportMemoryWin32HandleInfoKhr, void](raw.Of(&take))
            return try AllocRawVkMemory(st, mem.size, mem.mem_type, buf, 0, false, more)
        }
    }
    // An import that succeeds keeps the descriptor it was given.
    dup := sys.VmShmDupFd(Trunc[uint](mem.handle))
    if dup.err != core.SysErr.None {
        fail OutOfMemory
    }
    var take := Zero[vulkan.VkImportMemoryFdInfoKhr]()
    take.s_type = vulkan.VkStructureTypeImportMemoryFdInfoKhr
    take.handle_type = SharedHandleType()
    take.fd = Cast[i32](dup.value)
    unsafe "take outlives the call that reads it" {
        more := raw.PtrCast[vulkan.VkImportMemoryFdInfoKhr, void](raw.Of(&take))
        return AllocRawVkMemory(st, mem.size, mem.mem_type, buf, 0, false, more) else e {
            _ = sys.Close(Cast[uint](dup.value))
            fail e
        }
    }
}

/// Ends the way in that CreateSharedBuffer returned. Memory already opened
/// stays.
export CloseSharedMemory(mem: SharedMemory) {
    _ = sys.Close(Trunc[uint](mem.handle))
}

/// Creates a zeroed buffer whose memory another device can open, and the
/// way in, which the caller ends with CloseSharedMemory.
export Device.CreateSharedBuffer(mut self, d: BufferDesc): Error!(id: u64, mem: SharedMemory) {
    id := try self.MakeBuffer(d, Sharing.Give)
    handle := SharedHandleOf(self.state.Mut(), id) else e {
        self.DestroyBuffer(id)
        fail e
    }
    al := self.state.Ref().buffers[Cast[int](id)].alloc
    return (id, mem: SharedMemory(handle, size: al.size, mem_type: al.mem_type))
}

/// Creates a buffer on memory that CreateSharedBuffer of another device with
/// this Identity made for an equal d. It takes nothing over; TakeBuffer does.
export Device.OpenSharedBuffer(mut self, d: BufferDesc, mem: SharedMemory): Error!u64 {
    return try self.MakeBuffer(d, Sharing.Take(mem))
}

SharedHandleOf(st: mut VkDeviceState, id: u64): Error!u64 {
    unsafe "st.device is live and the buffer has an exportable allocation of its own" {
        dev := HandleFrom[vulkan.VkDeviceT](st.device)
        vkmem := HandleFrom[vulkan.VkDeviceMemoryT](st.buffers[Cast[int](id)].alloc.dedicated_mem)
        if Target.os == core.Os.Windows {
            get := st.dev_d.vk_get_memory_win32handle_khr else fail Unsupported
            var info := Zero[vulkan.VkMemoryGetWin32HandleInfoKhr]()
            info.s_type = vulkan.VkStructureTypeMemoryGetWin32HandleInfoKhr
            info.memory = vkmem
            info.handle_type = SharedHandleType()
            var handle := raw.Null[void]()
            r := get(dev, raw.Of(&info), raw.OfMut(mut handle))
            if r != vulkan.VkSuccess {
                if IsDeviceLostResult(r) { st.lost = true }
                fail MapVkError(r, CallAllocateMemory)
            }
            return Cast[u64](raw.Addr(handle))
        }
        get := st.dev_d.vk_get_memory_fd_khr else fail Unsupported
        var info := Zero[vulkan.VkMemoryGetFdInfoKhr]()
        info.s_type = vulkan.VkStructureTypeMemoryGetFdInfoKhr
        info.memory = vkmem
        info.handle_type = SharedHandleType()
        var fd: i32 = -1
        r := get(dev, raw.Of(&info), raw.OfMut(mut fd))
        if r != vulkan.VkSuccess {
            if IsDeviceLostResult(r) { st.lost = true }
            fail MapVkError(r, CallAllocateMemory)
        }
        return Cast[u64](fd)
    }
}

/// The adapter and the driver, as deviceUUID and driverUUID.
export Device.Identity(&self): [32]u8 {
    return self.state.Ref().identity
}

/// The memory that OpenSharedBuffer opened for buffer id, by where it lies.
/// HeldMemory leaves it out.
export Device.TakenMemory(&self, id: u64): (local: u64, shared: u64) {
    st := self.state.Ref()
    al := &st.buffers[Cast[int](id)].alloc
    if HeapSide(st, al.mem_type) == 0 {
        return (local: al.size, shared: 0)
    }
    return (local: 0, shared: al.size)
}

/// Makes the next submission take buffer id over from the device that gave
/// it, before its commands. The giver's submission must have finished.
export Device.TakeBuffer(mut self, id: u64): OutOfMemory!void {
    self.ForgetBuffer(id)
    try self.state.Mut().pending_takes.Push(self.heap.Alloc(), id)
}

/// Makes the next submission give buffer id to another device after its
/// commands.
export Device.GiveBuffer(mut self, id: u64): OutOfMemory!void {
    self.ForgetBuffer(id)
    try self.state.Mut().pending_gives.Push(self.heap.Alloc(), id)
}

/// Takes back a TakeBuffer or GiveBuffer that no submission has carried out.
export Device.ForgetBuffer(mut self, id: u64) {
    st := self.state.Mut()
    DropPending(mut st.pending_takes, id)
    DropPending(mut st.pending_gives, id)
}

DropPending(ids: mut HeapList[u64], id: u64) {
    var i := ids.Len() - 1
    for i >= 0 {
        if ids[i] == id {
            _ = ids.Remove(i)
        }
        i -= 1
    }
}

TakePending(st: mut VkDeviceState, cmd: vulkan.VkCommandBuffer) {
    for i in 0..st.pending_takes.Len() {
        ChangeOwner(&st, cmd, st.pending_takes[i], true)
    }
    st.pending_takes.Clear()
}

GivePending(st: mut VkDeviceState, cmd: vulkan.VkCommandBuffer) {
    for i in 0..st.pending_gives.Len() {
        ChangeOwner(&st, cmd, st.pending_gives[i], false)
    }
    st.pending_gives.Clear()
}

ChangeOwner(st: &VkDeviceState, cmd: vulkan.VkCommandBuffer, id: u64, take: bool) {
    rec := &st.buffers[Cast[int](id)]
    if !rec.alive {
        return
    }
    unsafe "cmd is being recorded and the buffer is live" {
        var b := Zero[vulkan.VkBufferMemoryBarrier2]()
        b.s_type = vulkan.VkStructureTypeBufferMemoryBarrier2
        b.buffer = HandleFrom[vulkan.VkBufferT](rec.vk_buffer)
        b.size = vulkan.VkWholeSize
        if take {
            b.src_queue_family_index = vulkan.VkQueueFamilyExternal
            b.dst_queue_family_index = st.queue_family
            b.dst_stage_mask = vulkan.VkPipelineStage2AllCommandsBit
            b.dst_access_mask = vulkan.VkAccess2MemoryReadBit | vulkan.VkAccess2MemoryWriteBit
        } else {
            b.src_queue_family_index = st.queue_family
            b.dst_queue_family_index = vulkan.VkQueueFamilyExternal
            b.src_stage_mask = vulkan.VkPipelineStage2AllCommandsBit
            b.src_access_mask = vulkan.VkAccess2MemoryWriteBit
        }
        var di := Zero[vulkan.VkDependencyInfo]()
        di.s_type = vulkan.VkStructureTypeDependencyInfo
        di.buffer_memory_barrier_count = 1
        di.p_buffer_memory_barriers = raw.Of(&b)
        st.dev_d.vk_cmd_pipeline_barrier2.Must()(cmd, raw.Of(&di))
    }
}
