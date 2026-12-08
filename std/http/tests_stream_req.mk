// Why: large uploads must stream chunk-by-chunk across HTTP/1.1, HTTP/2 and
// HTTP/3 without buffering the whole payload in memory, enforcing body_bytes
// cleanly, and high-concurrency clients must be able to pool more than 16 idle
// connections with per-origin caps.
//
// What: tests for ServerOptions.stream_bodies + Link.ReadBody/Link.BodyReader
// (100 MiB HTTP/1.1 Content-Length upload under 2 MiB peak heap, HTTP/1.1
// chunked + keep-alive + early return + 413, HTTP/2 streaming upload + 413,
// HTTP/3 streaming upload + 413) and ClientLimits.max_idle_total /
// max_idle_per_origin (> 16 pooled idle connections and per-origin limits).
//
// How: pairs ServeOn / ServeH3Request over SwWithCountedHeap with live
// loopback TCP, h2.Conn, h3.Session over pipe.MuxPair, and concurrent Client
// requests.

import std.core
import std.http.fields
import std.http.h3
import std.net
import std.net.pipe
import std.raw
import std.sync
import std.time

// ---------------------------------------------------------------------------
// Shared streaming request-body helpers.

struct StreamReqRec {
    total: raw.Atomic[i64]
    sum: raw.Atomic[u64]
    req_body_len: raw.Atomic[int]
    too_large: raw.Atomic[int]
    calls: raw.Atomic[int]
    early_return: bool
    use_reader: bool
}

NewStreamReqRec(early_return: bool, use_reader: bool): StreamReqRec {
    return StreamReqRec(
        total: raw.Atomic[i64].New(0),
        sum: raw.Atomic[u64].New(0),
        req_body_len: raw.Atomic[int].New(-1),
        too_large: raw.Atomic[int].New(0),
        calls: raw.Atomic[int].New(0),
        early_return: early_return,
        use_reader: use_reader,
    )
}

StreamReqHandler(rec: &StreamReqRec, a: &Arena, io: Io, req: &Request, res: mut Response, link: &Link): Error!void {
    _ = a
    _ = rec.calls.Add(1)
    rec.req_body_len.Store(req.body.Len())
    if req.path == "/after" {
        res.Status(200)
        try res.Body("after-ok".AsBytes())
        return
    }
    if rec.early_return {
        res.Status(200)
        try res.Body("early-ok".AsBytes())
        return
    }
    var got: i64 = 0
    var sum: u64 = 0
    if rec.use_reader {
        var rbuf: [4096]u8 = [0; 4096]
        var rd := link.BodyReader(io, mut rbuf[..])
        var chunk: [8192]u8 = [0; 8192]
        for {
            n := rd.Read(mut chunk[..]) else {
                rec.too_large.Store(1)
                fail TooLarge
            }
            if n == 0 {
                break
            }
            got += i64(n)
            for i in 0..n {
                sum +%= u64(chunk[i])
            }
        }
    } else {
        var chunk: [16384]u8 = [0; 16384]
        for {
            n := link.ReadBody(io, mut chunk[..]) else e {
                match e {
                    TooLarge {
                        rec.too_large.Store(1)
                    }
                    _ {}
                }
                fail e
            }
            if n == 0 {
                break
            }
            got += i64(n)
            for i in 0..n {
                sum +%= u64(chunk[i])
            }
        }
    }
    rec.total.Store(got)
    rec.sum.Store(sum)
    res.Status(200)
    try res.Body("ok".AsBytes())
}

SrWriteOk(io: Io, s: &net.Stream, data: []u8): bool {
    s.WriteAll(io, data) else {
        return false
    }
    return true
}

SrReadStatus(io: Io, s: &net.Stream, body_len: int): int {
    var buf: [512]u8 = [0; 512]
    var n := 0
    var head_end := -1
    for n < 512 {
        k := s.Read(io, mut buf[n..]) else {
            break
        }
        if k == 0 {
            break
        }
        n += k
        if head_end < 0 && n >= 4 {
            for i in 0..n - 3 {
                if buf[i] == 13 && buf[i + 1] == 10 && buf[i + 2] == 13 && buf[i + 3] == 10 {
                    head_end = i + 4
                    break
                }
            }
        }
        if head_end >= 0 && (body_len < 0 || n >= head_end + body_len) {
            break
        }
    }
    if n < 12 {
        return 0
    }
    return int(buf[9] - 48) * 100 + int(buf[10] - 48) * 10 + int(buf[11] - 48)
}

// ---------------------------------------------------------------------------
// 1. HTTP/1.1 100 MiB streaming upload bounded to < 2 MiB peak heap.

struct SrBigCtx {
    io: Io
    l: &net.Listener
    addr: str
    rec: &StreamReqRec
    status: &raw.Atomic[int]
    peak: &raw.Atomic[i64]
    want_sum: &raw.Atomic[u64]
}

