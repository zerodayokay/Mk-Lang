// Why: an endpoint that abandons a connection while it holds its own state
// lock waits on itself forever, and a half-open count that drops twice for
// one connection, or drops for one never counted, admits more handshakes
// than the configured limit.
//
// What: tests that a new Initial, the expiry of an unaccepted connection
// (reached from a short packet, a new Initial and Accept) and EpAbandon all
// finish when any one allocation fails, that half_open always equals the
// connections still in their handshake, and that nothing leaks.
//
// How: each endpoint runs over a heap that fails the request a test picks,
// counted from the moment it is armed, over std.sim time; a test tries every
// request number from 0 until a run meets no failure. Helper names start
// with Qa.

import std.core
import std.crypto
import std.encoding
import std.net
import std.raw
import std.sim
import std.time
import std.tls
import std.x509

// QaFail fails the requests numbered at to last, counted from zero over the
// allocations and growing resizes, and tracks live bytes.
struct QaFail {
    inner: *Alloc
    live: int
    reqs: int
    at: int
    last: int
    fails: int
}

const QaFailTable = core.AllocTable(alloc: QaFailAlloc, resize: QaFailResize, free: QaFailFree)

QaPicked(c: mut QaFail): bool {
    n := c.reqs
    c.reqs += 1
    if n >= c.at && n <= c.last {
        c.fails += 1
        return true
    }
    return false
}

QaFailAlloc(ctx: *u8, size: int, align: int): *u8 {
    unsafe "ctx is a live QaFail whose inner allocator outlives it" {
        q := raw.PtrCast[u8, QaFail](ctx)
        var c := raw.Read(q)
        var p := raw.Null[u8]()
        if !QaPicked(mut c) {
            p = core.AllocBytes(&*c.inner, size, align)
            if !raw.IsNull(p) {
                c.live += size
            }
        }
        raw.Write(q, c)
        return p
    }
}

QaFailResize(ctx: *u8, p: *u8, old: int, new: int, align: int): bool {
    unsafe "ctx is a live QaFail whose inner allocator outlives it" {
        q := raw.PtrCast[u8, QaFail](ctx)
        var c := raw.Read(q)
        var ok := false
        if new <= old || !QaPicked(mut c) {
            ok = core.ResizeBytes(&*c.inner, p, old, new, align)
            if ok {
                c.live += new - old
            }
        }
        raw.Write(q, c)
        return ok
    }
}

QaFailFree(ctx: *u8, p: *u8, size: int, align: int) {
    unsafe "ctx is a live QaFail whose inner allocator outlives it" {
        q := raw.PtrCast[u8, QaFail](ctx)
        var c := raw.Read(q)
        core.FreeBytes(&*c.inner, p, size, align)
        c.live -= size
        raw.Write(q, c)
    }
}

// QaHeap is a heap over c; c must outlive it and every block it hands out.
QaHeap(c: &QaFail): Heap {
    unsafe "c is the caller's QaFail, which outlives the heap" {
        return core.MakeHeap(raw.PtrCast[QaFail, u8](raw.Of(c)), raw.Of(&QaFailTable))
    }
}

// QaArm makes c fail only the k-th request from now; a negative k fails
// none. It also clears the failures met.
QaArm(c: &QaFail, k: int) {
    unsafe "c is live" {
        q := raw.Of(c)
        var v := raw.Read(q)
        v.fails = 0
        if k < 0 {
            v.at = 0
            v.last = -1
        } else {
            v.at = v.reqs + k
            v.last = v.at
        }
        raw.Write(q, v)
    }
}

QaFails(c: &QaFail): int {
    unsafe "c is live" {
        return raw.Read(raw.Of(c)).fails
    }
}

QaLive(c: &QaFail): int {
    unsafe "c is live" {
        return raw.Read(raw.Of(c)).live
    }
}

