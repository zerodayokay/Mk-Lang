// Why: a peer chooses the offsets of every STREAM and CRYPTO frame, so the
// out-of-order reassembly buffer must stay within a fixed multiple of the
// bytes it actually holds however the peer repeats, overlaps, bridges or
// drains its ranges, and a range it already holds must cost no allocation.
//
// What: tests that drive StreamRecv.OnStream and CryptoStreams.OnCrypto under
// mem.Limit and mem.Failing with duplicate, contained, sliding, superset,
// alternating, bridging and drain-cycle range patterns, check the bytes read
// back, and sweep every allocation failure for a clean OutOfMemory with no
// leak and a correct result once the failed frame is resent; and a sweep of
// ByteRing growths, wrapped or not and of one or several reallocations, for a
// ring left unchanged by a growth that fails.
//
// How: the gap at offset 0 stays open while a pattern runs, so every byte sits
// in the out-of-order buffer; the gap is then filled and the whole stream read
// back against TRbPat.

import std.mem

// The byte the peer sends at stream offset off.
TRbPat(off: u64): u8 {
    return Cast[u8]((off * 31 + 7) % 251)
}

// Range (offset, length) the peer sends in round i of pattern p; the gap at
// offset 0 is never covered.
TRbRange(p: int, i: int): (off: u64, len: int) {
    if p == 0 {
        // Exact duplicate.
        return (off: 1, len: 1000)
    }
    if p == 1 {
        // Contained in the first range.
        if i == 0 {
            return (off: 1, len: 1000)
        }
        return (off: Cast[u64](1 + (i * 37) % 900), len: 100)
    }
    if p == 2 {
        // Sliding overlap: each round extends the segment by one byte.
        return (off: Cast[u64](1 + i), len: 1000)
    }
    if p == 3 {
        // Growing superset down to offset 1, then contained once it reaches
        // its widest.
        k := i % 600
        return (off: Cast[u64](600 - k), len: 2 * k + 10)
    }
    if p == 4 {
        // Alternating overlapping ranges that extend a little each time.
        if i % 2 == 0 {
            return (off: 1, len: 1000)
        }
        return (off: 500, len: 1000 + i % 100)
    }
    // Bridging: thirty disjoint ranges, then ranges joining neighbours.
    k := i % 30
    if i < 30 {
        return (off: Cast[u64](1 + 100 * k), len: 10)
    }
    return (off: Cast[u64](1 + 100 * k), len: 110)
}

// Feeds one range of TRbPat bytes to a StreamRecv.
TRbStream(r: mut StreamRecv, a: &Alloc, cf: mut ConnFlow, off: u64, n: int): Error!void {
    var tmp: [2048]u8 = [0; 2048]
    for j in 0..n {
        tmp[j] = TRbPat(off + Cast[u64](j))
    }
    try r.OnStream(a, cf, off, tmp[0..n], false)
}

// Feeds one range of TRbPat bytes to a CRYPTO level.
TRbCrypto(cs: mut CryptoStreams, a: &Alloc, level: Space, off: u64, n: int): Error!void {
    var tmp: [2048]u8 = [0; 2048]
    for j in 0..n {
        tmp[j] = TRbPat(off + Cast[u64](j))
    }
    try cs.OnCrypto(a, level, off, tmp[0..n])
}

// Reads every buffered byte of r and checks it against TRbPat from at.
// Returns the number of bytes read, or -1 on a mismatch.
TRbDrainStream(r: mut StreamRecv, at: u64): Error!int {
    var buf: [4096]u8 = [0; 4096]
    var total := 0
    for n := try r.Read(mut buf) {
        if n == 0 {
            break
        }
        for j in 0..n {
            if buf[j] != TRbPat(at + Cast[u64](total + j)) {
                return -1
            }
        }
        total += n
    }
    return total
}