SrBigBody(ctx: &SrBigCtx, ch: &Heap, cnt: &SwCount) {
    var opts := DefaultServerOptions
    opts.stream_bodies = true
    opts.body_bytes = 128 << 20
    opts.keep_alive = time.Seconds(30)
    total_bytes: i64 = 100 * 1024 * 1024
    scope srv := ctx.io.Scope() {
        srv.go H2SrvServeTask[StreamReqRec](ctx.io, ch, ctx.l, &opts, ctx.rec, StreamReqHandler)
        c := net.Dial(ctx.io, ctx.addr) else {
            srv.Cancel()
            return
        }
        head := "POST /upload HTTP/1.1\r\nHost: localhost\r\nContent-Length: 104857600\r\nConnection: close\r\n\r\n"
        var ok := SrWriteOk(ctx.io, &c, head.AsBytes())
        var block: [65536]u8 = [0; 65536]
        var block_sum: u64 = 0
        for i in 0..65536 {
            v := Trunc[u8]((i * 31 + 7) & 0xFF)
            block[i] = v
            block_sum +%= u64(v)
        }
        var sent: i64 = 0
        var sum: u64 = 0
        for ok && sent < total_bytes {
            if !SrWriteOk(ctx.io, &c, block[..]) {
                ok = false
                break
            }
            sent += 65536
            sum +%= block_sum
        }
        ctx.want_sum.Store(sum)
        if ok {
            ctx.status.Store(SrReadStatus(ctx.io, &c, 2))
        }
        c.Close()
        srv.Cancel()
    }
    ctx.peak.Store(cnt.peak.Load())
}

test "HTTP/1.1 streaming 100 MiB upload keeps peak server heap under 2 MiB" (sys: &System) {
    io := sys.io
    l := try net.Listen(io, "127.0.0.1:0")
    defer l.Close()
    addr := try sys.arena.Fmt("127.0.0.1:{p}", (p: l.Port()))
    rec := NewStreamReqRec(false, false)
    status := raw.Atomic[int].New(0)
    peak := raw.Atomic[i64].New(0)
    want_sum := raw.Atomic[u64].New(0)
    ctx := SrBigCtx(io: io, l: &l, addr: addr, rec: &rec, status: &status, peak: &peak, want_sum: &want_sum)
    SwWithCountedHeap(sys.heap, &ctx, SrBigBody)
    Assert(status.Load() == 200)
    Assert(rec.req_body_len.Load() == 0)
    Assert(rec.total.Load() == 100 * 1024 * 1024)
    Assert(rec.sum.Load() == want_sum.Load())
    Assert(peak.Load() < 2 * 1024 * 1024)
}

// ---------------------------------------------------------------------------
// 2. HTTP/1.1 streaming chunked upload + BodyReader + keep-alive + early return.

struct SrChunkedCtx {
    io: Io
    l: &net.Listener
    addr: str
    rec: &StreamReqRec
    code1: &raw.Atomic[int]
    code2: &raw.Atomic[int]
    peak: &raw.Atomic[i64]
    want_sum: &raw.Atomic[u64]
}

SrChunkedBody(ctx: &SrChunkedCtx, ch: &Heap, cnt: &SwCount) {
    var opts := DefaultServerOptions
    opts.stream_bodies = true
    opts.body_bytes = 8 << 20
    opts.keep_alive = time.Seconds(15)
    scope srv := ctx.io.Scope() {
        srv.go H2SrvServeTask[StreamReqRec](ctx.io, ch, ctx.l, &opts, ctx.rec, StreamReqHandler)
        c := net.Dial(ctx.io, ctx.addr) else {
            srv.Cancel()
            return
        }
        head := "POST /chunked HTTP/1.1\r\nHost: localhost\r\nTransfer-Encoding: chunked\r\n\r\n"
        var ok := SrWriteOk(ctx.io, &c, head.AsBytes())
        var payload: [16384]u8 = [0; 16384]
        var psum: u64 = 0
        for i in 0..16384 {
            v := Trunc[u8]((i * 17 + 3) & 0xFF)
            payload[i] = v
            psum +%= u64(v)
        }
        var sum: u64 = 0
        // 256 * 16 KiB = 4 MiB chunked upload.
        for _ in 0..256 {
            if !ok {
                break
            }
            if !SrWriteOk(ctx.io, &c, "4000\r\n".AsBytes()) || !SrWriteOk(ctx.io, &c, payload[..]) ||
                !SrWriteOk(ctx.io, &c, "\r\n".AsBytes()) {
                ok = false
                break
            }
            sum +%= psum
        }
        ctx.want_sum.Store(sum)
        if ok && SrWriteOk(ctx.io, &c, "0\r\n\r\n".AsBytes()) {
            ctx.code1.Store(SrReadStatus(ctx.io, &c, 2))
            // Keep-alive second request on the exact same connection.
            req2 := "GET /after HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"
            if SrWriteOk(ctx.io, &c, req2.AsBytes()) {
                ctx.code2.Store(SrReadStatus(ctx.io, &c, 8))
            }
        }
        c.Close()
        srv.Cancel()
    }
    ctx.peak.Store(cnt.peak.Load())
}

test "HTTP/1.1 streaming chunked upload via BodyReader keeps peak under 2 MiB and reuses keep-alive" (sys: &System) {
    io := sys.io
    l := try net.Listen(io, "127.0.0.1:0")
    defer l.Close()
    addr := try sys.arena.Fmt("127.0.0.1:{p}", (p: l.Port()))
    rec := NewStreamReqRec(false, true)
    code1 := raw.Atomic[int].New(0)
    code2 := raw.Atomic[int].New(0)
    peak := raw.Atomic[i64].New(0)
    want_sum := raw.Atomic[u64].New(0)
    ctx := SrChunkedCtx(io: io, l: &l, addr: addr, rec: &rec, code1: &code1, code2: &code2, peak: &peak, want_sum: &want_sum)
    SwWithCountedHeap(sys.heap, &ctx, SrChunkedBody)
    Assert(code1.Load() == 200)
    Assert(code2.Load() == 200)
    Assert(rec.calls.Load() == 2)
    Assert(rec.total.Load() == 4 * 1024 * 1024)
    Assert(rec.sum.Load() == want_sum.Load())
    Assert(peak.Load() < 2 * 1024 * 1024)
}

