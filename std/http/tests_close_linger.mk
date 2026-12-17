// Why: a reply on a connection that closes with request body bytes still
// unread must reach the client. Closing a socket with unread input resets the
// connection, and on Windows the reset discards the reply before the client
// reads it; a client that sends the head and the body in separate segments
// (Python's urllib, say) loses an early 401 every time.
//
// What: tests for ServeConnLoop's lingering close over an unfinished streamed
// body (Connection: close, head and body sent apart, the body arriving after
// the reply) and for the overall deadline of the keep-alive drain (a body
// trickled one byte at a time no longer holds the reply back).
//
// How: ServeOn with stream_bodies over live loopback TCP; the handlers
// answer without reading the body; raw net.Dial clients write the head, then
// the body later, and read the status.

import std.net
import std.raw
import std.time

const ClRejectStatus = 401
const ClRounds = 5
const ClBodyGapMs: i64 = 30
const ClReadDelayMs: i64 = 60
const ClTrickleBytes = 60
const ClTrickleGapMs: i64 = 50
const ClDrainLimitMs: i64 = 300
// The reply must come well before the trickled body ends (3 s): within the
// drain limit plus scheduling slack.
const ClReplyByMs: i64 = 1500

struct ClRec {
    calls: raw.Atomic[int]
}

ClRejectHandler(
    rec: &ClRec,
    a: &Arena,
    io: Io,
    req: &Request,
    res: mut Response,
    link: &Link,
): Error!void {
    _ = a
    _ = io
    _ = req
    _ = link
    _ = rec.calls.Add(1)
    res.Status(ClRejectStatus)
}

ClServeTask(io: Io, h: &Heap, l: &net.Listener, o: &ServerOptions, rec: &ClRec) {
    ServeOn(h, io, l, o, rec, ClRejectHandler) else {}
}

// One Connection: close request whose 3-byte body follows the head after a
// pause, so it arrives after the reply; the client reads the reply after it.
ClCloseRound(io: Io, addr: str): int {
    c := net.Dial(io, addr) else return -1
    defer c.Close()
    if !SrWriteOk(
        io,
        &c,
        "POST /reject HTTP/1.1\r\nHost: x\r\nContent-Length: 3\r\nConnection: close\r\n\r\n".AsBytes(),
    ) {
        return -1
    }
    io.Sleep(time.Millis(ClBodyGapMs)) else {}
    if !SrWriteOk(io, &c, "abc".AsBytes()) {
        return -1
    }
    io.Sleep(time.Millis(ClReadDelayMs)) else {}
    return SrReadStatus(io, &c, -1)
}

test "Connection: close reply over an unread streamed body is not reset" (sys: &System) {
    io := sys.io
    l := try net.Listen(io, "127.0.0.1:0")
    defer l.Close()
    addr := try sys.arena.Fmt("127.0.0.1:{p}", (p: l.Port()))
    var opts := DefaultServerOptions
    opts.stream_bodies = true
    rec := ClRec(calls: raw.Atomic[int].New(0))
    var got := 0
    scope srv := io.Scope() {
        srv.go ClServeTask(io, sys.heap, &l, &opts, &rec)
        for _ in 0..ClRounds {
            if ClCloseRound(io, addr) == ClRejectStatus {
                got += 1
            }
        }
        srv.Cancel()
    }
    Assert(got == ClRounds)
    Assert(rec.calls.Load() == ClRounds)
}

test "keep-alive drain of a trickled body ends at request_header" (sys: &System) {
    io := sys.io
    l := try net.Listen(io, "127.0.0.1:0")
    defer l.Close()
    addr := try sys.arena.Fmt("127.0.0.1:{p}", (p: l.Port()))
    var opts := DefaultServerOptions
    opts.stream_bodies = true
    opts.request_header = time.Millis(ClDrainLimitMs)
    rec := ClRec(calls: raw.Atomic[int].New(0))
    var status := 0
    var took_ms: i64 = 0
    scope srv := io.Scope() {
        srv.go ClServeTask(io, sys.heap, &l, &opts, &rec)
        c := try net.Dial(io, addr)
        defer c.Close()
        head := try sys.arena.Fmt(
            "POST /reject HTTP/1.1\r\nHost: x\r\nContent-Length: {n}\r\n\r\n",
            (n: ClTrickleBytes),
        )
        try c.WriteAll(io, head.AsBytes())
        t0 := time.Now(io)
        // One body byte per gap, each followed by a read bounded by that gap:
        // the server's keep-alive drain sees a byte within every read limit.
        for _ in 0..ClTrickleBytes {
            if !SrWriteOk(io, &c, "z".AsBytes()) {
                break
            }
            scope rd := io.Scope() {
                rd.CancelAfter(time.Millis(ClTrickleGapMs))
                status = SrReadStatus(io, &c, -1)
            }
            if status != 0 {
                break
            }
        }
        took_ms = time.Now(io).Since(t0).Nanos() / time.Millis(1).Nanos()
        srv.Cancel()
    }
    Assert(status == ClRejectStatus)
    Assert(took_ms < ClReplyByMs)
}
