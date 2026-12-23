// Why: a device takes memory from the driver in blocks and keeps them, so a
// program that adds up its own buffers and textures knows too little to stay
// inside a budget.
//
// What: MemoryUse, DeviceMemory, Device.Memory.
//
// How: the backends count what they hold; nothing is asked of the driver.

/// Bytes of one kind of memory.
export struct MemoryUse {
    /// What the device holds of the driver.
    export reserved: int
    /// The part that live buffers, textures and acceleration structures
    /// take, at the driver's sizes. The rest is free space in blocks and the
    /// library's own upload memory.
    export used: int
}

/// What Device.Memory found: the adapter's own memory, and memory shared
/// with the processor. An adapter without memory of its own may count all of
/// it as either.
export struct DeviceMemory {
    export local: MemoryUse
    export shared: MemoryUse
}

/// The memory this device holds now. Buffers and textures under 32 MiB on
/// Vulkan, and buffers up to 64 MiB on D3D12, lie in blocks of 64 MiB that
/// stay until Close; every larger one, and every D3D12 texture, has memory of
/// its own that goes back with it. An object closed while the GPU uses it
/// counts until it is released. Images of a swapchain, pipelines, descriptors
/// and what the driver keeps for itself are not in it. A shared buffer counts
/// for the writer's device until the writer is closed, then for the
/// reader's. O(objects); allocates nothing.
export Device.Memory(&self): DeviceMemory {
    var m := match &self.state.Ref().native {
        .Stub(s) {
            n := s.BufferBytes()
            (local: n, local_used: n, shared: u64(0), shared_used: u64(0))
        }
        .Dx(d) { d.HeldMemory() }
        .Vk(v) { v.HeldMemory() }
    }
    opened := self.OpenedMemory()
    m.local += opened.local
    m.local_used += opened.local
    m.shared += opened.shared
    m.shared_used += opened.shared
    return DeviceMemory(
        local: MemoryUse(reserved: Cast[int](m.local), used: Cast[int](m.local_used)),
        shared: MemoryUse(reserved: Cast[int](m.shared), used: Cast[int](m.shared_used)),
    )
}

// The shared buffers this device reads whose writer is gone, which nothing
// else counts any more.
Device.OpenedMemory(&self): (local: u64, shared: u64) {
    st := self.state.Ref()
    var local: u64 = 0
    var shared: u64 = 0
    for i in 0..st.shared_readers.items.Len() {
        r := &st.shared_readers.items[i]
        if !r.turns.WriterEnded() {
            continue
        }
        for slot in r.buffers {
            b := st.buffers.Get(slot)
            match &st.native {
                .Vk(v) {
                    n := v.TakenMemory(b.native_handle)
                    local += n.local
                    shared += n.shared
                }
                .Stub(..) { local += Cast[u64](b.size) }
                .Dx(..) {}
            }
        }
    }
    return (local, shared)
}