test "HTTP/1.1 streaming handler returning early drains unread body for keep-alive" (sys: &System) {
    io := sys.io
    l := try net.Listen(io, "127.0.0.1:0")
    defer l.Close()
    addr := try sys.arena.Fmt("127.0.0.1:{p}", (p: l.Port()))
    var opts := DefaultServerOptions
    opts.stream_bodies = true
    opts.body_bytes = 1 << 20
    rec := NewStreamReqRec(true, false)
    var code1 := 0
    var code2 := 0
    scope srv := io.Scope() {
        srv.go H2SrvServeTask[StreamReqRec](io, sys.heap, &l, &opts, &rec, StreamReqHandler)
        c := try net.Dial(io, addr)
        defer c.Close()
        head := "POST /early HTTP/1.1\r\nHost: localhost\r\nContent-Length: 32768\r\n\r\n"
        try c.WriteAll(io, head.AsBytes())
        var pad: [32768]u8 = [65; 32768]
        try c.WriteAll(io, pad[..])
        code1 = SrReadStatus(io, &c, 8)
        try c.WriteAll(io, "GET /after HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n".AsBytes())
        code2 = SrReadStatus(io, &c, 8)
        srv.Cancel()
    }
    Assert(code1 == 200)
    Assert(code2 == 200)
    Assert(rec.calls.Load() == 2)
}

// ---------------------------------------------------------------------------
// 3. HTTP/1.1 streaming body_bytes enforcement -> 413 without panic.

test "HTTP/1.1 streaming enforces body_bytes with 413 on Content-Length and chunked" (sys: &System) {
    io := sys.io
    l := try net.Listen(io, "127.0.0.1:0")
    defer l.Close()
    addr := try sys.arena.Fmt("127.0.0.1:{p}", (p: l.Port()))
    var opts := DefaultServerOptions
    opts.stream_bodies = true
    opts.body_bytes = 4096
    rec := NewStreamReqRec(false, false)
    var cl_code := 0
    var ch_code := 0
    scope srv := io.Scope() {
        srv.go H2SrvServeTask[StreamReqRec](io, sys.heap, &l, &opts, &rec, StreamReqHandler)
        // Case A: Content-Length larger than DrainMax & body_bytes -> immediate 413 before handler.
        c1 := try net.Dial(io, addr)
        defer c1.Close()
        try c1.WriteAll(io, "POST /cl HTTP/1.1\r\nHost: localhost\r\nContent-Length: 1048576\r\nConnection: close\r\n\r\n".AsBytes())
        cl_code = SrReadStatus(io, &c1, -1)

        // Case B: Chunked upload crossing body_bytes while streaming -> 413 without panic.
        c2 := try net.Dial(io, addr)
        defer c2.Close()
        try c2.WriteAll(io, "POST /ch HTTP/1.1\r\nHost: localhost\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n".AsBytes())
        var blk: [2048]u8 = [66; 2048]
        for _ in 0..3 {
            if !SrWriteOk(io, &c2, "800\r\n".AsBytes()) || !SrWriteOk(io, &c2, blk[..]) ||
                !SrWriteOk(io, &c2, "\r\n".AsBytes()) {
                break
            }
        }
        _ = SrWriteOk(io, &c2, "0\r\n\r\n".AsBytes())
        ch_code = SrReadStatus(io, &c2, -1)
        srv.Cancel()
    }
    Assert(cl_code == 413)
    Assert(ch_code == 413)
    Assert(rec.too_large.Load() == 1)
}

// ---------------------------------------------------------------------------
// 4. HTTP/2 streaming request body (h2c, flow-control refills, < 2 MiB, 413).

struct SrH2Ctx {
    io: Io
    l: &net.Listener
    addr: str
    rec: &StreamReqRec
    status: &raw.Atomic[int]
    peak: &raw.Atomic[i64]
    want_sum: &raw.Atomic[u64]
    h_cli: &Heap
    arena: &Arena
}

SrH2Body(ctx: &SrH2Ctx, ch: &Heap, cnt: &SwCount) {
    var opts := DefaultServerOptions
    opts.stream_bodies = true
    opts.h2c = true
    opts.body_bytes = 8 << 20
    opts.keep_alive = time.Seconds(15)
    scope srv := ctx.io.Scope() {
        srv.go H2SrvServeTask[StreamReqRec](ctx.io, ch, ctx.l, &opts, ctx.rec, StreamReqHandler)
        box := H2DialClient(ctx.h_cli, ctx.io, ctx.addr) else {
            srv.Cancel()
            return
        }
        defer H2CloseBox(ctx.h_cli, ctx.io, box)
        c := box.Ref()
        scope cli := ctx.io.Scope() {
            cli.go H2CliDriveTask(ctx.io, c)
            cli.go H2CliWriterTask(ctx.io, c)
            p := fields.Pseudo(method: "POST", scheme: "http", authority: "example.com", path: "/h2up")
            empty: [0]H2SrvField = []
            sref_opt := c.TryOpen(ctx.io, &p, empty[..], false) else {
                cli.Cancel()
                srv.Cancel()
                return
            }
            sref := sref_opt else {
                cli.Cancel()
                srv.Cancel()
                return
            }
            var blk: [16384]u8 = [0; 16384]
            var bsum: u64 = 0
            for i in 0..16384 {
                v := Trunc[u8]((i * 13 + 5) & 0xFF)
                blk[i] = v
                bsum +%= u64(v)
            }
            var sum: u64 = 0
            var ok := true
            // 256 * 16 KiB = 4 MiB (> 16x the 256 KiB H2 receive window).
            for k in 0..256 {
                end := k == 255
                c.Send(ctx.io, sref, blk[..], end) else {
                    ok = false
                    break
                }
                sum +%= bsum
            }
            ctx.want_sum.Store(sum)
            if ok {
                head := c.Head(ctx.arena, ctx.io, sref) else {
                    cli.Cancel()
                    srv.Cancel()
                    return
                }
                ctx.status.Store(head.status)
                var rbuf: [64]u8 = [0; 64]
                for {
                    n := c.Read(ctx.io, sref, mut rbuf[..]) else {
                        break
                    }
                    if n == 0 {
                        break
                    }
                }
            }
            c.Release(sref)
            cli.Cancel()
        }
        srv.Cancel()
    }
    ctx.peak.Store(cnt.peak.Load())
}

