// Why: whether one device sees what another wrote, whole and in time, depends
// on two drivers' memory and caches, so only real devices can show it.
//
// What: device tests of shared buffers: contents that arrive whole, two tasks
// that hand over without waiting for each other, ends and devices that close
// in every order, and a loss on either side.
//
// How: a content is one number in every word, and its number is the one
// Publish returned, so any mixture of two contents shows. The writer fills
// the target in several copies, and the reader keeps two submissions in
// flight, as a window does.

import std.core
import std.mem
import std.rt

const SharedTestBytes: int = 1024 * 1024
// How much of a content one copy fills.
const SharedTestPart: int = 64 * 1024
// How many submissions of the reader may be in flight.
const SharedLag: int = 3

SharedFeatures(): Features {
    var f := NoFeatures
    f.shared_buffers = true
    return f
}

HasSharedBuffers(f: &Features): bool {
    return f.shared_buffers
}

SharedTestUsage(): BufferUsage {
    var u := NoBufferUsage
    u.storage = true
    u.copy_src = true
    u.copy_dst = true
    return u
}

// The device that writes, its end and what it fills contents from.
linear view struct SharedPainter {
    dev: Device
    w: SharedWriter
    staging: Buffer
}

// Opens the device and the shared buffer. A painter may trace rays where a
// window does not, so it asks for them where the adapter has them.
OpenPainter(
    sys: &System,
    ad: &AdapterInfo,
): Error!(painter: SharedPainter, key: SharedKey) from sys.heap {
    var f := SharedFeatures()
    f.ray_query = ad.features.ray_query
    var dev := try OpenStrict(sys, sys.heap, ad.id, f)
    onerr dev.Abandon(sys.io)
    staging := try NewStorageBuffer(mut dev, SharedTestPart, "staging")
    onerr staging.Close(mut dev)
    (writer: w, key) := try dev.NewSharedBuffer(SharedTestBytes, SharedTestUsage(), "shared")
    return (painter: SharedPainter(dev, w, staging), key)
}

// Submits a content of the number n in every word, in several copies.
SharedPainter.Paint(mut self, n: u32): Error!void {
    words: [SharedTestPart / 4]u32 = [n; SharedTestPart / 4]
    try self.dev.WriteBuffer(&self.staging, 0, mem.SliceAsBytes(words[..]))
    i := try self.w.Target(mut self.dev)
    var enc := try self.dev.Encoder("content")
    onerr enc.Abandon()
    for k in 0..SharedTestBytes / SharedTestPart {
        enc.CopyBuffer(&self.staging, 0, self.w.Buffer(i), k * SharedTestPart, SharedTestPart)
    }
    try enc.Submit()
}

SharedPainter.Publish(mut self, sys: &System): Error!u64 {
    return try self.w.Publish(sys.io, mut self.dev)
}

SharedPainter.Close(self, sys: &System) {
    SharedPainter(dev: dev0, w, staging) := self
    var dev := dev0
    w.Close(mut dev)
    staging.Close(mut dev)
    AssertCleanLeaks(sys, dev)
}

// The device that reads, its end and where it copies contents to.
linear struct SharedViewer {
    dev: Device
    r: SharedReader
    copies: [SharedLag]Buffer
    // The number of the content in each, or 0.
    numbers: [SharedLag]u64
    at: int
}

OpenViewer(sys: &System, ad: &AdapterInfo, key: &SharedKey): Error!SharedViewer from sys.heap {
    var dev := try OpenStrict(sys, sys.heap, ad.id, SharedFeatures())
    onerr dev.Abandon(sys.io)
    c0 := try NewReadbackBuffer(mut dev, SharedTestBytes, "copy0")
    onerr c0.Close(mut dev)
    c1 := try NewReadbackBuffer(mut dev, SharedTestBytes, "copy1")
    onerr c1.Close(mut dev)
    c2 := try NewReadbackBuffer(mut dev, SharedTestBytes, "copy2")
    onerr c2.Close(mut dev)
    r := try dev.OpenSharedBuffer(key, "shared")
    return SharedViewer(dev, r, copies: [c0, c1, c2], numbers: [0; SharedLag], at: 0)
}

// Copies the newest content and returns its number, or 0 before the first.
// First looks at what the oldest of the submissions in flight copied.
SharedViewer.View(mut self, sys: &System): Error!u64 {
    try self.CheckCopy(sys, self.at)
    c := (try self.r.Latest(mut self.dev)) else return 0
    var enc := try self.dev.Encoder("view")
    onerr enc.Abandon()
    enc.CopyBuffer(self.r.Buffer(c.index), 0, &self.copies[self.at], 0, SharedTestBytes)
    try enc.Submit()
    self.numbers[self.at] = c.number
    self.at = (self.at + 1) % SharedLag
    return c.number
}

