// Why: a program that never waits, such as one that only presents, must not
// hold more memory with every frame, and how much heap a device takes should
// depend on the program and not on how fast the adapter is.
//
// What: what a submission leaves behind on the stub, which finishes nothing
// by itself, and on every adapter: the recorded commands, and objects closed
// while the GPU used them.
//
// How: submits without a wait and counts stream chunks and native objects.
// The lists of one backend are tested beside that backend.

import std.time

// Submits rounds clears of b without waiting for any of them.
ClearWithoutWait(dev: mut Device, b: &Buffer, rounds: int): Error!void {
    for _ in 0..rounds {
        try SubmitClear(dev, b)
    }
}

// Starts recording and drops it, the way a program that never waits comes by.
Poll(dev: mut Device): Error!void {
    enc := try dev.Encoder("poll")
    enc.Abandon()
}

test "the commands of a submission are given back when it is submitted" (sys: &System) {
    var dev := try OpenStub(sys.heap, DefaultDeviceOptions)
    defer {
        Assert(dev.Close(sys.io).native == 0)
    }
    b := try NewStorageBuffer(mut dev, 256, "cleared")
    defer b.Close(mut dev)
    try ClearWithoutWait(mut dev, &b, 1)
    after_one := dev.state.Ref().chunk_pool.chunks.Len()
    try ClearWithoutWait(mut dev, &b, 100)
    Assert(dev.state.Ref().chunk_pool.chunks.Len() == after_one)
}

test "an object closed in use goes when its work is done, without a wait" (sys: &System) {
    var dev := try OpenStub(sys.heap, DefaultDeviceOptions)
    defer {
        Assert(dev.Close(sys.io).native == 0)
    }
    before := LiveNative(&dev)
    b := try NewStorageBuffer(mut dev, 256, "closed")
    ClearWithoutWait(mut dev, &b, 1) else {
        Assert(false)
    }
    b.Close(mut dev)
    try Poll(mut dev)
    Assert(LiveNative(&dev) == before + 1)
    done := dev.state.Ref().serials.LastSubmitted()
    match mut dev.state.Mut().native {
        .Stub(s) { s.completed_serial = done }
        .Dx(..) | .Vk(..) {}
    }
    try Poll(mut dev)
    Assert(LiveNative(&dev) == before)
}

test "device inflight: closed buffers go while the program submits, without a wait" (sys: &System) {
    kind := match SelectedKind(sys) {
        some(k) { k }
        none { return }
    }
    var dev := try OpenDeviceForKind(sys.heap, sys.io, kind, DebugMode.Strict)
    defer AssertCleanLeaks(sys, dev)
    for _ in 0..8 {
        b := try NewStorageBuffer(mut dev, 256, "closed")
        ClearWithoutWait(mut dev, &b, 1) else {
            Assert(false)
        }
        b.Close(mut dev)
    }
    start := time.Now(sys.io)
    for dev.state.Ref().deferred.Len() > 0 {
        Assert(time.Now(sys.io).Since(start).Nanos() < time.Seconds(20).Nanos())
        try Poll(mut dev)
    }
}