// Reads every buffered CRYPTO byte at level and checks it against TRbPat.
TRbDrainCrypto(cs: mut CryptoStreams, level: Space, at: u64): int {
    var buf: [4096]u8 = [0; 4096]
    var total := 0
    for {
        n := cs.Read(level, mut buf)
        if n == 0 {
            break
        }
        for j in 0..n {
            if buf[j] != TRbPat(at + Cast[u64](total + j)) {
                return -1
            }
        }
        total += n
    }
    return total
}

// The largest end offset pattern p reaches in rounds 0..rounds.
TRbMaxEnd(p: int, rounds: int): u64 {
    var m: u64 = 0
    for i in 0..rounds {
        r := TRbRange(p, i)
        e := r.off + Cast[u64](r.len)
        if e > m {
            m = e
        }
    }
    return m
}

test "stream reassembly stays within a 64 KiB budget under repeated, overlapping and bridging ranges" (sys: &System) {
    for p in 0..6 {
        lim := mem.Limit.New(sys.heap.Alloc(), 65_536)
        a := lim.Alloc()
        var cf := ConnFlow.New(1 << 20, 0)
        var r := StreamRecv.New(a, 1 << 20, true)
        defer r.Free(a)
        rounds := 3000
        var at_600 := 0
        for i in 0..rounds {
            rg := TRbRange(p, i)
            try TRbStream(mut r, a, mut cf, rg.off, rg.len)
            Assert(r.ooo.buf.Len() <= 2 * r.ooo.Live())
            if i == 600 {
                at_600 = lim.Bytes()
            }
        }
        // Every pattern but the sliding one stops growing by round 600.
        if p != 2 {
            Assert(lim.Bytes() == at_600)
        }
        try TRbStream(mut r, a, mut cf, 0, 1)
        Assert((try TRbDrainStream(mut r, 0)) == Cast[int](TRbMaxEnd(p, rounds)))
    }
}

test "CRYPTO reassembly stays within a 64 KiB budget under repeated, overlapping and bridging ranges" (sys: &System) {
    for p in 0..6 {
        lim := mem.Limit.New(sys.heap.Alloc(), 65_536)
        a := lim.Alloc()
        var cs := CryptoStreams.New(a)
        defer cs.Free(a)
        rounds := 3000
        var at_600 := 0
        for i in 0..rounds {
            rg := TRbRange(p, i)
            try TRbCrypto(mut cs, a, Space.Handshake, rg.off, rg.len)
            ooo := &cs.levels[SpaceIndex(Space.Handshake)].rx_ooo
            Assert(ooo.buf.Len() <= 2 * ooo.Live())
            if i == 600 {
                at_600 = lim.Bytes()
            }
        }
        if p != 2 {
            Assert(lim.Bytes() == at_600)
        }
        try TRbCrypto(mut cs, a, Space.Handshake, 0, 1)
        Assert(TRbDrainCrypto(mut cs, Space.Handshake, 0) == Cast[int](TRbMaxEnd(p, rounds)))
    }
}

test "a stream range the reassembly buffer already holds allocates nothing" (sys: &System) {
    f := mem.Failing.New(sys.heap.Alloc(), -1)
    a := f.Alloc()
    var cf := ConnFlow.New(1 << 20, 0)
    var r := StreamRecv.New(a, 1 << 20, true)
    defer r.Free(a)
    try TRbStream(mut r, a, mut cf, 1, 1000)
    try TRbStream(mut r, a, mut cf, 2000, 500)
    before := f.Requests()
    for i in 0..2000 {
        // Exact duplicates, prefixes, suffixes and interior slices of both ranges.
        k := Cast[u64](i % 400)
        try TRbStream(mut r, a, mut cf, 1, 1000)
        try TRbStream(mut r, a, mut cf, 1 + k, 600)
        try TRbStream(mut r, a, mut cf, 2000 + k / 4, 400)
        try TRbStream(mut r, a, mut cf, 2499, 1)
    }
    Assert(f.Requests() == before)
}