// Waits for copy k: every word of it has to be the number of its content.
SharedViewer.CheckCopy(mut self, sys: &System, k: int): Error!void {
    n := self.numbers[k]
    if n == 0 {
        return
    }
    m := try self.dev.MapRead(sys.io, &self.copies[k], 0, SharedTestBytes)
    defer m.Unmap()
    bytes := m.Bytes()
    if u64(ReadU32Le(bytes, 0)) != n || !core.BytesEqual(bytes, 0, bytes[4..]) {
        Panic("a torn content")
    }
    self.numbers[k] = 0
}

SharedViewer.CheckAll(mut self, sys: &System): Error!void {
    for k in 0..SharedLag {
        try self.CheckCopy(sys, k)
    }
}

// Views with nothing in flight, so the newest content is taken.
SharedViewer.Follow(mut self, sys: &System): Error!u64 {
    try self.CheckAll(sys)
    return try self.View(sys)
}

SharedViewer.Close(self, sys: &System) {
    SharedViewer(dev: dev0, r, copies, ..) := self
    var dev := dev0
    r.Close(mut dev)
    [c0, c1, c2] := copies
    c0.Close(mut dev)
    c1.Close(mut dev)
    c2.Close(mut dev)
    AssertCleanLeaks(sys, dev)
}

test "device shared: what one device publishes another reads" (sys: &System) {
    adapters := AdaptersWith(sys, HasSharedBuffers)
    for ai in 0..adapters.Len() {
        (painter: p0, key) := try OpenPainter(sys, &adapters[ai])
        var p := p0
        defer p.Close(sys)
        defer key.Close()
        var v := try OpenViewer(sys, &adapters[ai], &key)
        defer v.Close(sys)
        Assert(try v.View(sys) == 0)
        for n in 1..20 {
            try p.Paint(Cast[u32](n))
            Assert(try p.Publish(sys) == Cast[u64](n))
            Assert(try v.Follow(sys) == Cast[u64](n))
        }
        try v.CheckAll(sys)
    }
}

// Paints count contents with a device of its own.
PaintMany(
    heap: &Heap,
    io: Io,
    ad: &AdapterInfo,
    keys: &Chan[SharedKey],
    count: int,
): Error!void {
    var a := try Arena.New(heap)
    defer a.Free()
    own := core.NewSystem(rt.Args(), io, &a, heap, rt.Proc())
    sys := &own
    (painter: p0, key) := try OpenPainter(sys, ad)
    var p := p0
    defer p.Close(sys)
    keys.Send(sys.io, key) else {
        key.Close()
        return
    }
    for n in 1..count + 1 {
        try p.Paint(Cast[u32](n))
        Assert(try p.Publish(sys) == Cast[u64](n))
    }
}

ViewMany(
    heap: &Heap,
    io: Io,
    ad: &AdapterInfo,
    keys: &Chan[SharedKey],
    count: int,
): Error!void {
    var a := try Arena.New(heap)
    defer a.Free()
    own := core.NewSystem(rt.Args(), io, &a, heap, rt.Proc())
    sys := &own
    key := keys.Recv(sys.io) else return
    defer key.Close()
    var v := try OpenViewer(sys, ad, &key)
    defer v.Close(sys)
    var last: u64 = 0
    var contents := 0
    for last < Cast[u64](count) {
        n := try v.View(sys)
        Assert(n >= last)
        contents += if n > last { 1 } else { 0 }
        last = n
    }
    try v.CheckAll(sys)
    _ = sys.Print("{c} of {n} contents viewed\n", (c: contents, n: count)) else {}
}

test "device shared: two tasks, neither waits, and no content is torn" (sys: &System) {
    adapters := AdaptersWith(sys, HasSharedBuffers)
    for ai in 0..adapters.Len() {
        keys := try Chan[SharedKey].New(sys.heap.Alloc(), 1)
        defer keys.FreeEach(sys.heap.Alloc(), fn(k: SharedKey) { k.Close() })
        try scope s := sys.io.ScopeOf[Error]() {
            s.go PaintMany(sys.heap, sys.io, &adapters[ai], &keys, 2000)
            s.go ViewMany(sys.heap, sys.io, &adapters[ai], &keys, 2000)
        }
    }
}

