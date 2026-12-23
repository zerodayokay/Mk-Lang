// Why: a removed device may answer that all is well and that any number of
// submissions is finished, and no driver does so on demand.
//
// What: the ways to ask whether work is done, against a driver of this file:
// waits that end, are cancelled or meet a jumped counter, polls, command
// slots, and the waiter thread when its own timeline jumps.
//
// How: a device state with nothing in it but the calls for semaphores, which
// read and write two globals. No adapter is needed.

import c.vulkan
import std.raw
import std.sys
import std.time

const FakeTimeline: u64 = 1
const FakeControl: u64 = 2
const Jumped: u64 = 0xFFFFFFFFFFFFFFFF
const FakeWays: int = 4

// The counters of semaphores FakeTimeline and FakeControl.
var FakeCounters: [2]raw.Atomic[u64] = [raw.Atomic[u64].New(0), raw.Atomic[u64].New(0)]
var FakeMade: raw.Atomic[u64] = raw.Atomic[u64].New(0)

FakeCreate(
    device: *vulkan.VkDeviceT,
    info: *vulkan.VkSemaphoreCreateInfo,
    host: *vulkan.VkAllocationCallbacks,
    out: **vulkan.VkSemaphoreT,
): vulkan.VkResult {
    unsafe "out is the caller's local" {
        raw.Write(out, HandleFrom[vulkan.VkSemaphoreT](FakeMade.Add(1) + 1))
    }
    return vulkan.VkSuccess
}

FakeDestroy(
    device: *vulkan.VkDeviceT,
    sem: *vulkan.VkSemaphoreT,
    host: *vulkan.VkAllocationCallbacks,
) {
    _ = FakeMade.Add(~u64(0))
}

FakeGet(
    device: *vulkan.VkDeviceT,
    sem: *vulkan.VkSemaphoreT,
    out: *u64,
): vulkan.VkResult {
    unsafe "out is the caller's local" {
        raw.Write(out, FakeCounters[Cast[int](HandleAddr(sem) - 1)].Load())
    }
    return vulkan.VkSuccess
}

FakeSignal(
    device: *vulkan.VkDeviceT,
    info: *vulkan.VkSemaphoreSignalInfo,
): vulkan.VkResult {
    unsafe "info is the caller's local" {
        FakeCounters[Cast[int](HandleAddr((*info).semaphore) - 1)].Store((*info).value)
    }
    return vulkan.VkSuccess
}

// Waits for any of the semaphores by looking again and again.
FakeWait(
    device: *vulkan.VkDeviceT,
    info: *vulkan.VkSemaphoreWaitInfo,
    timeout: u64,
): vulkan.VkResult {
    unsafe "info and what it points to outlive the call" {
        for _ in 0..200 {
            for i in 0..int((*info).semaphore_count) {
                sem := raw.Read(raw.Offset((*info).p_semaphores, i))
                want := raw.Read(raw.Offset((*info).p_values, i))
                if FakeCounters[Cast[int](HandleAddr(sem) - 1)].Load() >= want {
                    return vulkan.VkSuccess
                }
            }
            sys.SleepNanos(1_000_000)
        }
    }
    return vulkan.VkTimeout
}

FakeState(a: &Alloc, queued: u64): Error!VkDeviceState {
    FakeCounters[0].Store(0)
    FakeCounters[1].Store(0)
    FakeMade.Store(0)
    var st := EmptyDeviceState(a)
    st.queued_serial = queued
    st.dev_d.vk_create_semaphore = some(FakeCreate)
    st.dev_d.vk_destroy_semaphore = some(FakeDestroy)
    st.dev_d.vk_get_semaphore_counter_value = some(FakeGet)
    st.dev_d.vk_signal_semaphore = some(FakeSignal)
    st.dev_d.vk_wait_semaphores = some(FakeWait)
    StartWaiterThread(a, mut st) else e {
        FreeEmptyDeviceLists(a, st)
        fail e
    }
    return st
}

EndFake(a: &Alloc, st0: VkDeviceState) {
    var st := st0
    StopWaiterThread(a, mut st)
    FreeEmptyDeviceLists(a, st)
    Assert(FakeMade.Load() == 0)
}

// Asks in one of the ways whether work is done. Serial 1 is, and 2 is not.
AskFake(a: &Alloc, st: mut VkDeviceState, io: Io, way: int): Error!void {
    match way {
        0 { _ = try PollCompletedSerial(st) }
        1 { try WaitForSerial(st, io, 1) }
        2 { try WaitForSerial(st, io, 2) }
        _ { _ = try AcquireCmdSlot(a, st) }
    }
}

ExpectRemoved(a: &Alloc, st: mut VkDeviceState, io: Io, way: int) {
    AskFake(a, st, io, way) else e {
        match e {
            DeviceLost(reason) { Assert(reason == LossRemoved) }
            _ { Assert(false) }
        }
        return
    }
    Assert(false)
}

SetTimelineLater(io: Io, value: u64) {
    io.Sleep(time.Millis(5)) else {}
    FakeCounters[0].Store(value)
}

test "vk waiter: a wait ends with its serial, and a cancelled one can be repeated" (sys: &System) {
    a := sys.heap.Alloc()
    var st := try FakeState(a, 3)
    scope s := sys.io.Scope() {
        s.go SetTimelineLater(sys.io, 2)
        WaitForSerial(mut st, sys.io, 2) else {
            Assert(false)
        }
    }
    var canceled := false
    scope s := sys.io.Scope() {
        s.CancelAfter(time.Millis(5))
        WaitForSerial(mut st, sys.io, 3) else e {
            match e {
                Canceled { canceled = true }
                _ {}
            }
        }
    }
    Assert(canceled)
    scope s := sys.io.Scope() {
        s.go SetTimelineLater(sys.io, 3)
        WaitForSerial(mut st, sys.io, 3) else {
            Assert(false)
        }
    }
    EndFake(a, st)
}

test "vk waiter: a timeline past the last serial queued is a lost device, whoever asks" (sys: &System) {
    a := sys.heap.Alloc()
    for value in [u64(4), Jumped] {
        for first in 0..FakeWays {
            var st := try FakeState(a, 3)
            FakeCounters[0].Store(1)
            AskFake(a, mut st, sys.io, 1) else {
                Assert(false)
            }
            FakeCounters[0].Store(value)
            ExpectRemoved(a, mut st, sys.io, first)
            // A device that is gone stays gone, whatever it says next.
            FakeCounters[0].Store(3)
            for way in 0..FakeWays {
                ExpectRemoved(a, mut st, sys.io, way)
            }
            EndFake(a, st)
        }
    }
}

test "vk waiter: a timeline that jumps ends the wait that is under way" (sys: &System) {
    a := sys.heap.Alloc()
    var st := try FakeState(a, 3)
    FakeCounters[0].Store(1)
    scope s := sys.io.Scope() {
        s.go SetTimelineLater(sys.io, Jumped)
        ExpectRemoved(a, mut st, sys.io, 2)
    }
    EndFake(a, st)
}

test "vk waiter: its own timeline jumps, and the thread ends instead of spinning" (sys: &System) {
    a := sys.heap.Alloc()
    var st := try FakeState(a, 3)
    FakeCounters[1].Store(Jumped)
    var ended := false
    for _ in 0..2000 {
        unsafe "the waiter lives until EndFake" {
            ended = (*raw.FromAddr[VkWaiterShared](st.waiter_ptr)).lost.Load() != 0
        }
        if ended {
            break
        }
        sys.io.Sleep(time.Millis(5)) else break
    }
    Assert(ended)
    EndFake(a, st)
}