test "a CRYPTO range the reassembly buffer already holds allocates nothing" (sys: &System) {
    f := mem.Failing.New(sys.heap.Alloc(), -1)
    a := f.Alloc()
    var cs := CryptoStreams.New(a)
    defer cs.Free(a)
    try TRbCrypto(mut cs, a, Space.Initial, 1, 1000)
    try TRbCrypto(mut cs, a, Space.Initial, 2000, 500)
    before := f.Requests()
    for i in 0..2000 {
        k := Cast[u64](i % 400)
        try TRbCrypto(mut cs, a, Space.Initial, 1, 1000)
        try TRbCrypto(mut cs, a, Space.Initial, 1 + k, 600)
        try TRbCrypto(mut cs, a, Space.Initial, 2000 + k / 4, 400)
        try TRbCrypto(mut cs, a, Space.Initial, 2499, 1)
    }
    Assert(f.Requests() == before)
}

test "draining in-order stream data past a held far segment frees the drained bytes" (sys: &System) {
    lim := mem.Limit.New(sys.heap.Alloc(), 32_768)
    a := lim.Alloc()
    var cf := ConnFlow.New(1 << 20, 0)
    var r := StreamRecv.New(a, 1 << 20, true)
    defer r.Free(a)
    // A far segment keeps the out-of-order buffer non-empty throughout.
    try TRbStream(mut r, a, mut cf, 500_000, 10)
    var base: u64 = 0
    for _ in 0..300 {
        try TRbStream(mut r, a, mut cf, base + 1, 1000)
        try TRbStream(mut r, a, mut cf, base, 1)
        Assert(r.ooo.buf.Len() <= 2 * r.ooo.Live())
        Assert((try TRbDrainStream(mut r, base)) == 1001)
        base += 1001
    }
    Assert(lim.Bytes() < 16_384)
}

test "draining in-order CRYPTO data past a held far segment frees the drained bytes" (sys: &System) {
    lim := mem.Limit.New(sys.heap.Alloc(), 32_768)
    a := lim.Alloc()
    var cs := CryptoStreams.New(a)
    defer cs.Free(a)
    try TRbCrypto(mut cs, a, Space.Initial, 60_000, 10)
    var base: u64 = 0
    for _ in 0..55 {
        try TRbCrypto(mut cs, a, Space.Initial, base + 1, 1000)
        try TRbCrypto(mut cs, a, Space.Initial, base, 1)
        Assert(TRbDrainCrypto(mut cs, Space.Initial, base) == 1001)
        base += 1001
    }
    Assert(lim.Bytes() < 16_384)
}

// One step of the OOM scenario: (offset, length) of frame s.
TRbScenario(s: int): (off: u64, len: int) {
    if s < 12 {
        // Disjoint ranges, then ranges merging and bridging them.
        return TRbRange(5, s * 3)
    }
    if s < 40 {
        return TRbRange(5, 30 + (s - 12))
    }
    if s < 60 {
        return TRbRange(2, (s - 40) * 50)
    }
    if s == 60 {
        // Fills the gap at 0, draining everything into the in-order ring.
        return (off: 0, len: 1)
    }
    // In-order growth and new out-of-order ranges after the drain.
    k := Cast[u64](s - 61)
    return (off: 3000 + 700 * k + 300, len: 400)
}

const TRbSteps = 70

// Runs the stream OOM scenario with request number at failing, on an
// allocator over inner. Returns how many requests failed.
TRbStreamOomRun(inner: &Alloc, at: int): int {
    f := mem.Failing.New(inner, at)
    a := f.Alloc()
    var cf := ConnFlow.New(1 << 20, 0)
    var r := StreamRecv.New(a, 1 << 20, true)
    defer r.Free(a)
    for s in 0..TRbSteps {
        rg := TRbScenario(s)
        TRbStream(mut r, a, mut cf, rg.off, rg.len) else e {
            match e {
                OutOfMemory {
                    // The peer resends the frame; Failing fails one request only.
                    TRbStream(mut r, a, mut cf, rg.off, rg.len) else {
                        Assert(false)
                    }
                }
                _ { Assert(false) }
            }
        }
    }
    // Fill every remaining gap below 3000 and check the bytes read back.
    TRbStream(mut r, a, mut cf, 0, 2048) else {
        Assert(false)
    }
    TRbStream(mut r, a, mut cf, 2048, 952) else {
        Assert(false)
    }
    got := TRbDrainStream(mut r, 0) else { -2 }
    Assert(got == 3000)
    return f.Failed()
}