test "device shared: a publish that is cancelled can be repeated" (sys: &System) {
    adapters := AdaptersWith(sys, HasSharedBuffers)
    for ai in 0..adapters.Len() {
        (painter: p0, key) := try OpenPainter(sys, &adapters[ai])
        var p := p0
        defer p.Close(sys)
        defer key.Close()
        var v := try OpenViewer(sys, &adapters[ai], &key)
        defer v.Close(sys)
        var cancelled := 0
        for n in 1..10 {
            try p.Paint(Cast[u32](n))
            var done: u64 = 0
            scope s := sys.io.Scope() {
                s.Cancel()
                done = p.Publish(sys) else e {
                    match e {
                        Canceled {}
                        _ { Assert(false) }
                    }
                    0
                }
            }
            if done == 0 {
                cancelled += 1
                Assert(try v.Follow(sys) == Cast[u64](n) - 1)
                Assert(try p.Publish(sys) == Cast[u64](n))
            }
            Assert(try v.Follow(sys) == Cast[u64](n))
        }
        try v.CheckAll(sys)
        _ = sys.Print("{n} of 9 were cancelled\n", (n: cancelled)) else {}
    }
}

// Views content n and checks it.
Look(sys: &System, v: mut SharedViewer, n: u64): Error!void {
    Assert(try v.Follow(sys) == n)
    try v.CheckAll(sys)
}

Held(dev: &Device): int {
    m := dev.Memory()
    return m.local.used + m.shared.used
}

test "device shared: the ends and their devices go in every order" (sys: &System) {
    adapters := AdaptersWith(sys, HasSharedBuffers)
    for ai in 0..adapters.Len() {
        for order in 0..6 {
            (painter: p0, key) := try OpenPainter(sys, &adapters[ai])
            onerr key.Close()
            var p := p0
            onerr p.Close(sys)
            for n in 1..order + 2 {
                try p.Paint(Cast[u32](n))
                _ = try p.Publish(sys)
            }
            last := Cast[u64](order) + 1
            var v := try OpenViewer(sys, &adapters[ai], &key)
            onerr v.Close(sys)
            before := Held(&v.dev)
            Assert(before < 4 * SharedTestBytes && Held(&p.dev) >= 3 * SharedTestBytes)
            match order {
                0 {
                    p.Close(sys)
                    Assert(Held(&v.dev) >= before + 3 * SharedTestBytes)
                    key.Close()
                    try Look(sys, mut v, last)
                    v.Close(sys)
                }
                1 {
                    p.Close(sys)
                    try Look(sys, mut v, last)
                    v.Close(sys)
                    key.Close()
                }
                2 {
                    key.Close()
                    p.Close(sys)
                    try Look(sys, mut v, last)
                    v.Close(sys)
                }
                3 {
                    key.Close()
                    try Look(sys, mut v, last)
                    v.Close(sys)
                    p.Close(sys)
                }
                4 {
                    try Look(sys, mut v, last)
                    v.Close(sys)
                    p.Close(sys)
                    key.Close()
                }
                _ {
                    try Look(sys, mut v, last)
                    v.Close(sys)
                    key.Close()
                    p.Close(sys)
                }
            }
        }
    }
}

test "device shared: either device is lost, and the other goes on" (sys: &System) {
    adapters := AdaptersWith(sys, HasSharedBuffers)
    for ai in 0..adapters.Len() {
        (painter: p0, key) := try OpenPainter(sys, &adapters[ai])
        defer key.Close()
        var p := p0
        onerr p.Close(sys)
        var n: u32 = 0
        for point in [LossPoint.Submit, LossPoint.Completion] {
            var v := try OpenViewer(sys, &adapters[ai], &key)
            defer v.Close(sys)
            for _ in 0..2 {
                n += 1
                try p.Paint(n)
                _ = try p.Publish(sys)
                Assert(try v.Follow(sys) == u64(n))
            }
            try v.dev.LoseAt(point)
            var lost := false
            for _ in 0..SharedLag + 1 {
                _ = v.View(sys) else e {
                    Assert(IsDeviceLost(e))
                    lost = true
                    0
                }
            }
            Assert(lost)
        }
        // A new reader finds what the lost ones had.
        var v := try OpenViewer(sys, &adapters[ai], &key)
        defer v.Close(sys)
        Assert(try v.Follow(sys) == u64(n))
        try p.Paint(n + 1)
        try p.dev.LoseAt(LossPoint.Completion)
        var failed := false
        _ = p.Publish(sys) else e {
            Assert(IsDeviceLost(e))
            failed = true
            0
        }
        Assert(failed)
        p.Close(sys)
        Assert(try v.Follow(sys) == u64(n))
        try v.CheckAll(sys)
    }
}
