// Why: a program may paint with one device and show the result with another,
// so that neither waits for the other or dies with it. Through the memory of
// the host a large picture takes longer than painting it.
//
// What: SharedWriter, SharedKey, SharedReader, SharedContent,
// Device.NewSharedBuffer and OpenSharedBuffer.
//
// How: three buffers of one adapter's memory take turns (turns.mk). The writer
// waits on the host until its GPU has filled one and only then lets the
// reader see it, so a reader's queue never waits for the writer's work, and
// the reader polls its own GPU before a buffer goes back. A buffer that an end
// does not hold is marked away, and every use of it is a misuse.

import std.core
import std.gpu.vk

/// The end of a shared buffer that fills it. Linear: end it with Close.
export linear struct SharedWriter {
    turns: Turns
    buffers: [3]Buffer
    target: int
}

/// The way into a shared buffer for the task that reads it. It goes to
/// another task by value, opens a reader as often as one is needed, one at a
/// time, and keeps the memory alive while it exists. Linear: end it with
/// Close.
export linear struct SharedKey {
    turns: Turns
    size: int
    usage: BufferUsage
    backend: Backend
    identity: [32]u8
    // None on the stub.
    memory: ?[3]vk.SharedMemory
}

/// The end of a shared buffer that reads it. Linear: end it with Close.
export linear struct SharedReader {
    buffers: [3]Buffer
    slot: u32
    generation: u32
    // Indices, or -1: the content in use, and the one before it as long as
    // this device's GPU may still read it.
    current: int
    previous: int
    number: u64
}

/// One content a reader holds: the index of its buffer, and its number as
/// Publish returned it.
export struct SharedContent {
    export index: int
    export number: u64
}

// What a device keeps of a reader until its GPU is done with it.
linear struct SharedReaderEntry {
    turns: Turns
    buffers: [3]u32
    held: [2]int
}

SharedReaderEntry.End(self) {
    SharedReaderEntry(turns, held, ..) := self
    for i in held {
        if i >= 0 {
            turns.Return(i)
        }
    }
    turns.Shut()
    turns.Free()
}

ValidateSharedUsage(u: &BufferUsage): Invalid!void {
    try ValidateBufferUsage(u)
    if u.map_read || u.map_write || u.accel_input || u.accel_scratch {
        fail Invalid(misuse: Misuse.BadUsage, at: -1)
    }
}

SharedDesc(size: int, u: &BufferUsage, label: str): vk.BufferDesc from label {
    return vk.BufferDesc(
        size,
        vertex: u.vertex,
        index: u.index,
        uniform: u.uniform,
        uniform_dynamic: u.uniform_dynamic,
        storage: u.storage,
        copy_src: u.copy_src,
        copy_dst: u.copy_dst,
        label,
        ..zero
    )
}

/// Makes a buffer of size bytes for this device to fill and another device
/// of the same adapter to read. It takes three times its size: the ends
/// hold different buffers of three, which take turns, all zeroed at first.
/// usage is what both ends do with it, without map_read, map_write and the
/// accel usages. The writer stays with this device, and the key goes to the
/// task of the other one.
///
/// This device's Memory counts all three until the writer is closed, and
/// the reader's does from then on. When both ends are closed, a key alone
/// keeps the memory, and no device counts it.
///
/// Errors: Missing(SharedBuffers) on a device opened without the feature,
/// Invalid(BadUsage), Invalid(LimitExceeded), OutOfDeviceMemory, DeviceLost.
export Device.NewSharedBuffer(
    mut self,
    size: int,
    usage: BufferUsage,
    label: str,
): Error!(writer: SharedWriter, key: SharedKey) {
    try self.CheckAlive()
    if !self.Features().shared_buffers {
        fail Missing(feature: Feature.SharedBuffers)
    }
    try ValidateSharedUsage(&usage)
    if size <= 0 || size > self.Limits().max_buffer_size {
        fail Invalid(misuse: Misuse.LimitExceeded, at: -1)
    }
    turns := try Turns.New()
    onerr turns.Free()
    made := try self.NativeCreateShared(size, &usage, label)
    onerr CloseSharedMemory(made.memory)
    buffers := try self.KeepShared(made.ids, size, usage)
    return (
        writer: SharedWriter(turns: turns.Clone(), buffers, target: -1),
        key: SharedKey(
            turns,
            size,
            usage,
            backend: self.Backend(),
            identity: self.NativeIdentity(),
            memory: made.memory,
        ),
    )
}