// QaInitial seals a 1,200-byte client Initial whose original DCID is eight
// bytes of tag.
QaInitial(tag: u8, out: mut []u8, now: time.Instant) {
    var b: [8]u8 = [tag; 8]
    odcid := CidFromSlice(&b)
    b[0] = 0xc0
    scid := CidFromSlice(&b)
    var k := KeyRing.New(&odcid, true)
    _ = SealLongTest(
        mut k,
        Space.Initial,
        &odcid,
        &scid,
        0,
        b"\x06\x00\x04test",
        out,
        now,
        time.Millis(10),
    ).Must()
    k.Wipe()
}

QaDispatchInitial(ep: &Endpoint, io: Io, tag: u8, port: u16) {
    var d: [MinInitialDatagramLen]u8 = [0; MinInitialDatagramLen]
    QaInitial(tag, mut d, time.Now(io))
    DispatchWithEp(&ep.core, io, &d, TestV4(127, 0, 0, 1, port))
}

// QaCounts reads half_open and the accept queue's length.
QaCounts(ep: &Endpoint, io: Io): (half_open: int, queued: int) {
    var g := ep.core.Ref().st.Lock(io.NoCancel()).Must()
    s := g.Ref()
    ho := s.half_open
    q := s.accept_q.Len()
    g.Unlock()
    return (half_open: ho, queued: q)
}

// QaQueueTwo queues an Initial at t, another at t + 100 ms, and returns at
// t + 200 ms: past the first one's 150 ms handshake limit, not the second's.
QaQueueTwo(ep: &Endpoint, io: Io) {
    QaDispatchInitial(ep, io, 0x11, 43001)
    io.Sleep(time.Millis(100)) else { Assert(false) }
    QaDispatchInitial(ep, io, 0x22, 43002)
    io.Sleep(time.Millis(100)) else { Assert(false) }
    n := QaCounts(ep, io)
    Assert(n.half_open == 2 && n.queued == 2)
}

// QaNewInitialRun queues pre connections, fails the k-th request of the next
// Initial and returns the failures met. With pre above zero half_open cannot
// hide a wrong decrement at zero; across pre the accept queue's growth falls
// among the requests the next Initial makes.
QaNewInitialRun(h: &Heap, c: &QaFail, io: Io, scfg: &Config, k: int, pre: int): net.Error!int {
    var ep := try Endpoint.Listen(h, io, scfg, "127.0.0.1:0", "h3")
    for i in 0..pre {
        QaDispatchInitial(&ep, io, Trunc[u8](0x40 + i), Trunc[u16](43100 + i))
    }
    before := pre
    n0 := QaCounts(&ep, io)
    Assert(n0.half_open == before && n0.queued == before)
    QaArm(c, k)
    QaDispatchInitial(&ep, io, 0x22, 43002)
    fails := QaFails(c)
    QaArm(c, -1)
    n := QaCounts(&ep, io)
    Assert(n.half_open == n.queued)
    Assert(n.queued == before + 1 || (fails > 0 && n.queued == before))
    ep.EpAbandon()
    return fails
}

// QaAcceptOne accepts the queued connection, checks it still counts as half
// open, then abandons it. False when Accept failed.
QaAcceptOne(ep: &Endpoint, h: &Heap, c: &QaFail, io: Io): bool {
    var m := ep.EpAccept(h, io) else return false
    QaArm(c, -1)
    n := QaCounts(ep, io)
    Assert(n.queued == 0)
    Assert(n.half_open == 1)
    m.Abandon()
    return true
}

