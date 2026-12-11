// Why: ServeWith's per-connection loop must honour its byte limits exactly.
// What: a head past 8 KiB read on up to header_bytes, beyond 32 KiB, a
// chunked body of many small chunks over body_bytes, and the heap a body of
// many 1-byte chunks takes through ServeWith and Conn (counted by SwCount).
// How: a simulated Io with a raw peer, so the bytes on the wire are exactly
// the test's. Run by mk test --std=std.http.

import std.core
import std.net
import std.raw
import std.time
import std.url

// SwApp is the cases' context.
struct SwApp {
    n: int
}

// SwEcho answers 200 with the request's body.
SwEcho(c: &SwApp, a: &Arena, io: Io, req: &Request, res: mut Response, link: &Link): Error!void {
    try res.Body(req.body)
}

// SwServeOne accepts one connection and serves it with o.
SwServeOne(io: Io, l: &net.Listener, h: &Heap, o: &ServerOptions) {
    st := l.Accept(io) else {
        return
    }
    conn := st.Conn()
    app := SwApp(n: 0)
    ServeOwned(conn, h, io, o, &app, SwEcho)
}

// SwSendHead writes a request head with an X-Big field of n bytes, then
// the bytes of body; false on a write error.
SwSendHead(io: Io, c: &net.Stream, n: int, chunked: bool): bool {
    pre := if chunked { "POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\nX-Big: " } else { "GET / HTTP/1.1\r\nHost: x\r\nX-Big: " }
    c.WriteAll(io, pre.AsBytes()) else {
        return false
    }
    var xs: [1000]u8 = [120; 1000]
    var left := n
    for left > 0 {
        k := if left > 1000 { 1000 } else { left }
        c.WriteAll(io, xs[0..k]) else {
            return false
        }
        left -= k
    }
    c.WriteAll(io, "\r\n\r\n".AsBytes()) else {
        return false
    }
    return true
}

// SwStatus reads the reply's status code from c: the three digits after
// "HTTP/1.1 ", 0 when the connection ends first or a read fails.
SwStatus(io: Io, c: &net.Stream): int {
    var b: [16]u8 = [0; 16]
    var n := 0
    for n < 12 {
        k := c.Read(io, mut b[n..16]) else {
            return 0
        }
        if k == 0 {
            return 0
        }
        n += k
    }
    return int(b[9] - 48) * 100 + int(b[10] - 48) * 10 + int(b[11] - 48)
}

// SwHeadCase serves one connection with header_bytes limit and sends a
// head with an X-Big field of n bytes: the reply's status.
SwHeadCase(io: Io, h: &Heap, port: str, limit: int, n: int): int {
    l := net.Listen(io, port) else {
        return -1
    }
    var o := DefaultServerOptions
    o.header_bytes = limit
    var code := -1
    scope top := io.Scope() {
        top.go SwServeOne(io, &l, h, &o)
        code = SwHeadClient(io, port, n)
        top.Cancel()
    }
    l.Close()
    return code
}

// SwHeadClient dials port, sends a head with an X-Big field of n bytes and
// reads the reply's status; -1 when the dial fails.
SwHeadClient(io: Io, port: str, n: int): int {
    c := net.Dial(io, port) else {
        return -1
    }
    var code := 0
    if SwSendHead(io, &c, n, false) {
        code = SwStatus(io, &c)
    }
    c.Close()
    return code
}

SwHeads(io: Io, h: &Heap): bool {
    a := SwHeadCase(io, h, "127.0.0.1:7460", 65536, 40000)
    b := SwHeadCase(io, h, "127.0.0.1:7461", 65536, 70000)
    c := SwHeadCase(io, h, "127.0.0.1:7462", 32768, 20000)
    d := SwHeadCase(io, h, "127.0.0.1:7463", 32768, 33000)
    return a == 200 && b == 431 && c == 200 && d == 431
}

test "ServeWith reads a head past 8 KiB and past 32 KiB up to header_bytes, and answers 431 beyond" (sys: &System) {
    Assert(CtSim(sys, 6, SwHeads))
}