CloseSharedMemory(memory: ?[3]vk.SharedMemory) {
    if mems := memory {
        for m in mems {
            vk.CloseSharedMemory(m)
        }
    }
}

// The handles of three native buffers just created, which go if there is no
// room. Nobody holds any of them yet.
Device.KeepShared(
    mut self,
    ids: [3]u64,
    size: int,
    usage: BufferUsage,
): OutOfMemory![3]Buffer {
    a := self.heap.Alloc()
    var entry := BufferEntry(
        size,
        usage,
        state: BufState.New(false, ResCommon),
        native_handle: ids[0],
        away: true,
    )
    b0 := self.KeepBuffer(entry) else e {
        self.state.Mut().native.DestroyBuffer(a, ids[1])
        self.state.Mut().native.DestroyBuffer(a, ids[2])
        fail e
    }
    onerr b0.Close(self)
    entry.native_handle = ids[1]
    b1 := self.KeepBuffer(entry) else e {
        self.state.Mut().native.DestroyBuffer(a, ids[2])
        fail e
    }
    onerr b1.Close(self)
    entry.native_handle = ids[2]
    b2 := try self.KeepBuffer(entry)
    return [b0, b1, b2]
}

Device.CheckHandle(&self, b: &Buffer): Invalid!void {
    if b.device != self.serial || !self.state.Ref().buffers.IsLive(b.slot, b.generation) {
        fail Invalid(misuse: Misuse.StaleHandle, at: -1)
    }
}

Device.SetAway(mut self, b: &Buffer, away: bool) {
    self.state.Mut().buffers.GetMut(b.slot).away = away
}

/// Buffer i of the three, 0 to SharedTurns - 1, for bind groups and
/// commands. Only the one Target names can be used, and the others are a
/// misuse (NotHeld). O(1).
export SharedWriter.Buffer(&self, i: int): &Buffer from self {
    return &self.buffers[i]
}

/// The index of the buffer to fill with the next content, the same until
/// Publish. Its bytes are left over from an earlier content or zero, so
/// write all that a reader may look at. Never waits: with no free buffer it
/// takes back the last content, if the reader has not taken it, and the
/// reader then goes on with what it has until the next one. Ask when there is
/// something to write. dev is the device that made the shared buffer; any
/// other is Invalid(StaleHandle). O(1).
export SharedWriter.Target(mut self, dev: mut Device): Invalid!int {
    try dev.CheckHandle(&self.buffers[0])
    if self.target < 0 {
        self.target = self.turns.Target()
        dev.SetAway(&self.buffers[self.target], false)
    }
    return self.target
}

/// Makes the target the newest content and returns its number: 1 for the
/// first, and one more each time. First waits until this device's GPU has
/// finished every submission, so a reader can never see an unfinished
/// content, and its GPU never waits for this one. The reader is not waited
/// for either.
///
/// Errors: Invalid(BadUsage) without a target, Invalid(StaleHandle) for
/// another device, DeviceLost, Canceled (repeatable). After an error the
/// reader keeps what was published before. Suspends.
export SharedWriter.Publish(mut self, io: Io, dev: mut Device): Error!u64 {
    try dev.CheckHandle(&self.buffers[0])
    if self.target < 0 {
        fail Invalid(misuse: Misuse.BadUsage, at: -1)
    }
    try dev.CheckAlive()
    b := &self.buffers[self.target]
    try dev.NativeGiveShared(b)
    dev.WaitIdle(io) else e {
        // The target is still this device's.
        _ = dev.NativeTakeShared(b) else {}
        fail e
    }
    dev.SetAway(b, true)
    i := self.target
    self.target = -1
    return self.turns.Publish(i)
}

/// Ends the writer. What was published stays for the reader, also when dev is
/// lost or closed next. Panics (code 12) given another device. O(1).
export SharedWriter.Close(self, dev: mut Device) {
    SharedWriter(turns, buffers, ..) := self
    [b0, b1, b2] := buffers
    b0.Close(dev)
    b1.Close(dev)
    b2.Close(dev)
    turns.EndWriter()
    turns.Free()
}

/// Ends the key: no reader can be opened any more. One that is open stays.
/// O(1).
export SharedKey.Close(self) {
    SharedKey(turns, memory, ..) := self
    CloseSharedMemory(memory)
    turns.Free()
}