test "HTTP/2 streaming 4 MiB upload refills flow-control windows with peak server heap under 2 MiB" (sys: &System) {
    io := sys.io
    l := try net.Listen(io, "127.0.0.1:0")
    defer l.Close()
    addr := try sys.arena.Fmt("127.0.0.1:{p}", (p: l.Port()))
    rec := NewStreamReqRec(false, false)
    status := raw.Atomic[int].New(0)
    peak := raw.Atomic[i64].New(0)
    want_sum := raw.Atomic[u64].New(0)
    ctx := SrH2Ctx(io: io, l: &l, addr: addr, rec: &rec, status: &status, peak: &peak, want_sum: &want_sum, h_cli: sys.heap, arena: sys.arena)
    SwWithCountedHeap(sys.heap, &ctx, SrH2Body)
    Assert(status.Load() == 200)
    Assert(rec.req_body_len.Load() == 0)
    Assert(rec.total.Load() == 4 * 1024 * 1024)
    Assert(rec.sum.Load() == want_sum.Load())
    Assert(peak.Load() < 2 * 1024 * 1024)
}

test "HTTP/2 streaming enforces body_bytes with 413 without panicking" (sys: &System) {
    io := sys.io
    l := try net.Listen(io, "127.0.0.1:0")
    defer l.Close()
    addr := try sys.arena.Fmt("127.0.0.1:{p}", (p: l.Port()))
    var opts := DefaultServerOptions
    opts.stream_bodies = true
    opts.h2c = true
    opts.body_bytes = 4096
    rec := NewStreamReqRec(false, false)
    var status := 0
    scope srv := io.Scope() {
        srv.go H2SrvServeTask[StreamReqRec](io, sys.heap, &l, &opts, &rec, StreamReqHandler)
        box := H2DialClient(sys.heap, io, addr) else {
            Assert(false)
            srv.Cancel()
            return
        }
        defer H2CloseBox(sys.heap, io, box)
        c := box.Ref()
        scope cli := io.Scope() {
            cli.go H2CliDriveTask(io, c)
            cli.go H2CliWriterTask(io, c)
            p := fields.Pseudo(method: "POST", scheme: "http", authority: "example.com", path: "/big")
            empty: [0]H2SrvField = []
            sref_opt := try c.TryOpen(io, &p, empty[..], false)
            sref := sref_opt else {
                Assert(false)
                cli.Cancel()
                srv.Cancel()
                return
            }
            var blk: [4096]u8 = [67; 4096]
            c.Send(io, sref, blk[..], false) else {}
            c.Send(io, sref, blk[..], true) else {}
            head := try c.Head(sys.arena, io, sref)
            status = head.status
            c.Release(sref)
            cli.Cancel()
        }
        srv.Cancel()
    }
    Assert(status == 413)
    Assert(rec.too_large.Load() == 1)
}

// ---------------------------------------------------------------------------
// 5. HTTP/3 streaming request body (DATA frames + body_bytes 413).

SrH3ServeTask(ss: &h3.Session, sex: h3.Exchange, h: &Heap, io: Io, opts: &ServerOptions, active: &sync.Semaphore, budget: &sync.Semaphore, rec: &StreamReqRec) {
    ServeH3Request[StreamReqRec, int](ss, sex, h, h, io, opts, active, budget, rec, none, some(StreamReqHandler), none)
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
    cex := try h3.Exchange.Open(cs.Ref(), io, &p, empty[..], false)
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
            try cex.Write(io, blk[..], k == 31)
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
    cex2 := try h3.Exchange.Open(cs.Ref(), io, &p, empty[..], false)
    defer cex2.Release(cs.Ref())
    try active.Acquire(io, 1)
    sex2 := try h3.Exchange.Accept(ss.Ref(), io)
    scope s2 := io.Scope() {
        s2.go SrH3ServeTask(ss.Ref(), sex2, h, io, &small_opts, &active, &small_budget, &rec2)
        var blk: [4096]u8 = [68; 4096]
        cex2.Write(io, blk[..], false) else {}
        cex2.Write(io, blk[..], true) else {}
        head2 := try cex2.Head(sys.arena, io)
        Assert(head2.status == 413)
    }
    Assert(rec2.too_large.Load() == 1)
}

// ---------------------------------------------------------------------------
// 6. Configurable HTTP client connection pool (> 16 idle & per-origin cap).

struct PoolSrvState {
    accepts: raw.Atomic[int]
    in_flight: raw.Atomic[int]
    gate: sync.Semaphore
    want_wait: bool
}

PoolHandler(st: &PoolSrvState, a: &Arena, io: Io, req: &Request, res: mut Response, link: &Link): Error!void {
    _ = a
    _ = req
    _ = link
    if st.want_wait {
        _ = st.in_flight.Add(1)
        st.gate.Acquire(io, 1) else {}
    }
    res.Status(200)
    try res.Body("ok".AsBytes())
}