// SwChunkCase sends a chunked body of k chunks of four bytes to a server
// whose body_bytes is limit: the reply's status.
SwChunkCase(io: Io, h: &Heap, port: str, limit: int, k: int): int {
    l := net.Listen(io, port) else {
        return -1
    }
    var o := DefaultServerOptions
    o.body_bytes = limit
    var code := -1
    scope top := io.Scope() {
        top.go SwServeOne(io, &l, h, &o)
        code = SwChunkClient(io, port, k)
        top.Cancel()
    }
    l.Close()
    return code
}

// SwChunkClient dials port and sends a chunked body of k chunks of four
// bytes: the reply's status, -1 when the dial fails.
SwChunkClient(io: Io, port: str, k: int): int {
    c := net.Dial(io, port) else {
        return -1
    }
    var ok := SwSendHead(io, &c, 1, true)
    for _ in 0..k {
        if ok {
            c.WriteAll(io, "4\r\nabcd\r\n".AsBytes()) else {
                ok = false
            }
        }
    }
    if ok {
        c.WriteAll(io, "0\r\n\r\n".AsBytes()) else {
            ok = false
        }
    }
    code := SwStatus(io, &c)
    c.Close()
    return code
}

SwChunks(io: Io, h: &Heap): bool {
    // 300 chunks of 4 bytes are 1,200 body bytes (2,700 with framing).
    a := SwChunkCase(io, h, "127.0.0.1:7464", 1000, 300)
    b := SwChunkCase(io, h, "127.0.0.1:7465", 4000, 300)
    return a == 413 && b == 200
}

test "ServeWith answers 413 to a chunked body of many small chunks whose sum passes body_bytes" (sys: &System) {
    Assert(CtSim(sys, 7, SwChunks))
}

// SwCount is a heap over inner that keeps its live bytes and their peak.
struct SwCount {
    inner: *Alloc
    live: raw.Atomic[i64]
    peak: raw.Atomic[i64]
}

const SwCountTable = core.AllocTable(alloc: SwCountAlloc, resize: SwCountResize, free: SwCountFree)

// SwCountAdd adds d to c's live bytes and raises the peak to them.
SwCountAdd(c: &SwCount, d: int) {
    now := c.live.Add(i64(d)) + i64(d)
    for {
        p := c.peak.Load()
        if now <= p || c.peak.Cas(p, now) {
            return
        }
    }
}

SwCountAlloc(ctx: *u8, size: int, align: int): *u8 {
    unsafe "ctx is a live SwCount whose inner allocator outlives it" {
        c := &*raw.PtrCast[u8, SwCount](ctx)
        p := core.AllocBytes(&*c.inner, size, align)
        if !raw.IsNull(p) {
            SwCountAdd(c, size)
        }
        return p
    }
}

SwCountResize(ctx: *u8, p: *u8, old: int, new: int, align: int): bool {
    unsafe "ctx is a live SwCount whose inner allocator outlives it" {
        c := &*raw.PtrCast[u8, SwCount](ctx)
        ok := core.ResizeBytes(&*c.inner, p, old, new, align)
        if ok {
            SwCountAdd(c, new - old)
        }
        return ok
    }
}

SwCountFree(ctx: *u8, p: *u8, size: int, align: int) {
    unsafe "ctx is a live SwCount whose inner allocator outlives it" {
        c := &*raw.PtrCast[u8, SwCount](ctx)
        core.FreeBytes(&*c.inner, p, size, align)
        SwCountAdd(c, -size)
    }
}

// SwPlain answers 200 with no body.
SwPlain(c: &SwApp, a: &Arena, io: Io, req: &Request, res: mut Response): Error!void {
    try res.Body(b"ok")
}

// SwConnOne accepts one connection and serves it with Conn (Serve's loop).
SwConnOne(io: Io, l: &net.Listener, h: &Heap) {
    st := l.Accept(io) else {
        return
    }
    app := SwApp(n: 0)
    Conn(st, h, io, 1 << 20, &app, SwPlain)
}

// SwBytes is the 1-byte chunks one write of SwByteClient sends.
const SwBytes = 1000

