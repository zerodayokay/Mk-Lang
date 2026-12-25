// Why: which end of a shared buffer may touch which buffer, and what is left
// when an end or its device goes first, are rules of the library that no
// driver checks.
//
// What: tests on the stub: contents in order and out of step, every refusal,
// ends and devices that go in every order, a reader lost and opened again, and
// which device counts the memory.
//
// How: the stub's GPU finishes nothing before a WaitIdle, so a reader whose
// GPU lags is a submission that nobody waited for.

const SharedStubBytes: int = 4096

OpenSharedStub(heap: &Heap): Error!Device from heap {
    var o := DefaultDeviceOptions
    o.features = SharedFeatures()
    // LoseAt needs it.
    o.debug = DebugMode.Validate
    return try OpenStub(heap, o)
}

// Fills nothing: the stub has no contents, only their numbers.
PublishStub(sys: &System, dev: mut Device, w: mut SharedWriter): Error!u64 {
    i := try w.Target(dev)
    var enc := try dev.Encoder("content")
    onerr enc.Abandon()
    enc.ClearBuffer(w.Buffer(i), 0, 256)
    try enc.Submit()
    return try w.Publish(sys.io, dev)
}

UseShared(dev: mut Device, b: &Buffer, rb: &Buffer): Error!void {
    var enc := try dev.Encoder("use")
    onerr enc.Abandon()
    enc.CopyBuffer(b, 0, rb, 0, 256)
    try enc.Submit()
}

ExpectRefused(dev: mut Device, b: &Buffer, rb: &Buffer) {
    enc_ok := dev.Encoder("refused") else {
        Assert(false)
        return
    }
    var enc := enc_ok
    enc.CopyBuffer(b, 0, rb, 0, 256)
    ExpectSubmitMisuse(enc, Misuse.NotHeld)
}

// Whether the device may write to b through the queue now.
WriteHeld(dev: mut Device, b: &Buffer): bool {
    bytes: [4]u8 = [1, 2, 3, 4]
    dev.WriteBuffer(b, 0, &bytes) else e {
        CheckInvalid(e, Misuse.NotHeld)
        return false
    }
    return true
}

ExpectPublishRefused(sys: &System, dev: mut Device, w: mut SharedWriter, want: Misuse) {
    _ = w.Publish(sys.io, dev) else e {
        CheckInvalid(e, want)
        return
    }
    Assert(false)
}

ExpectLatestRefused(dev: mut Device, r: mut SharedReader, want: Misuse) {
    _ = r.Latest(dev) else e {
        CheckInvalid(e, want)
        return
    }
    Assert(false)
}

test "shared: each end uses only the buffer it holds" (sys: &System) {
    var a := try OpenSharedStub(sys.heap)
    defer Assert(a.Close(sys.io).native == 0)
    var b := try OpenSharedStub(sys.heap)
    defer Assert(b.Close(sys.io).native == 0)
    arb := try NewStorageBuffer(mut a, 256, "rb")
    defer arb.Close(mut a)
    brb := try NewStorageBuffer(mut b, 256, "rb")
    defer brb.Close(mut b)
    (writer: w0, key) := try a.NewSharedBuffer(SharedStubBytes, SharedTestUsage(), "s")
    var w := w0
    defer w.Close(mut a)
    defer key.Close()
    var r := try b.OpenSharedBuffer(&key, "s")
    defer r.Close(mut b)

    for i in 0..SharedTurns {
        ExpectRefused(mut a, w.Buffer(i), &arb)
        ExpectRefused(mut b, r.Buffer(i), &brb)
    }
    Assert((try r.Latest(mut b)).IsNone())
    ExpectPublishRefused(sys, mut a, mut w, Misuse.BadUsage)
    i := try w.Target(mut a)
    // It stays the same until Publish.
    Assert(try w.Target(mut a) == i)
    for k in 0..SharedTurns {
        if k == i {
            try UseShared(mut a, w.Buffer(k), &arb)
            Assert(WriteHeld(mut a, w.Buffer(k)))
        } else {
            ExpectRefused(mut a, w.Buffer(k), &arb)
            Assert(!WriteHeld(mut a, w.Buffer(k)))
        }
    }
    Assert(try w.Publish(sys.io, mut a) == 1)
    ExpectRefused(mut a, w.Buffer(i), &arb)
    ExpectRefused(mut b, r.Buffer(i), &brb)
    c := (try r.Latest(mut b)).Must()
    Assert(c.index == i && c.number == 1)
    for k in 0..SharedTurns {
        if k == i {
            try UseShared(mut b, r.Buffer(k), &brb)
        } else {
            ExpectRefused(mut b, r.Buffer(k), &brb)
        }
    }
}