PoolAcceptLoop(io: Io, h: &Heap, l: &net.Listener, st: &PoolSrvState) {
    var opts := DefaultServerOptions
    opts.connections = 128
    scope cs := io.Scope() {
        for {
            conn := l.Accept(io) else {
                return
            }
            _ = st.accepts.Add(1)
            cs.go PoolServeConn(conn.Conn(), h, io, &opts, st)
        }
    }
}

PoolServeConn(conn: net.Conn, h: &Heap, io: Io, opts: &ServerOptions, st: &PoolSrvState) {
    ServeOwned(conn, h, io, opts, st, PoolHandler)
}

PoolGetWorker(c: &Client, h: &Heap, io: Io, u: str, ok_cnt: &raw.Atomic[int]) {
    if CtGet(c, h, io, u, "ok") == 200 {
        _ = ok_cnt.Add(1)
    }
}

test "HTTP client pool supports > 16 idle connections and reuses them across requests" (sys: &System) {
    io := sys.io
    l := try net.Listen(io, "127.0.0.1:0")
    defer l.Close()
    u := try sys.arena.Fmt("http://127.0.0.1:{p}/", (p: l.Port()))
    st := PoolSrvState(accepts: raw.Atomic[int].New(0), in_flight: raw.Atomic[int].New(0), gate: sync.Semaphore.New(0), want_wait: true)

    var lim := DefaultClientLimits
    lim.max_idle_total = 256
    lim.max_idle_per_origin = 64
    var c := Client.New(sys.heap, lim)
    defer c.Close()

    n := 32
    ok_cnt := raw.Atomic[int].New(0)
    scope srv := io.Scope() {
        srv.go PoolAcceptLoop(io, sys.heap, &l, &st)
        // Wave 1: hold all 32 requests in flight simultaneously so 32 connections open.
        scope w1 := io.Scope() {
            for _ in 0..n {
                w1.go PoolGetWorker(&c, sys.heap, io, u, &ok_cnt)
            }
            for st.in_flight.Load() < n {
                try io.Sleep(time.Millis(2))
            }
            st.gate.Release(n)
        }
        Assert(ok_cnt.Load() == n)
        Assert(st.accepts.Load() == n)
        Assert(c.ActiveSlotCount() >= n)
        // Count kept idle connections directly across all active slots.
        var kept := 0
        for i in 0..c.LoadedSlotCount() {
            g := c.PoolSlotAt(i).st.Lock(io) else { break }
            if g.Ref().conn.IsSome() {
                kept += 1
            }
            g.Unlock()
        }
        Assert(kept == n)

        // Wave 2: 32 requests must reuse all 32 pooled connections with 0 new accepts.
        ok2 := raw.Atomic[int].New(0)
        scope w2 := io.Scope() {
            st.in_flight.Store(0)
            for _ in 0..n {
                w2.go PoolGetWorker(&c, sys.heap, io, u, &ok2)
            }
            for st.in_flight.Load() < n {
                try io.Sleep(time.Millis(2))
            }
            st.gate.Release(n)
        }
        Assert(ok2.Load() == n)
        Assert(st.accepts.Load() == n)
        srv.Cancel()
    }
}

test "HTTP client pool enforces max_idle_per_origin independently per origin" (sys: &System) {
    io := sys.io
    l1 := try net.Listen(io, "127.0.0.1:0")
    defer l1.Close()
    l2 := try net.Listen(io, "127.0.0.1:0")
    defer l2.Close()
    u1 := try sys.arena.Fmt("http://127.0.0.1:{p}/", (p: l1.Port()))
    u2 := try sys.arena.Fmt("http://127.0.0.1:{p}/", (p: l2.Port()))

    st1 := PoolSrvState(accepts: raw.Atomic[int].New(0), in_flight: raw.Atomic[int].New(0), gate: sync.Semaphore.New(0), want_wait: true)
    st2 := PoolSrvState(accepts: raw.Atomic[int].New(0), in_flight: raw.Atomic[int].New(0), gate: sync.Semaphore.New(0), want_wait: true)

    var lim := DefaultClientLimits
    lim.max_idle_total = 64
    lim.max_idle_per_origin = 4
    var c := Client.New(sys.heap, lim)
    defer c.Close()

    ok1 := raw.Atomic[int].New(0)
    ok2 := raw.Atomic[int].New(0)
    scope srv := io.Scope() {
        srv.go PoolAcceptLoop(io, sys.heap, &l1, &st1)
        srv.go PoolAcceptLoop(io, sys.heap, &l2, &st2)
        scope w := io.Scope() {
            for _ in 0..10 {
                w.go PoolGetWorker(&c, sys.heap, io, u1, &ok1)
                w.go PoolGetWorker(&c, sys.heap, io, u2, &ok2)
            }
            for st1.in_flight.Load() < 10 || st2.in_flight.Load() < 10 {
                try io.Sleep(time.Millis(2))
            }
            st1.gate.Release(10)
            st2.gate.Release(10)
        }
        Assert(ok1.Load() == 10)
        Assert(ok2.Load() == 10)
        var kept := 0
        for i in 0..c.LoadedSlotCount() {
            g := c.PoolSlotAt(i).st.Lock(io) else { break }
            if g.Ref().conn.IsSome() {
                kept += 1
            }
            g.Unlock()
        }
        // At most 4 idle connections kept for origin 1 + 4 for origin 2 = 8.
        Assert(kept == 8)
        srv.Cancel()
    }
}