// SwByteClient dials port and sends a chunked body of k chunks of one
// byte, SwBytes chunks a write: the reply's status, -1 when the dial fails.
SwByteClient(io: Io, port: str, k: int): int {
    c := net.Dial(io, port) else {
        return -1
    }
    var ok := SwSendHead(io, &c, 1, true)
    var buf: [6 * SwBytes]u8 = [0; 6 * SwBytes]
    one := "1\r\nx\r\n".AsBytes()
    for i in 0..6 * SwBytes {
        buf[i] = one[i % 6]
    }
    for _ in 0..k / SwBytes {
        if ok {
            c.WriteAll(io, &buf) else {
                ok = false
            }
        }
    }
    if ok {
        c.WriteAll(io, "0\r\n\r\n".AsBytes()) else {
            ok = false
        }
    }
    code := SwStatus(io, &c)
    c.Close()
    return code
}

// SwWithCountedHeap runs body with a thread-safe counting Heap over h and
// passes its SwCount so tests can assert peak heap bytes with zero extra unsafe.
SwWithCountedHeap[C](h: &Heap, c: &C, body: fn(&C, &Heap, &SwCount)) {
    var cnt := SwCount(inner: raw.Of(h.Alloc()), live: raw.Atomic[i64].New(0), peak: raw.Atomic[i64].New(0))
    unsafe "cnt outlives the heap made over it: body finishes before cnt leaves scope" {
        ch := core.MakeHeap(raw.PtrCast[SwCount, u8](raw.OfMut(mut cnt)), raw.Of(&SwCountTable))
        body(c, &ch, &cnt)
    }
}

struct SwGrowCtx {
    io: Io
    l: &net.Listener
    port: str
    with: bool
    k: int
    code: &raw.Atomic[int]
    peak: &raw.Atomic[i64]
}

SwGrowBody(ctx: &SwGrowCtx, ch: &Heap, cnt: &SwCount) {
    var o := DefaultServerOptions
    scope top := ctx.io.Scope() {
        if ctx.with {
            top.go SwServeOne(ctx.io, ctx.l, ch, &o)
        } else {
            top.go SwConnOne(ctx.io, ctx.l, ch)
        }
        ctx.code.Store(SwByteClient(ctx.io, ctx.port, ctx.k))
        top.Cancel()
    }
    ctx.peak.Store(cnt.peak.Load())
}

// SwGrowCase serves one connection, with ServeWith (with) or Conn, over a
// heap that counts the server's bytes, and sends k 1-byte chunks: the
// peak of the server's live heap bytes, -1 when the reply is not 200.
SwGrowCase(io: Io, h: &Heap, port: str, with: bool, k: int): int {
    l := net.Listen(io, port) else {
        return -1
    }
    code := raw.Atomic[int].New(-1)
    peak := raw.Atomic[i64].New(0)
    ctx := SwGrowCtx(io: io, l: &l, port: port, with: with, k: k, code: &code, peak: &peak)
    SwWithCountedHeap(h, &ctx, SwGrowBody)
    l.Close()
    return if code.Load() == 200 { Trunc[int](peak.Load()) } else { -1 }
}

// SwGrow: 40,000 1-byte chunks (past two doublings of the body's buffer)
// keep the server's heap peak linear in the body; one chunk more per buffer
// would be about 800 MB.
SwGrow(io: Io, h: &Heap): bool {
    k := 40 * SwBytes
    a := SwGrowCase(io, h, "127.0.0.1:7467", true, k)
    b := SwGrowCase(io, h, "127.0.0.1:7468", false, k)
    return a > k && a < 16 * k && b > k && b < 16 * k
}

test "ServeWith and Serve read a chunked body of many 1-byte chunks with heap use linear in the body" (sys: &System) {
    Assert(CtSim(sys, 9, SwGrow))
}

// SwStallClient dials port, sends a chunked request whose trailer never
// ends, and reads until the connection ends: 0 at its end, -2 on a read
// error (a deadlock under the Sim answers Canceled), -1 when the dial
// fails.
SwStallClient(io: Io, port: str): int {
    c := net.Dial(io, port) else {
        return -1
    }
    c.WriteAll(io, "POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n0\r\nT: v\r\n".AsBytes()) else {
        c.Close()
        return -2
    }
    var b: [64]u8 = [0; 64]
    for {
        k := c.Read(io, mut b) else {
            c.Close()
            return -2
        }
        if k == 0 {
            c.Close()
            return 0
        }
    }
}