test "shared: a reader behind skips to the newest, and holds up no writer" (sys: &System) {
    var a := try OpenSharedStub(sys.heap)
    defer Assert(a.Close(sys.io).native == 0)
    var b := try OpenSharedStub(sys.heap)
    defer Assert(b.Close(sys.io).native == 0)
    rb := try NewStorageBuffer(mut b, 256, "rb")
    defer rb.Close(mut b)
    (writer: w0, key) := try a.NewSharedBuffer(SharedStubBytes, SharedTestUsage(), "s")
    var w := w0
    defer w.Close(mut a)
    defer key.Close()
    var r := try b.OpenSharedBuffer(&key, "s")
    defer r.Close(mut b)

    for n in 1..10 {
        Assert(try PublishStub(sys, mut a, mut w) == Cast[u64](n))
    }
    c9 := (try r.Latest(mut b)).Must()
    Assert(c9.number == 9)
    try UseShared(mut b, r.Buffer(c9.index), &rb)
    _ = try PublishStub(sys, mut a, mut w)
    c10 := (try r.Latest(mut b)).Must()
    Assert(c10.number == 10 && c10.index != c9.index)
    try UseShared(mut b, r.Buffer(c10.index), &rb)
    // The GPU has not finished with 9, so the reader stays at 10, and the
    // writer goes on with the one buffer left.
    for _ in 0..5 {
        _ = try PublishStub(sys, mut a, mut w)
        i := try w.Target(mut a)
        Assert(i != c9.index && i != c10.index)
        _ = try w.Publish(sys.io, mut a)
        stay := (try r.Latest(mut b)).Must()
        Assert(stay.number == 10 && stay.index == c10.index)
    }
    try b.WaitIdle(sys.io)
    Assert((try r.Latest(mut b)).Must().number == 20)
    // Without a use in between, the one before goes back at once.
    _ = try PublishStub(sys, mut a, mut w)
    Assert((try r.Latest(mut b)).Must().number == 21)
    _ = try PublishStub(sys, mut a, mut w)
    Assert((try r.Latest(mut b)).Must().number == 22)
}

// The error of a NewSharedBuffer that has to fail.
ShareError(dev: mut Device, size: int, u: BufferUsage): Error {
    (writer, key) := dev.NewSharedBuffer(size, u, "bad") else e return e
    writer.Close(dev)
    key.Close()
    return Unsupported
}

// The error of an OpenSharedBuffer that has to fail.
OpenError(dev: mut Device, key: &SharedKey): Error {
    r := dev.OpenSharedBuffer(key, "bad") else e return e
    r.Close(dev)
    return Unsupported
}

ExpectShareRefused(dev: mut Device, size: int, u: BufferUsage, want: Misuse) {
    CheckInvalid(ShareError(dev, size, u), want)
}

ExpectOpenRefused(dev: mut Device, key: &SharedKey, want: Misuse) {
    CheckInvalid(OpenError(dev, key), want)
}

IsMissingShared(e: Error): bool {
    return match e {
        Missing(feature) { feature == Feature.SharedBuffers }
        _ { false }
    }
}