StreamTakeoverHandler(rec: &StreamReqRec, a: &Arena, io: Io, req: &Request, res: mut Response, link: &Link): Error!void {
    _ = rec
    _ = res
    var body := List[u8].New(a)
    if req.path != "/upgrade" {
        var chunk: [256]u8 = [0; 256]
        for {
            n := try link.ReadBody(io, mut chunk[..])
            if n == 0 {
                break
            }
            for i in 0..n {
                try body.Push(chunk[i])
            }
        }
    }
    t := link.Takeover() else {
        fail Status(code: 500)
    }
    Taken(conn, rest) := t
    if body.Len() > 0 {
        conn.WriteAll(io, "body:".AsBytes()) else {
            conn.Abandon()
            return
        }
        conn.WriteAll(io, body.Done()[..]) else {
            conn.Abandon()
            return
        }
        conn.WriteAll(io, "|".AsBytes()) else {
            conn.Abandon()
            return
        }
    }
    conn.WriteAll(io, "taken:".AsBytes()) else {
        conn.Abandon()
        return
    }
    conn.WriteAll(io, rest) else {
        conn.Abandon()
        return
    }
    conn.Close(io) else {
        conn.Abandon()
    }
}

StreamTakeoverServe(h: &Heap, io: Io, l: &net.Listener, o: &ServerOptions, rec: &StreamReqRec) {
    ServeOn(h, io, l, o, rec, StreamTakeoverHandler) else {}
}

StreamTakeoverExchange(io: Io, addr: str, raw_req: str, want: str) {
    c := net.Dial(io, addr).Must()
    defer c.Close()
    c.WriteAll(io, raw_req.AsBytes()).Must()
    var buf: [256]u8 = [0; 256]
    var n := 0
    for n < buf.Len() {
        k := c.Read(io, mut buf[n..]).Must()
        if k == 0 {
            break
        }
        n += k
    }
    Assert(n == want.AsBytes().Len() && core.BytesEqual(buf[0..n], 0, want.AsBytes()))
}

test "HTTP/1.1 stream_bodies preserves pipelined post-header bytes across Link.Takeover" (sys: &System) {
    io := sys.io
    l := try net.Listen(io, "127.0.0.1:0")
    defer l.Close()
    addr := try sys.arena.Fmt("127.0.0.1:{p}", (p: l.Port()))

    var o := DefaultServerOptions
    o.stream_bodies = true
    rec := NewStreamReqRec(false, false)
    scope srv := io.Scope() {
        srv.go StreamTakeoverServe(sys.heap, io, &l, &o, &rec)
        // Bodiless GET upgrade with pipelined frame bytes in the same TCP write.
        StreamTakeoverExchange(io, addr,
            "GET /upgrade HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\nWS-FRAME-DATA",
            "taken:WS-FRAME-DATA")
        // Content-Length body plus pipelined bytes in the same TCP write.
        StreamTakeoverExchange(io, addr,
            "POST /upgrade-cl HTTP/1.1\r\nHost: x\r\nContent-Length: 5\r\n\r\nhelloAFTER",
            "body:hello|taken:AFTER")
        // Chunked body plus pipelined bytes in the same TCP write.
        StreamTakeoverExchange(io, addr,
            "POST /upgrade-chunked HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n0\r\n\r\nAFTER-CHUNK",
            "body:hello|taken:AFTER-CHUNK")
        srv.Cancel()
    }
}

// ---------------------------------------------------------------------------
// 7. Link.PeerAddr and Link.SetBodyLimit across HTTP/1.1, HTTP/2 and HTTP/3.

const RouteLimitBytes: i64 = 1024

struct PeerCapRec {
    peer_ok: raw.Atomic[int]
    peer_port: raw.Atomic[int]
    read_bytes: raw.Atomic[i64]
    too_large: raw.Atomic[int]
    route_limit: i64
}

NewPeerCapRec(route_limit: i64): PeerCapRec {
    return PeerCapRec(
        peer_ok: raw.Atomic[int].New(0),
        peer_port: raw.Atomic[int].New(0),
        read_bytes: raw.Atomic[i64].New(0),
        too_large: raw.Atomic[int].New(0),
        route_limit: route_limit,
    )
}

PeerCapHandler(rec: &PeerCapRec, a: &Arena, io: Io, req: &Request, res: mut Response, link: &Link): Error!void {
    _ = a
    if p := link.PeerAddr() {
        if !p.v6 && p.ip[0] == 127 && p.ip[1] == 0 && p.ip[2] == 0 && p.ip[3] == 1 {
            rec.peer_ok.Store(1)
            rec.peer_port.Store(int(p.port))
        }
    }
    if req.path == "/tight" {
        link.SetBodyLimit(rec.route_limit)
    } else if req.path == "/zero" {
        link.SetBodyLimit(0)
    } else if req.path == "/clamped" {
        // Raising above ServerOptions.body_bytes clamps to body_bytes.
        link.SetBodyLimit(rec.route_limit * 1024)
    }
    var buf: [4096]u8 = [0; 4096]
    var got: i64 = 0
    for {
        n := link.ReadBody(io, mut buf[..]) else e {
            match e {
                TooLarge {
                    rec.too_large.Store(1)
                    rec.read_bytes.Store(got)
                }
                _ {}
            }
            fail e
        }
        if n == 0 {
            break
        }
        got += i64(n)
        if req.path == "/shrink-after" {
            link.SetBodyLimit(got / 2)
        }
    }
    rec.read_bytes.Store(got)
    res.Status(200)
    try res.Body("ok".AsBytes())
}