// Runs the CRYPTO OOM scenario with request number at failing, on an
// allocator over inner. Returns how many requests failed.
TRbCryptoOomRun(inner: &Alloc, at: int): int {
    f := mem.Failing.New(inner, at)
    a := f.Alloc()
    var cs := CryptoStreams.New(a)
    defer cs.Free(a)
    for s in 0..TRbSteps {
        rg := TRbScenario(s)
        TRbCrypto(mut cs, a, Space.Handshake, rg.off, rg.len) else e {
            match e {
                OutOfMemory {
                    TRbCrypto(mut cs, a, Space.Handshake, rg.off, rg.len) else {
                        Assert(false)
                    }
                }
                _ { Assert(false) }
            }
        }
    }
    TRbCrypto(mut cs, a, Space.Handshake, 0, 2048) else {
        Assert(false)
    }
    TRbCrypto(mut cs, a, Space.Handshake, 2048, 952) else {
        Assert(false)
    }
    Assert(TRbDrainCrypto(mut cs, Space.Handshake, 0) == 3000)
    return f.Failed()
}

// Holds [100, 6100) out of order, then sends the in-order frame [0, 100) with
// request number at failing, resending it once on OutOfMemory as a peer would.
// Draining 6,000 bytes grows the in-order ring past its first 4,096 bytes, so
// one of the requests is the drain's. kind 0 drives a stream, 1 a CRYPTO
// level. Returns the bytes readable right after (-1 when an out-of-order frame
// failed) and the requests failed.
TRbResumeRun(inner: &Alloc, kind: int, at: int): (got: int, failed: int) {
    f := mem.Failing.New(inner, at)
    a := f.Alloc()
    var cf := ConnFlow.New(1 << 20, 0)
    var r := StreamRecv.New(a, 1 << 20, true)
    defer r.Free(a)
    var cs := CryptoStreams.New(a)
    defer cs.Free(a)
    if kind == 0 {
        for k in 0..3 {
            TRbStream(
                mut r,
                a,
                mut cf,
                Cast[u64](100 + 2000 * k),
                2000,
            ) else return (got: -1, failed: f.Failed())
        }
        TRbStream(mut r, a, mut cf, 0, 100) else {
            TRbStream(mut r, a, mut cf, 0, 100) else {
                Assert(false)
            }
        }
        got := TRbDrainStream(mut r, 0) else { -2 }
        return (got, failed: f.Failed())
    }
    for k in 0..3 {
        TRbCrypto(
            mut cs,
            a,
            Space.Handshake,
            Cast[u64](100 + 2000 * k),
            2000,
        ) else return (got: -1, failed: f.Failed())
    }
    TRbCrypto(mut cs, a, Space.Handshake, 0, 100) else {
        TRbCrypto(mut cs, a, Space.Handshake, 0, 100) else {
            Assert(false)
        }
    }
    return (got: TRbDrainCrypto(mut cs, Space.Handshake, 0), failed: f.Failed())
}

test "an in-order frame resent after an allocation failure delivers the out-of-order bytes it reaches" (sys: &System) {
    for kind in 0..2 {
        var at := 0
        for {
            res := TRbResumeRun(sys.heap.Alloc(), kind, at)
            Assert(res.got == -1 || res.got == 6100)
            if res.failed == 0 {
                break
            }
            at += 1
        }
        Assert(at > 1)
    }
}