test "shared: refusals of size, usage, feature, adapter, second reader and device" (sys: &System) {
    var a := try OpenSharedStub(sys.heap)
    defer Assert(a.Close(sys.io).native == 0)
    var b := try OpenSharedStub(sys.heap)
    defer Assert(b.Close(sys.io).native == 0)
    var plain := try OpenStub(sys.heap, DefaultDeviceOptions)
    defer Assert(plain.Close(sys.io).native == 0)

    good := SharedTestUsage()
    ExpectShareRefused(mut a, 0, good, Misuse.LimitExceeded)
    ExpectShareRefused(mut a, a.Limits().max_buffer_size + 1, good, Misuse.LimitExceeded)
    ExpectShareRefused(mut a, 64, NoBufferUsage, Misuse.BadUsage)
    for n in 0..4 {
        var u := good
        match n {
            0 { u.map_read = true }
            1 { u.map_write = true }
            2 { u.accel_input = true }
            _ { u.accel_scratch = true }
        }
        ExpectShareRefused(mut a, 64, u, Misuse.BadUsage)
    }

    (writer: w0, key: key0) := try a.NewSharedBuffer(SharedStubBytes, good, "s")
    var w := w0
    defer w.Close(mut a)
    var key := key0
    defer key.Close()
    Assert(IsMissingShared(ShareError(mut plain, 64, good)))
    Assert(IsMissingShared(OpenError(mut plain, &key)))

    key.identity[31] ^= 1
    ExpectOpenRefused(mut b, &key, Misuse.AdapterMismatch)
    key.identity[31] ^= 1
    key.backend = Backend.D3d12
    ExpectOpenRefused(mut b, &key, Misuse.AdapterMismatch)
    key.backend = b.Backend()
    var r := try b.OpenSharedBuffer(&key, "s")
    defer r.Close(mut b)
    ExpectOpenRefused(mut b, &key, Misuse.ReaderOpen)
    ExpectOpenRefused(mut a, &key, Misuse.ReaderOpen)

    // Each end with the device of the other.
    _ = try w.Target(mut a)
    ExpectPublishRefused(sys, mut b, mut w, Misuse.StaleHandle)
    ExpectLatestRefused(mut a, mut r, Misuse.StaleHandle)
    got := w.Target(mut b) else e {
        Assert(e.misuse == Misuse.StaleHandle)
        -1
    }
    Assert(got == -1)
}

EndWriter(sys: &System, dev: Device, w: SharedWriter) {
    var a := dev
    w.Close(mut a)
    a.WaitIdle(sys.io) else {
        Assert(false)
    }
    Assert(a.Memory().local.used == 0)
    Assert(a.Close(sys.io).native == 0)
}

EndReader(sys: &System, dev: Device, r: SharedReader, counted: int) {
    var b := dev
    Assert(b.Memory().local.used == counted)
    r.Close(mut b)
    b.WaitIdle(sys.io) else {
        Assert(false)
    }
    Assert(b.Memory().local.used == 0)
    Assert(b.Close(sys.io).native == 0)
}

test "shared: the ends and their devices go in every order, and one counts the memory" (sys: &System) {
    for order in 0..6 {
        var a := try OpenSharedStub(sys.heap)
        onerr a.Abandon(sys.io)
        var b := try OpenSharedStub(sys.heap)
        onerr b.Abandon(sys.io)
        (writer: w, key) := try a.NewSharedBuffer(SharedStubBytes, SharedTestUsage(), "s")
        onerr w.Close(mut a)
        onerr key.Close()
        r := try b.OpenSharedBuffer(&key, "s")
        onerr r.Close(mut b)
        all := 3 * SharedStubBytes
        Assert(a.Memory().local.used == all && b.Memory().local.used == 0)
        match order {
            0 {
                EndWriter(sys, a, w)
                key.Close()
                EndReader(sys, b, r, all)
            }
            1 {
                EndWriter(sys, a, w)
                EndReader(sys, b, r, all)
                key.Close()
            }
            2 {
                key.Close()
                EndWriter(sys, a, w)
                EndReader(sys, b, r, all)
            }
            3 {
                key.Close()
                EndReader(sys, b, r, 0)
                EndWriter(sys, a, w)
            }
            4 {
                EndReader(sys, b, r, 0)
                EndWriter(sys, a, w)
                key.Close()
            }
            _ {
                EndReader(sys, b, r, 0)
                key.Close()
                EndWriter(sys, a, w)
            }
        }
    }
}