// SwStall: a body that stops arriving (here a trailer with no end) ends
// the connection once request_header passes with no byte, at 1 s on the
// Sim's clock.
SwStall(io: Io, h: &Heap): bool {
    l := net.Listen(io, "127.0.0.1:7466") else {
        return false
    }
    var o := DefaultServerOptions
    o.request_header = time.Millis(1000)
    var code := -1
    t0 := time.Now(io)
    scope top := io.Scope() {
        top.go SwServeOne(io, &l, h, &o)
        code = SwStallClient(io, "127.0.0.1:7466")
        top.Cancel()
    }
    took := time.Now(io).Since(t0).Nanos()
    l.Close()
    return code == 0 && took >= 1_000_000_000 && took < 2_000_000_000
}

test "ServeWith closes a connection whose body stops arriving once request_header passes with no byte (FuzzStdHttp_ServeWith's hang)" (sys: &System) {
    Assert(CtSim(sys, 8, SwStall))
}

SwAddrHandler(c: &SwApp, a: &Arena, io: Io, req: &Request, res: mut Response, link: &Link): Error!void {
    _ = c
    _ = io
    _ = req
    _ = link
    _ = a
    try res.Body(b"ephemeral-ok")
}

SwServerTask(srv: &Server, c: &SwApp) {
    o := DefaultServerOptions
    srv.Serve(&o, c, SwAddrHandler) else {}
}

SwBoundTask(h: &Heap, io: Io, bound: &Chan[net.Addr], c: &SwApp) {
    o := DefaultServerOptions
    ServeWithAddr(h, io, "127.0.0.1:0", &o, bound, c, SwAddrHandler) else {}
}

SwBadAddrTask(h: &Heap, io: Io, bound: &Chan[net.Addr], c: &SwApp) {
    o := DefaultServerOptions
    ServeWithAddr(h, io, "not-an-address", &o, bound, c, SwAddrHandler) else {}
}

SwCheckEphemeralGet(h: &Heap, io: Io, port: int): bool {
    var ar := Arena.New(h) else { return false }
    defer ar.Free()
    u_s := ar.Fmt("http://127.0.0.1:{port}/ok", (port)) else { return false }
    pu := url.Parse(&ar, u_s, none) else { return false }
    var no_hs: [0]Header = []
    req := ClientRequest(method: "GET", url: &pu, headers: &no_hs, body: "".AsBytes())
    var c := Client.New(h, DefaultClientLimits)
    defer c.Close()
    rep := c.Fetch(&ar, io, &req) else { return false }
    return rep.status == 200 && CtSame(rep.body, "ephemeral-ok")
}

SwServerEphemeralSim(io: Io, h: &Heap): bool {
    var srv := Server.ListenIn(h, io, "127.0.0.1:0") else { return false }
    defer srv.Close()
    addr := srv.Addr()
    p := srv.Port()
    if p <= 0 || int(addr.port) != p || addr.ip[0] != 127 || addr.ip[3] != 1 {
        return false
    }
    app := SwApp(n: 0)
    var ok := false
    scope sc := io.Scope() {
        sc.go SwServerTask(&srv, &app)
        ok = SwCheckEphemeralGet(h, io, p)
        sc.Cancel()
    }
    return ok
}

SwServeWithAddrSim(io: Io, h: &Heap): bool {
    var bound := Chan[net.Addr].New(h.Alloc(), 1).Must()
    defer bound.FreeEach(h.Alloc(), fn(x: net.Addr) { _ = x })
    app := SwApp(n: 0)
    var ok := false
    scope sc := io.Scope() {
        sc.go SwBoundTask(h, io, &bound, &app)
        addr := bound.Recv(io) else {
            sc.Cancel()
            return false
        }
        ok = addr.port > 0 && addr.ip[0] == 127 && addr.ip[3] == 1 && SwCheckEphemeralGet(h, io, int(addr.port))
        sc.Cancel()
    }
    var bad_ch := Chan[net.Addr].New(h.Alloc(), 1).Must()
    defer bad_ch.FreeEmpty(h.Alloc())
    var closed_on_err := false
    scope bsc := io.Scope() {
        bsc.go SwBadAddrTask(h, io, &bad_ch, &app)
        _ = bad_ch.Recv(io) else e {
            match e {
                Closed { closed_on_err = true }
                _ {}
            }
        }
        bsc.Cancel()
    }
    return ok && closed_on_err
}