// Pushes the TRbPat bytes [off, off + n) to ring in one call.
TRbRingPush(ring: mut ByteRing, a: &Alloc, off: int, n: int): OutOfMemory!void {
    var tmp: [16384]u8 = [0; 16384]
    for j in 0..n {
        tmp[j] = TRbPat(Cast[u64](off + j))
    }
    try ring.Push(a, tmp[0..n])
}

// Pushes the TRbPat bytes [off, off + n) to ring, and once more if that fails
// for want of memory; a failed push must leave the ring's length and capacity
// as they were. Returns whether the first push failed.
TRbRingPushTwice(ring: mut ByteRing, a: &Alloc, off: int, n: int): bool {
    len := ring.len
    cap := ring.buf.Len()
    TRbRingPush(ring, a, off, n) else {
        Assert(ring.len == len && ring.buf.Len() == cap)
        TRbRingPush(ring, a, off, n) else {
            Assert(false)
        }
        return true
    }
    return false
}

// Pushes 3,000 bytes into a ring, pops the first pop of them, then pushes
// 2,000 and then big more with request number at failing, resending a failed
// push once. With pop 2,000 the live bytes wrap around the end of the first
// 4,096 bytes, and a big of 6,000 or more needs two or more reallocations in
// one push. Returns whether the ring reads back exactly bytes pop to
// 5,000 + big, the requests failed, and whether the push of big failed.
TRbRingRun(inner: &Alloc, at: int, pop: int, big: int): (ok: bool, failed: int, big_failed: bool) {
    f := mem.Failing.New(inner, at)
    a := f.Alloc()
    var ring := ByteRing.New(a)
    defer ring.Free(a)
    for k in 0..2 {
        TRbRingPush(
            mut ring,
            a,
            1500 * k,
            1500,
        ) else return (ok: true, failed: f.Failed(), big_failed: false)
    }
    var sink: [32768]u8 = [0; 32768]
    Assert(ring.PopInto(mut sink[0..pop]) == pop)
    _ = TRbRingPushTwice(mut ring, a, 3000, 2000)
    big_failed := TRbRingPushTwice(mut ring, a, 5000, big)
    n := ring.PopInto(mut sink)
    var ok := n == 5000 + big - pop
    for j in 0..n {
        if sink[j] != TRbPat(Cast[u64](pop + j)) {
            ok = false
        }
    }
    return (ok, failed: f.Failed(), big_failed)
}

test "a ring growth that cannot allocate leaves the buffered bytes intact" (sys: &System) {
    for pop in [0, 2000] {
        for big in [2000, 6000, 8000, 14000] {
            var at := 0
            var big_fails := 0
            for {
                res := TRbRingRun(sys.heap.Alloc(), at, pop, big)
                Assert(res.ok)
                if res.big_failed {
                    big_fails += 1
                }
                if res.failed == 0 {
                    break
                }
                at += 1
            }
            Assert(at > 2)
            // A wrapped ring copies its live bytes out, then reallocates
            // at least twice to reach 16,384 bytes or more.
            if pop > 0 && big >= 6000 {
                Assert(big_fails >= 3)
            }
        }
    }
}

test "every allocation failure in stream reassembly is a clean OutOfMemory, frees everything, and resends correctly" (sys: &System) {
    var at := 0
    for {
        lim := mem.Limit.New(sys.heap.Alloc(), 1 << 20)
        failed := TRbStreamOomRun(lim.Alloc(), at)
        Assert(lim.Bytes() == 0)
        if failed == 0 {
            break
        }
        at += 1
    }
    Assert(at > 3)
}

test "every allocation failure in CRYPTO reassembly is a clean OutOfMemory, frees everything, and resends correctly" (sys: &System) {
    var at := 0
    for {
        lim := mem.Limit.New(sys.heap.Alloc(), 1 << 20)
        failed := TRbCryptoOomRun(lim.Alloc(), at)
        Assert(lim.Bytes() == 0)
        if failed == 0 {
            break
        }
        at += 1
    }
    Assert(at > 3)
}