// QaExpiryRun queues two connections, lets the first pass its handshake
// limit, fails the k-th request of the step that sweeps it (mode 0: a short
// packet, 1: a new Initial, 2: Accept, 3: EpAbandon) and returns the
// failures met.
QaExpiryRun(h: &Heap, c: &QaFail, io: Io, scfg: &Config, k: int, mode: int): net.Error!int {
    var ep := try Endpoint.Listen(h, io, scfg, "127.0.0.1:0", "h3")
    QaQueueTwo(&ep, io)
    QaArm(c, k)
    if mode == 3 {
        ep.EpAbandon()
        fails := QaFails(c)
        QaArm(c, -1)
        return fails
    }
    var fails := 0
    if mode == 0 {
        var short: [32]u8 = [0x40; 32]
        DispatchWithEp(&ep.core, io, &short, TestV4(127, 0, 0, 1, 43009))
        fails = QaFails(c)
        QaArm(c, -1)
        n := QaCounts(&ep, io)
        Assert(n.queued == 1)
        Assert(n.half_open == 1)
    } else if mode == 1 {
        QaDispatchInitial(&ep, io, 0x33, 43003)
        fails = QaFails(c)
        QaArm(c, -1)
        n := QaCounts(&ep, io)
        Assert(n.half_open == n.queued)
        Assert(n.queued == 2 || (fails > 0 && n.queued == 1))
    } else {
        accepted := QaAcceptOne(&ep, h, c, io)
        fails = QaFails(c)
        QaArm(c, -1)
        Assert(accepted || fails > 0)
        n := QaCounts(&ep, io)
        Assert(n.queued == 0)
        Assert(n.half_open == 0)
    }
    ep.EpAbandon()
    return fails
}

// QaStep is one run: QaNewInitialRun with mode - 4 connections queued first
// for mode 4 and up, else QaExpiryRun.
QaStep(h: &Heap, c: &QaFail, io: Io, scfg: &Config, k: int, mode: int): int {
    if mode >= 4 {
        return QaNewInitialRun(h, c, io, scfg, k, mode - 4).Must()
    }
    return QaExpiryRun(h, c, io, scfg, k, mode).Must()
}

// QaSweep runs mode over an endpoint with a 150 ms handshake limit on a
// failing heap: once with no failure, or with oom for every request number
// from 0 until a run meets none. Then nothing may be left allocated.
QaSweep(sys: &System, seed: u64, mode: int, oom: bool) {
    a := sys.arena
    var clk := sim.Sim.New(a, seed).Must()
    defer clk.Free()
    io := clk.Io()
    certs := x509.ParsePem(a, QtLeafPem).Must().Done()
    blocks := encoding.ParsePem(a, QtKeyPem).Must()
    key := crypto.ParsePrivateKey(blocks[0].der).Must()
    ids: [1]tls.Identity = [tls.Identity(chain: certs[..], key: &key)]
    var tls_srv := tls.DefaultConfig
    tls_srv.identities = &ids
    tls_srv.handshake = time.Millis(150)
    var scfg := DefaultConfig
    scfg.tls = some(&tls_srv)

    var c := QaFail(inner: raw.Of(sys.heap.Alloc()), last: -1, ..zero)
    h := QaHeap(&c)
    if !oom {
        Assert(QaStep(&h, &c, io, &scfg, -1, mode) == 0)
    } else {
        var k := 0
        for {
            if QaStep(&h, &c, io, &scfg, k, mode) == 0 {
                break
            }
            k += 1
        }
        if mode >= 4 {
            Assert(k > 0)
        }
    }
    Assert(QaLive(&c) == 0)
}

test "endpoint never deadlocks and keeps half_open exact when any allocation for a new Initial fails" (sys: &System) {
    for pre in 1..9 {
        QaSweep(sys, Cast[u64](70 + pre), 4 + pre, true)
    }
}

test "the first Initial of an endpoint never deadlocks it or leaks when any allocation fails" (sys: &System) {
    QaSweep(sys, 80, 4, true)
}

test "an expired unaccepted connection lowers half_open once, swept by a packet, an Initial or Accept" (sys: &System) {
    for mode in 0..4 {
        QaSweep(sys, Cast[u64](82 + mode), mode, false)
    }
}

test "a short packet that expires an unaccepted connection finishes under any failed allocation" (sys: &System) {
    QaSweep(sys, 86, 0, true)
}

test "a new Initial that expires an unaccepted connection finishes under any failed allocation" (sys: &System) {
    QaSweep(sys, 87, 1, true)
}

test "Accept that expires an unaccepted connection finishes under any failed allocation" (sys: &System) {
    QaSweep(sys, 88, 2, true)
}

test "EpAbandon frees every queued connection under any failed allocation" (sys: &System) {
    QaSweep(sys, 89, 3, true)
}