PeerCapH3Task(ss: &h3.Session, sex: h3.Exchange, h: &Heap, io: Io, opts: &ServerOptions, active: &sync.Semaphore, budget: &sync.Semaphore, rec: &PeerCapRec) {
    ServeH3Request[PeerCapRec, int](ss, sex, h, h, io, opts, active, budget, rec, none, some(PeerCapHandler), none)
}

test "Link.PeerAddr and Link.SetBodyLimit enforce per-route caps on HTTP/1.1 Content-Length and chunked" (sys: &System) {
    io := sys.io
    l := try net.Listen(io, "127.0.0.1:0")
    defer l.Close()
    addr := try sys.arena.Fmt("127.0.0.1:{p}", (p: l.Port()))
    var opts := DefaultServerOptions
    opts.stream_bodies = true
    opts.body_bytes = 2048
    rec := NewPeerCapRec(RouteLimitBytes)
    var st_ok := 0
    var st_cl_big := 0
    var st_ck_ok := 0
    var st_ck_big := 0
    var st_clamped := 0
    var dial_port := 0
    scope srv := io.Scope() {
        srv.go H2SrvServeTask[PeerCapRec](io, sys.heap, &l, &opts, &rec, PeerCapHandler)
        // Content-Length <= 1024 succeeds and reports loopback peer address + port.
        c1 := try net.Dial(io, addr)
        dial_port = int(c1.LocalAddr().port)
        var payload_ok: [1024]u8 = [b'a'; 1024]
        Assert(SrWriteOk(io, &c1, "POST /tight HTTP/1.1\r\nHost: x\r\nContent-Length: 1024\r\nConnection: close\r\n\r\n".AsBytes()))
        Assert(SrWriteOk(io, &c1, payload_ok[..]))
        st_ok = SrReadStatus(io, &c1, 2)
        c1.Close()
        Assert(rec.peer_ok.Load() == 1)
        Assert(rec.peer_port.Load() == dial_port)
        Assert(rec.read_bytes.Load() == RouteLimitBytes)

        // Content-Length 1500 (> route limit 1024, < server cap 2048) -> immediate 413 with 0 bytes returned.
        rec.too_large.Store(0)
        rec.read_bytes.Store(-1)
        c2 := try net.Dial(io, addr)
        var payload_big: [1500]u8 = [b'b'; 1500]
        Assert(SrWriteOk(io, &c2, "POST /tight HTTP/1.1\r\nHost: x\r\nContent-Length: 1500\r\nConnection: close\r\n\r\n".AsBytes()))
        _ = SrWriteOk(io, &c2, payload_big[..])
        st_cl_big = SrReadStatus(io, &c2, -1)
        c2.Close()
        Assert(rec.too_large.Load() == 1)
        Assert(rec.read_bytes.Load() == 0)

        // Chunked 600 bytes <= 1024 succeeds.
        c3 := try net.Dial(io, addr)
        var ck600: [600]u8 = [b'c'; 600]
        Assert(SrWriteOk(io, &c3, "POST /tight HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n258\r\n".AsBytes()))
        Assert(SrWriteOk(io, &c3, ck600[..]))
        Assert(SrWriteOk(io, &c3, "\r\n0\r\n\r\n".AsBytes()))
        st_ck_ok = SrReadStatus(io, &c3, 2)
        c3.Close()
        Assert(rec.read_bytes.Load() == 600)

        // Chunked 600 + 600 = 1200 > 1024 -> 413 without ever reading past 1024.
        rec.too_large.Store(0)
        rec.read_bytes.Store(-1)
        c4 := try net.Dial(io, addr)
        Assert(SrWriteOk(io, &c4, "POST /tight HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n258\r\n".AsBytes()))
        Assert(SrWriteOk(io, &c4, ck600[..]))
        _ = SrWriteOk(io, &c4, "\r\n258\r\n".AsBytes())
        _ = SrWriteOk(io, &c4, ck600[..])
        _ = SrWriteOk(io, &c4, "\r\n0\r\n\r\n".AsBytes())
        st_ck_big = SrReadStatus(io, &c4, -1)
        c4.Close()
        Assert(rec.too_large.Load() == 1)
        Assert(rec.read_bytes.Load() <= RouteLimitBytes)

        // SetBodyLimit above server cap still clamps to ServerOptions.body_bytes (2048).
        rec.too_large.Store(0)
        c5 := try net.Dial(io, addr)
        var ck1500: [1500]u8 = [b'd'; 1500]
        Assert(SrWriteOk(io, &c5, "POST /clamped HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n5dc\r\n".AsBytes()))
        Assert(SrWriteOk(io, &c5, ck1500[..]))
        _ = SrWriteOk(io, &c5, "\r\n5dc\r\n".AsBytes())
        _ = SrWriteOk(io, &c5, ck1500[..])
        _ = SrWriteOk(io, &c5, "\r\n0\r\n\r\n".AsBytes())
        st_clamped = SrReadStatus(io, &c5, -1)
        c5.Close()
        Assert(rec.too_large.Load() == 1)

        // Exact 1024-byte chunked body under SetBodyLimit(1024) must succeed (200).
        c6 := try net.Dial(io, addr)
        Assert(SrWriteOk(io, &c6, "POST /tight HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n400\r\n".AsBytes()))
        Assert(SrWriteOk(io, &c6, payload_ok[..]))
        Assert(SrWriteOk(io, &c6, "\r\n0\r\n\r\n".AsBytes()))
        Assert(SrReadStatus(io, &c6, 2) == 200)
        c6.Close()
        Assert(rec.read_bytes.Load() == RouteLimitBytes)

        // 1025-byte chunked body under SetBodyLimit(1024) must fail 413.
        rec.too_large.Store(0)
        c7 := try net.Dial(io, addr)
        var b1025: [1025]u8 = [b'e'; 1025]
        Assert(SrWriteOk(io, &c7, "POST /tight HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n401\r\n".AsBytes()))
        _ = SrWriteOk(io, &c7, b1025[..])
        _ = SrWriteOk(io, &c7, "\r\n0\r\n\r\n".AsBytes())
        Assert(SrReadStatus(io, &c7, -1) == 413)
        c7.Close()
        Assert(rec.too_large.Load() == 1)

        // Empty chunked body 0\r\n\r\n under SetBodyLimit(0) must succeed (200).
        c8 := try net.Dial(io, addr)
        Assert(SrWriteOk(io, &c8, "POST /zero HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n0\r\n\r\n".AsBytes()))
        Assert(SrReadStatus(io, &c8, 2) == 200)
        c8.Close()
        Assert(rec.read_bytes.Load() == 0)

        // Post-read SetBodyLimit shrinking below already-read H1 Content-Length bytes must fail 413.
        rec.too_large.Store(0)
        c9 := try net.Dial(io, addr)
        var b100: [100]u8 = [b'f'; 100]
        Assert(SrWriteOk(io, &c9, "POST /shrink-after HTTP/1.1\r\nHost: x\r\nContent-Length: 100\r\nConnection: close\r\n\r\n".AsBytes()))
        Assert(SrWriteOk(io, &c9, b100[..]))
        Assert(SrReadStatus(io, &c9, -1) == 413)
        c9.Close()
        Assert(rec.too_large.Load() == 1)
        srv.Cancel()
    }
    Assert(st_ok == 200)
    Assert(st_cl_big == 413)
    Assert(st_ck_ok == 200)
    Assert(st_ck_big == 413)
    Assert(st_clamped == 413)
}

