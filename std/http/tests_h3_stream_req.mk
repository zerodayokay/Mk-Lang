// Why: large HTTP/3 uploads must stream chunk-by-chunk over DATA frames
// without buffering the whole payload in memory, enforcing both server-wide
// body_bytes and per-route Link.SetBodyLimit caps cleanly.
//
// What: tests for ServerOptions.stream_bodies, Link.ReadBody, Link.PeerAddr,
// and Link.SetBodyLimit over HTTP/3.
//
// How: pairs ServeH3Request with h3.Session over pipe.MuxPair for incremental
// DATA streaming and 413 limit enforcement.

import std.http.fields
import std.http.h3
import std.net.pipe
import std.sync

SrH3ServeTask(
    ss: &h3.Session,
    sex: h3.Exchange,
    h: &Heap,
    io: Io,
    opts: &ServerOptions,
    active: &sync.Semaphore,
    budget: &sync.Semaphore,
    rec: &StreamReqRec,
) {
    ServeH3Request[StreamReqRec, int](
        ss,
        sex,
        h,
        h,
        io,
        opts,
        active,
        budget,
        rec,
        none,
        some(StreamReqHandler),
        none,
    )
}

PeerCapH3Task(
    ss: &h3.Session,
    sex: h3.Exchange,
    h: &Heap,
    io: Io,
    opts: &ServerOptions,
    active: &sync.Semaphore,
    budget: &sync.Semaphore,
    rec: &PeerCapRec,
) {
    ServeH3Request[PeerCapRec, int](
        ss,
        sex,
        h,
        h,
        io,
        opts,
        active,
        budget,
        rec,
        none,
        some(PeerCapHandler),
        none,
    )
}

test "HTTP/3 streaming request body reads DATA incrementally and enforces body_bytes with 413" (sys: &System) {
    h := sys.heap
    io := sys.io
    a := h.Alloc()
    (client: cm, server: sm) := try pipe.MuxPair(h, 16384)
    defer cm.Abandon()
    defer sm.Abandon()
    cs := try h3.Session.Client(h, io, &cm, 16384)
    defer cs.Free(a)
    ss := try h3.Session.Server(h, io, &sm, 16384)
    defer ss.Free(a)

    var opts := DefaultServerOptions
    opts.stream_bodies = true
    opts.body_bytes = 1 << 20
    active := sync.Semaphore.New(2)
    budget := sync.Semaphore.New(opts.body_bytes)
    empty: [0]H2ResField = []

    // Case A: Stream 512 KiB across 32 x 16 KiB DATA frames.
    rec := NewStreamReqRec(false, false)
    p := fields.Pseudo(method: "POST", scheme: "https", authority: "example.com", path: "/h3up")
    cex := try h3.Exchange.Open(cs.Ref(), io, &p, &empty, false)
    defer cex.Release(cs.Ref())
    try active.Acquire(io, 1)
    sex := try h3.Exchange.Accept(ss.Ref(), io)
    var want_sum: u64 = 0
    scope s := io.Scope() {
        s.go SrH3ServeTask(ss.Ref(), sex, h, io, &opts, &active, &budget, &rec)
        var blk: [16384]u8 = [0; 16384]
        var bsum: u64 = 0
        for i in 0..16384 {
            v := Trunc[u8]((i * 19 + 11) & 0xFF)
            blk[i] = v
            bsum +%= u64(v)
        }
        for k in 0..32 {
            try cex.Write(io, &blk, k == 31)
            want_sum +%= bsum
        }
        head := try cex.Head(sys.arena, io)
        Assert(head.status == 200)
    }
    Assert(rec.req_body_len.Load() == 0)
    Assert(rec.total.Load() == 512 * 1024)
    Assert(rec.sum.Load() == want_sum)

    // Case B: Exceed body_bytes -> 413 cleanly.
    var small_opts := DefaultServerOptions
    small_opts.stream_bodies = true
    small_opts.body_bytes = 4096
    small_budget := sync.Semaphore.New(small_opts.body_bytes)
    rec2 := NewStreamReqRec(false, false)
    cex2 := try h3.Exchange.Open(cs.Ref(), io, &p, &empty, false)
    defer cex2.Release(cs.Ref())
    try active.Acquire(io, 1)
    sex2 := try h3.Exchange.Accept(ss.Ref(), io)
    scope s2 := io.Scope() {
        s2.go SrH3ServeTask(ss.Ref(), sex2, h, io, &small_opts, &active, &small_budget, &rec2)
        var blk: [4096]u8 = [68; 4096]
        cex2.Write(io, &blk, false) else {}
        cex2.Write(io, &blk, true) else {}
        head2 := try cex2.Head(sys.arena, io)
        Assert(head2.status == 413)
    }
    Assert(rec2.too_large.Load() == 1)
}

test "Link.PeerAddr and Link.SetBodyLimit work on HTTP/3 streaming requests" (sys: &System) {
    io := sys.io
    h := sys.heap
    a := h.Alloc()
    var opts := DefaultServerOptions
    opts.stream_bodies = true
    opts.body_bytes = 1 << 20
    (client: cm, server: sm) := try pipe.MuxPair(h, 16384)
    defer cm.Abandon()
    defer sm.Abandon()
    cs := try h3.Session.Client(h, io, &cm, 16384)
    defer cs.Free(a)
    ss := try h3.Session.Server(h, io, &sm, 16384)
    defer ss.Free(a)
    active := sync.Semaphore.New(2)
    budget := sync.Semaphore.New(opts.body_bytes)
    empty3: [0]H2ResField = []
    rec3 := NewPeerCapRec(RouteLimitBytes)
    p3 := fields.Pseudo(method: "POST", scheme: "https", authority: "example.com", path: "/tight")
    cex := try h3.Exchange.Open(cs.Ref(), io, &p3, &empty3, false)
    defer cex.Release(cs.Ref())
    try active.Acquire(io, 1)
    sex := try h3.Exchange.Accept(ss.Ref(), io)
    scope s3 := io.Scope() {
        s3.go PeerCapH3Task(ss.Ref(), sex, h, io, &opts, &active, &budget, &rec3)
        var b2048: [2048]u8 = [b'z'; 2048]
        cex.Write(io, &b2048, true) else {}
        head3 := try cex.Head(sys.arena, io)
        Assert(head3.status == 413)
    }
    Assert(rec3.peer_ok.Load() == 0)
    Assert(rec3.too_large.Load() == 1)
    Assert(rec3.read_bytes.Load() <= RouteLimitBytes)
}