test "Server.ListenIn and ServeWithAddr expose ephemeral Addr and Port when binding port 0" (sys: &System) {
    Assert(CtSim(sys, 1, SwServerEphemeralSim))
    Assert(CtSim(sys, 2, SwServeWithAddrSim))

    // Also test synchronous Server.Listen(&System) + Addr()/Port() on OS loopback.
    var srv := Server.Listen(sys, "127.0.0.1:0").Must()
    defer srv.Close()
    addr := srv.Addr()
    p := srv.Port()
    Assert(p > 0 && int(addr.port) == p)
    app := SwApp(n: 0)
    var ok := false
    scope sc := sys.io.Scope() {
        sc.go SwServerTask(&srv, &app)
        ok = SwCheckEphemeralGet(sys.heap, sys.io, p)
        sc.Cancel()
    }
    Assert(ok)
}

// SwBigSizes are reply bodies around the write buffer (4 KiB) and the
// paced piece (64 KiB): a reply of head and body over the buffer and up to
// the piece goes out in one vectored write (link.mk's SendPaced), any
// other through the buffer.
const SwBigSizes: [8]int = [0, 1, 3900, 4096, 35219, 65000, 65536, 70000]

// SwBigClient posts a body of n bytes (byte i is i % 251), which SwEcho
// answers with the same body: true when the reply's head carries
// Content-Length n and exactly n body bytes follow, each the one sent.
SwBigClient(io: Io, a: &Arena, port: str, n: int): bool {
    c := net.Dial(io, port) else {
        return false
    }
    defer c.Close()
    head := a.Fmt("POST / HTTP/1.1\r\nHost: x\r\nContent-Length: {n}\r\n\r\n", (n)) else {
        return false
    }
    var body := a.Slice[u8](n) else {
        return false
    }
    for i in 0..n {
        body[i] = Trunc[u8](i % 251)
    }
    if !CtSend(io, &c, head) {
        return false
    }
    c.WriteAll(io, body[..]) else {
        return false
    }
    want := a.Fmt("Content-Length: {n}\r\n", (n)) else {
        return false
    }
    var got := a.Slice[u8](n + 4096) else {
        return false
    }
    var k := 0
    var hend := -1
    for hend < 0 || k < hend + n {
        if k == got.Len() {
            return false
        }
        r := c.Read(io, mut got[k..got.Len()]) else {
            return false
        }
        if r == 0 {
            return false
        }
        k += r
        if hend < 0 {
            hend = CtHeadEnd(got[0..k])
        }
    }
    hs := str.From(got[0..hend]) else {
        return false
    }
    if k != hend + n || hs.Find(want).IsNone() {
        return false
    }
    for i in 0..n {
        if got[hend + i] != body[i] {
            return false
        }
    }
    return true
}

// SwBig serves one connection for each size of SwBigSizes on a simulated
// port and checks the reply.
SwBig(io: Io, h: &Heap): bool {
    return SwBigOn(io, h, "127.0.0.1:7530")
}

// SwBigOn is SwBig on listen address at: port 0 takes the port the OS
// picks, so a native run needs no fixed port.
SwBigOn(io: Io, h: &Heap, at: str): bool {
    var a := Arena.New(h) else {
        return false
    }
    defer a.Free()
    l := net.Listen(io, at) else {
        return false
    }
    port := a.Fmt("127.0.0.1:{p}", (p: l.Port())) else {
        l.Close()
        return false
    }
    var o := DefaultServerOptions
    var ok := true
    for i in 0..SwBigSizes.Len() {
        scope top := io.Scope() {
            top.go SwServeOne(io, &l, h, &o)
            ok = ok && SwBigClient(io, &a, port, SwBigSizes[i])
            top.Cancel()
        }
    }
    l.Close()
    return ok
}

test "ServeWith sends replies around the write buffer and the paced piece whole: head, Content-Length and every body byte" (sys: &System) {
    for seed in 1..4 {
        Assert(CtSim(sys, Cast[u64](seed), SwBig))
    }
    // Natively a reply between the two goes out in one WSASend or sendmsg
    // of head and body (net.Conn.WriteVectored), which std.sim answers
    // through its send entry instead.
    Assert(SwBigOn(sys.io, sys.heap, "127.0.0.1:0"))
}