test "Link.PeerAddr and Link.SetBodyLimit work across HTTP/2 and HTTP/3 streaming requests" (sys: &System) {
    io := sys.io
    // HTTP/2 over loopback TCP: verify PeerAddr and per-route SetBodyLimit(1024) under 1 MiB server cap.
    l := try net.Listen(io, "127.0.0.1:0")
    defer l.Close()
    addr := try sys.arena.Fmt("127.0.0.1:{p}", (p: l.Port()))
    var opts := DefaultServerOptions
    opts.stream_bodies = true
    opts.h2c = true
    opts.body_bytes = 1 << 20
    rec2 := NewPeerCapRec(RouteLimitBytes)
    var h2_ok := 0
    var h2_big := 0
    scope srv := io.Scope() {
        srv.go H2SrvServeTask[PeerCapRec](io, sys.heap, &l, &opts, &rec2, PeerCapHandler)
        box := H2DialClient(sys.heap, io, addr) else {
            Assert(false)
            srv.Cancel()
            return
        }
        defer H2CloseBox(sys.heap, io, box)
        c := box.Ref()
        scope cli := io.Scope() {
            cli.go H2CliDriveTask(io, c)
            cli.go H2CliWriterTask(io, c)
            empty: [0]H2SrvField = []
            // 1024 bytes fits the route limit.
            p1 := fields.Pseudo(method: "POST", scheme: "http", authority: "example.com", path: "/tight")
            s1 := (try c.TryOpen(io, &p1, empty[..], false)) else {
                Assert(false)
                cli.Cancel()
                srv.Cancel()
                return
            }
            var b1024: [1024]u8 = [b'x'; 1024]
            try c.Send(io, s1, b1024[..], true)
            h2_ok = (try c.Head(sys.arena, io, s1)).status
            c.Release(s1)

            // 2048 bytes exceeds the 1024-byte route limit -> 413.
            rec2.too_large.Store(0)
            p2 := fields.Pseudo(method: "POST", scheme: "http", authority: "example.com", path: "/tight")
            s2 := (try c.TryOpen(io, &p2, empty[..], false)) else {
                Assert(false)
                cli.Cancel()
                srv.Cancel()
                return
            }
            var b2048: [2048]u8 = [b'y'; 2048]
            c.Send(io, s2, b2048[..], true) else {}
            h2_big = (try c.Head(sys.arena, io, s2)).status
            c.Release(s2)
            cli.Cancel()
        }
        srv.Cancel()
    }
    Assert(h2_ok == 200)
    Assert(h2_big == 413)
    Assert(rec2.peer_ok.Load() == 1)
    Assert(rec2.peer_port.Load() > 0)
    Assert(rec2.too_large.Load() == 1)
    Assert(rec2.read_bytes.Load() <= RouteLimitBytes)

    // HTTP/3 over pipe.MuxPair: PeerAddr is none on in-memory pipe, SetBodyLimit(1024) enforces 413 under 1 MiB cap.
    h := sys.heap
    a := h.Alloc()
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
    cex := try h3.Exchange.Open(cs.Ref(), io, &p3, empty3[..], false)
    defer cex.Release(cs.Ref())
    try active.Acquire(io, 1)
    sex := try h3.Exchange.Accept(ss.Ref(), io)
    scope s3 := io.Scope() {
        s3.go PeerCapH3Task(ss.Ref(), sex, h, io, &opts, &active, &budget, &rec3)
        var b2048: [2048]u8 = [b'z'; 2048]
        cex.Write(io, b2048[..], true) else {}
        head3 := try cex.Head(sys.arena, io)
        Assert(head3.status == 413)
    }
    Assert(rec3.peer_ok.Load() == 0)
    Assert(rec3.too_large.Load() == 1)
    Assert(rec3.read_bytes.Load() <= RouteLimitBytes)
}