/// Opens the reading end of the shared buffer that key came with. A key
/// opens one again after the last was closed, for example with a new device
/// after a lost one, and the new reader finds the newest content.
///
/// Errors: Missing(SharedBuffers) on a device opened without the feature,
/// Invalid(AdapterMismatch) on another adapter or driver than the writer's,
/// Invalid(ReaderOpen) while there is a reader or the GPU has not finished
/// with a closed one, OutOfDeviceMemory, DeviceLost. On the first two the way
/// through the host is left: MapRead there, WriteBuffer here.
export Device.OpenSharedBuffer(
    mut self,
    key: &SharedKey,
    label: str,
): Error!SharedReader {
    try self.CheckAlive()
    if !self.Features().shared_buffers {
        fail Missing(feature: Feature.SharedBuffers)
    }
    here := self.NativeIdentity()
    if key.backend != self.Backend() || !core.BytesEqual(&key.identity, 0, &here) {
        fail Invalid(misuse: Misuse.AdapterMismatch, at: -1)
    }
    if !key.turns.Open() {
        fail Invalid(misuse: Misuse.ReaderOpen, at: -1)
    }
    onerr key.turns.Shut()
    ids := try self.NativeOpenShared(key, label)
    buffers := try self.KeepShared(ids, key.size, key.usage)
    a := self.heap.Alloc()
    entry := SharedReaderEntry(
        turns: key.turns.Clone(),
        buffers: [buffers[0].slot, buffers[1].slot, buffers[2].slot],
        held: [-1, -1],
    )
    match self.state.Mut().shared_readers.Alloc(a, entry) {
        .Ok(slot, gen_) {
            return SharedReader(
                buffers,
                slot,
                generation: gen_,
                current: -1,
                previous: -1,
                number: 0,
            )
        }
        .Oom(val) {
            SharedReaderEntry(turns, ..) := val
            turns.Free()
            [b0, b1, b2] := buffers
            b0.Close(self)
            b1.Close(self)
            b2.Close(self)
            fail OutOfMemory
        }
    }
}

/// Buffer i of the three, 0 to SharedTurns - 1, for bind groups and
/// commands. Only the one Latest names can be used, and the others are a
/// misuse (NotHeld). O(1).
export SharedReader.Buffer(&self, i: int): &Buffer from self {
    return &self.buffers[i]
}

/// The newest finished content, or none before the first. The reader has it
/// until a later Latest names another index. Never waits: while this device's
/// GPU still uses the content before the current one, the answer stays the
/// current one. dev is the device that opened the reader; any other is
/// Invalid(StaleHandle). Errors: also DeviceLost, OutOfMemory. O(1).
export SharedReader.Latest(mut self, dev: mut Device): Error!?SharedContent {
    try dev.CheckHandle(&self.buffers[0])
    dev.PollFinished()
    try dev.CheckAlive()
    self.ReturnPrevious(dev)
    if self.previous < 0 {
        turns := &dev.state.Ref().shared_readers.Get(self.slot).turns
        if (index, number) := turns.Latest() {
            dev.NativeTakeShared(&self.buffers[index]) else e {
                dev.state.Ref().shared_readers.Get(self.slot).turns.Return(index)
                fail e
            }
            if self.current >= 0 {
                dev.SetAway(&self.buffers[self.current], true)
            }
            self.previous = self.current
            self.current = index
            self.number = number
            dev.SetAway(&self.buffers[index], false)
            self.ReturnPrevious(dev)
        }
    }
    if self.current < 0 {
        return none
    }
    return some(SharedContent(index: self.current, number: self.number))
}

// Gives the content before the current one back if this GPU is done with it.
SharedReader.ReturnPrevious(mut self, dev: mut Device) {
    if self.previous < 0 {
        return
    }
    st := dev.state.Mut()
    b := &self.buffers[self.previous]
    if st.buffers.LastUse(b.slot) > st.serials.completed {
        return
    }
    // Without a submission since, it was never taken over.
    match mut st.native {
        .Vk(v) { v.ForgetBuffer(st.buffers.Get(b.slot).native_handle) }
        .Stub(..) | .Dx(..) {}
    }
    st.shared_readers.Get(self.slot).turns.Return(self.previous)
    self.previous = -1
}