test "shared: what was published outlives the writer" (sys: &System) {
    var a := try OpenSharedStub(sys.heap)
    onerr a.Abandon(sys.io)
    var b := try OpenSharedStub(sys.heap)
    defer Assert(b.Close(sys.io).native == 0)
    (writer: w0, key) := try a.NewSharedBuffer(SharedStubBytes, SharedTestUsage(), "s")
    defer key.Close()
    var w := w0
    onerr w.Close(mut a)
    try {
        _ = PublishStub(sys, mut a, mut w)
        _ = PublishStub(sys, mut a, mut w)
        // A target never published does no harm.
        _ = w.Target(mut a)
    }
    EndWriter(sys, a, w)
    for _ in 0..2 {
        var r := try b.OpenSharedBuffer(&key, "s")
        onerr r.Close(mut b)
        Assert((try r.Latest(mut b)).Must().number == 2)
        Assert((try r.Latest(mut b)).Must().number == 2)
        r.Close(mut b)
    }
}

test "shared: a lost reader gives its buffers back, and a new one goes on" (sys: &System) {
    var a := try OpenSharedStub(sys.heap)
    defer Assert(a.Close(sys.io).native == 0)
    (writer: w0, key) := try a.NewSharedBuffer(SharedStubBytes, SharedTestUsage(), "s")
    var w := w0
    defer w.Close(mut a)
    defer key.Close()
    for round in 0..4 {
        var b := try OpenSharedStub(sys.heap)
        onerr b.Abandon(sys.io)
        rb := try NewStorageBuffer(mut b, 256, "rb")
        onerr rb.Close(mut b)
        var r := try b.OpenSharedBuffer(&key, "s")
        onerr r.Close(mut b)
        var number: u64 = 0
        var index := 0
        for _ in 0..2 {
            number = try PublishStub(sys, mut a, mut w)
            held := (try r.Latest(mut b)).Must()
            Assert(held.number == number)
            index = held.index
            try UseShared(mut b, r.Buffer(index), &rb)
        }
        lose := round < 2
        if lose {
            try b.LoseAt(LossPoint.Submit)
            // The loss shows here or at the next call.
            UseShared(mut b, r.Buffer(index), &rb) else {}
            Assert(WaitIdleLost(mut b, sys.io))
            _ = r.Latest(mut b) else e {
                Assert(IsDeviceLost(e))
                none
            }
        }
        r.Close(mut b)
        // The GPU of a device that lives may still read.
        if !lose {
            ExpectOpenRefused(mut b, &key, Misuse.ReaderOpen)
            try b.WaitIdle(sys.io)
        }
        rb.Close(mut b)
        var c := try OpenSharedStub(sys.heap)
        onerr c.Abandon(sys.io)
        var again := try c.OpenSharedBuffer(&key, "s")
        onerr again.Close(mut c)
        Assert((try again.Latest(mut c)).Must().number == number)
        again.Close(mut c)
        Assert(c.Close(sys.io).native == 0)
        _ = b.Close(sys.io)
    }
}

test "shared: a writer lost while it publishes leaves the content before" (sys: &System) {
    var a := try OpenSharedStub(sys.heap)
    onerr a.Abandon(sys.io)
    var b := try OpenSharedStub(sys.heap)
    defer Assert(b.Close(sys.io).native == 0)
    (writer: w0, key) := try a.NewSharedBuffer(SharedStubBytes, SharedTestUsage(), "s")
    defer key.Close()
    var w := w0
    onerr w.Close(mut a)
    var r := try b.OpenSharedBuffer(&key, "s")
    defer r.Close(mut b)
    _ = try PublishStub(sys, mut a, mut w)
    try a.LoseAt(LossPoint.Completion)
    var lost := 0
    for _ in 0..2 {
        _ = PublishStub(sys, mut a, mut w) else e {
            Assert(IsDeviceLost(e))
            lost += 1
            0
        }
    }
    Assert(lost == 2)
    w.Close(mut a)
    _ = a.Close(sys.io)
    Assert((try r.Latest(mut b)).Must().number == 1)
}