/// Ends the reader. Its buffers go back to the writer when this device's GPU
/// is done with them, at once if dev is lost, and the newest content stays for
/// the next reader. Panics (code 12) given another device. O(1).
export SharedReader.Close(self, dev: mut Device) {
    SharedReader(buffers, slot, current, previous, ..) := self
    if buffers[0].device != dev.serial {
        Panic("gpu: a handle closed with another device")
    }
    st := dev.state.Mut()
    var last: u64 = 0
    for i in 0..SharedTurns {
        use := st.buffers.LastUse(buffers[i].slot)
        last = if use > last { use } else { last }
    }
    for i in 0..SharedTurns {
        // A bind group may still have it.
        st.buffers.GetMut(buffers[i].slot).away = true
        // All go together, so that Memory never counts one of them alone.
        st.buffers.StampUse(buffers[i].slot, last)
    }
    st.shared_readers.GetMut(slot).held = [current, previous]
    lost := st.lost
    [b0, b1, b2] := buffers
    b0.Close(dev)
    b1.Close(dev)
    b2.Close(dev)
    if lost {
        dev.EndSharedReader(slot)
    } else {
        dev.QueueOrRelease(DefSharedReader, slot, last)
    }
}

Device.EndSharedReader(mut self, slot: u32) {
    a := self.heap.Alloc()
    match self.state.Mut().shared_readers.Release(a, slot) {
        some(e) { e.End() }
        none {}
    }
}

struct NativeShared {
    ids: [3]u64
    memory: ?[3]vk.SharedMemory
}

Device.NativeCreateShared(
    mut self,
    size: int,
    usage: &BufferUsage,
    label: str,
): Error!NativeShared {
    self.PassLossPoint(LossPoint.Allocation)
    a := self.heap.Alloc()
    var ids: [3]u64 = [0; 3]
    match mut self.state.Mut().native {
        .Stub(s) {
            for i in 0..SharedTurns {
                ids[i] = s.CreateBuffer(a, size) else e {
                    for k in 0..i {
                        s.DestroyBuffer(a, ids[k])
                    }
                    fail self.RecordStubLoss(e)
                }
            }
            return NativeShared(ids, memory: none)
        }
        .Vk(v) {
            var mems: [3]vk.SharedMemory = [Zero[vk.SharedMemory](); 3]
            for i in 0..SharedTurns {
                (id, mem) := v.CreateSharedBuffer(SharedDesc(size, usage, label)) else e {
                    for k in 0..i {
                        vk.CloseSharedMemory(mems[k])
                        v.DestroyBuffer(ids[k])
                    }
                    fail self.RecordNativeVkError(e)
                }
                ids[i] = id
                mems[i] = mem
            }
            return NativeShared(ids, memory: some(mems))
        }
        .Dx(..) { fail Missing(feature: Feature.SharedBuffers) }
    }
}

Device.NativeOpenShared(mut self, key: &SharedKey, label: str): Error![3]u64 {
    self.PassLossPoint(LossPoint.Allocation)
    a := self.heap.Alloc()
    var ids: [3]u64 = [0; 3]
    match mut self.state.Mut().native {
        .Stub(s) {
            for i in 0..SharedTurns {
                ids[i] = s.OpenSharedBuffer(a, key.size) else e {
                    for k in 0..i {
                        s.DestroyBuffer(a, ids[k])
                    }
                    fail self.RecordStubLoss(e)
                }
            }
        }
        .Vk(v) {
            mems := key.memory.Must()
            for i in 0..SharedTurns {
                d := SharedDesc(key.size, &key.usage, label)
                ids[i] = v.OpenSharedBuffer(d, mems[i]) else e {
                    for k in 0..i {
                        v.DestroyBuffer(ids[k])
                    }
                    fail self.RecordNativeVkError(e)
                }
            }
        }
        .Dx(..) { fail Missing(feature: Feature.SharedBuffers) }
    }
    return ids
}

// The next submission hands b to the other end's device after its commands.
Device.NativeGiveShared(mut self, b: &Buffer): OutOfMemory!void {
    st := self.state.Mut()
    nh := st.buffers.Get(b.slot).native_handle
    match mut st.native {
        .Vk(v) { try v.GiveBuffer(nh) }
        .Stub(..) | .Dx(..) {}
    }
}

// The next submission takes b over before its commands.
Device.NativeTakeShared(mut self, b: &Buffer): OutOfMemory!void {
    st := self.state.Mut()
    nh := st.buffers.Get(b.slot).native_handle
    match mut st.native {
        .Vk(v) { try v.TakeBuffer(nh) }
        .Stub(..) | .Dx(..) {}
    }
}

// Which adapter and driver this is: memory opens only where it is the same.
Device.NativeIdentity(&self): [32]u8 {
    return match &self.state.Ref().native {
        .Vk(v) { v.Identity() }
        .Stub(..) | .Dx(..) { [0; 32] }
    }
}
