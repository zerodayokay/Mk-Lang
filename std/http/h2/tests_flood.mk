// Why: a peer that repeats any frame the engine answers or discards for free
// (inline 431, 501 and 413 statuses, unknown frames, PING and SETTINGS ACKs,
// GOAWAY, WINDOW_UPDATE, HEADERS or empty DATA on a reset stream, PUSH_PROMISE,
// interim 1xx heads) must be cut off with ENHANCE_YOUR_CALM (RFC 9113 10.5).
//
// What: flood tests for the server and client engines in std.http.h2, one
// per frame kind, and interim-head tests for the client.
//
// How: a scripted peer floods over a pipe.ConnPair while the test task reads
// the engine's frames until a GOAWAY(ENHANCE_YOUR_CALM) or the end of the
// connection; floods send several times the budget so the refill over the
// run does not matter.

import std.core
import std.http.fields
import std.net
import std.net.pipe

// Floods a client peer sends a server.
const SrvFlood431End = 0
const SrvFlood431Open = 1
const SrvFlood501End = 2
const SrvFlood501Open = 3
const SrvFlood413LengthEnd = 4
const SrvFlood413LengthOpen = 5
const SrvFlood413Data = 6
const SrvFloodUnknown = 7
const SrvFloodPingAck = 8
const SrvFloodSettingsAck = 9
const SrvFloodGoaway = 10
const SrvFloodUpdateReset = 11
const SrvFloodUpdateClosed = 12
const SrvFloodHeadersReset = 13
const SrvFloodEmptyDataReset = 14

// Floods a server peer sends a client.
const CliFloodUnknown = 0
const CliFloodPingAck = 1
const CliFloodSettingsAck = 2
const CliFloodGoaway = 3
const CliFloodPushPromise = 4
const CliFloodHeadersReset = 5

FloodControlCount(): int {
    return 2 * ControlBudget + 100
}

FloodResetCount(): int {
    return 3 * ResetBudget
}

// Encodes pairs with a fresh encoder, so resending the block keeps the
// receiver's dynamic table in step.
FloodBlock(a: &Alloc, pairs: [](name: str, val: str)): HeapList[u8] from a {
    var enc := fields.Encoder.New(a, fields.DefaultTableBytes, true).Must()
    defer enc.Free(a)
    return TestEncodeHeaders(a, mut enc, pairs)
}

// Reads frames until a GOAWAY(ENHANCE_YOUR_CALM), returning false at the end
// of the connection or on an error.
FloodSawCalm(a: &Alloc, io: Io, peer: &net.Conn): bool {
    for {
        rf := TestReadFrame(a, io, peer) else {
            return false
        }
        tf := rf else {
            return false
        }
        var calm := false
        if tf.kind == TypeGoaway && tf.payload.Len() >= 8 {
            calm = TestBeU32(tf.payload.Items()[4..8]) == EnhanceYourCalm
        }
        tf.Free(a)
        if calm {
            return true
        }
    }
}

FloodRepeat(io: Io, peer: &net.Conn, n: int, kind: u8, flags: u8, stream: u32, payload: []u8) {
    for _ in 0..n {
        TestSendRawFrame(io, peer, kind, flags, stream, payload) else {
            return
        }
    }
}

// Sends n requests on streams 1, 3, 5, ... with block, each followed by
// body when body is not empty.
FloodRequests(io: Io, peer: &net.Conn, n: int, block: []u8, end: bool, body: []u8) {
    flags := if end { FlagEndHeaders | FlagEndStream } else { FlagEndHeaders }
    for i in 0..n {
        sid := Trunc[u32](1 + i * 2)
        TestSendRawFrame(io, peer, TypeHeaders, flags, sid, block) else {
            return
        }
        if body.Len() > 0 {
            TestSendRawFrame(io, peer, TypeData, 0, sid, body) else {
                return
            }
        }
    }
}

// Encodes a GET whose head decodes past FloodHeaderLimits; after the first
// block, enc sends the large field as one index into the dynamic table.
FloodBigHead(a: &Alloc, enc: mut fields.Encoder): HeapList[u8] from a {
    var big: [1100]u8 = [0x61; 1100]
    var pairs: [5](name: str, val: str) = [
        (name: ":method", val: "GET"),
        (name: ":scheme", val: "https"),
        (name: ":authority", val: "example.com"),
        (name: ":path", val: "/431"),
        (name: "x-big", val: str.From(&big).Must()),
    ]
    return TestEncodeHeaders(a, enc, &pairs)
}

// Sends n requests on streams 1, 3, 5, ... whose heads are over
// FloodHeaderLimits.
FloodBigHeads(a: &Alloc, io: Io, peer: &net.Conn, n: int, end: bool) {
    var enc := fields.Encoder.New(a, fields.DefaultTableBytes, true).Must()
    defer enc.Free(a)
    flags := if end { FlagEndHeaders | FlagEndStream } else { FlagEndHeaders }
    for i in 0..n {
        var blk := FloodBigHead(a, mut enc)
        defer blk.Free(a)
        TestSendRawFrame(io, peer, TypeHeaders, flags, Trunc[u32](1 + i * 2), blk.Items()) else {
            return
        }
    }
}

// Opens stream 1 without ending it, with a head over FloodHeaderLimits, so
// the server answers 431 and resets the stream itself.
FloodOpenAndReset(a: &Alloc, io: Io, peer: &net.Conn): bool {
    var enc := fields.Encoder.New(a, fields.DefaultTableBytes, true).Must()
    defer enc.Free(a)
    var blk := FloodBigHead(a, mut enc)
    defer blk.Free(a)
    TestSendRawFrame(io, peer, TypeHeaders, FlagEndHeaders, 1, blk.Items()) else {
        return false
    }
    return true
}

// Sends requests whose DATA overflows FloodBodyLimits one at a time, each
// after the server reset the one before, so no stream is refused.
FloodPaced413(a: &Alloc, io: Io, peer: &net.Conn): bool {
    var pairs: [4](name: str, val: str) = [
        (name: ":method", val: "POST"),
        (name: ":scheme", val: "https"),
        (name: ":authority", val: "example.com"),
        (name: ":path", val: "/413"),
    ]
    var blk := FloodBlock(a, &pairs)
    defer blk.Free(a)
    var over: [17]u8 = [0x41; 17]
    for i in 0..FloodResetCount() {
        sid := Trunc[u32](1 + i * 2)
        TestSendRawFrame(io, peer, TypeHeaders, FlagEndHeaders, sid, blk.Items()) else {
            return false
        }
        TestSendRawFrame(io, peer, TypeData, 0, sid, &over) else {
            return false
        }
        for {
            rf := TestReadFrame(a, io, peer) else {
                return false
            }
            tf := rf else {
                return false
            }
            is_rst := tf.kind == TypeRstStream && tf.stream == sid
            is_goaway := tf.kind == TypeGoaway && tf.payload.Len() >= 8
            calm := is_goaway && TestBeU32(tf.payload.Items()[4..8]) == EnhanceYourCalm
            tf.Free(a)
            if is_goaway {
                return calm
            }
            if is_rst {
                break
            }
        }
    }
    return false
}

FloodServerPeer(io: Io, h: &Heap, peer: &net.Conn, kind: int) {
    a := h.Alloc()
    var empty: [0]u8 = []
    controls := FloodControlCount()
    resets := FloodResetCount()
    if kind == SrvFlood431End || kind == SrvFlood431Open {
        FloodBigHeads(a, io, peer, resets, kind == SrvFlood431End)
    } else if kind == SrvFlood501End || kind == SrvFlood501Open {
        var pairs: [2](name: str, val: str) = [
            (name: ":method", val: "CONNECT"),
            (name: ":authority", val: "example.com:443"),
        ]
        var blk := FloodBlock(a, &pairs)
        defer blk.Free(a)
        FloodRequests(io, peer, resets, blk.Items(), kind == SrvFlood501End, &empty)
    } else if kind == SrvFlood413LengthEnd || kind == SrvFlood413LengthOpen {
        var pairs: [5](name: str, val: str) = [
            (name: ":method", val: "POST"),
            (name: ":scheme", val: "https"),
            (name: ":authority", val: "example.com"),
            (name: ":path", val: "/413"),
            (name: "content-length", val: "100"),
        ]
        var blk := FloodBlock(a, &pairs)
        defer blk.Free(a)
        FloodRequests(io, peer, resets, blk.Items(), kind == SrvFlood413LengthEnd, &empty)
    } else if kind == SrvFloodUnknown {
        FloodRepeat(io, peer, controls, 0xFA, 0, 0, &empty)
    } else if kind == SrvFloodPingAck {
        var p8: [8]u8 = [0; 8]
        FloodRepeat(io, peer, controls, TypePing, FlagAck, 0, &p8)
    } else if kind == SrvFloodSettingsAck {
        FloodRepeat(io, peer, controls, TypeSettings, FlagAck, 0, &empty)
    } else if kind == SrvFloodGoaway {
        var gp: [8]u8 = [0; 8]
        FloodRepeat(io, peer, controls, TypeGoaway, 0, 0, &gp)
    } else if kind == SrvFloodUpdateReset {
        if FloodOpenAndReset(a, io, peer) {
            var inc: [4]u8 = [0, 0, 0, 1]
            FloodRepeat(io, peer, controls, TypeWindowUpdate, 0, 1, &inc)
        }
    } else if kind == SrvFloodUpdateClosed {
        var inc: [4]u8 = [0, 0, 0, 1]
        FloodRepeat(io, peer, controls, TypeWindowUpdate, 0, 1, &inc)
    } else if kind == SrvFloodHeadersReset {
        if FloodOpenAndReset(a, io, peer) {
            var pairs: [1](name: str, val: str) = [(name: "x-trailer", val: "1")]
            var blk := FloodBlock(a, &pairs)
            defer blk.Free(a)
            FloodRepeat(io, peer, controls, TypeHeaders, FlagEndHeaders | FlagEndStream, 1, blk.Items())
        }
    } else if kind == SrvFloodEmptyDataReset {
        if FloodOpenAndReset(a, io, peer) {
            FloodRepeat(io, peer, controls, TypeData, FlagEndStream, 1, &empty)
        }
    }
}

FloodEchoTask(io: Io, conn: &Conn, st: &Mutex[TestEchoSink]) {
    conn.Serve(io, st, TestEchoDeliver) else {}
}

// Sends GET on stream 1 and reads frames until its response ends.
FloodFinishOneRequest(a: &Alloc, io: Io, peer: &net.Conn) {
    {
        var blk := TestEncodeSimpleGet(a, "/done")
        defer blk.Free(a)
        TestSendRawFrame(io, peer, TypeHeaders, FlagEndHeaders | FlagEndStream, 1, blk.Items()).Must()
    }
    for {
        tf := TestReadFrame(a, io, peer).Must().Must()
        done := tf.stream == 1 && (tf.flags & FlagEndStream) != 0 && (tf.kind == TypeHeaders || tf.kind == TypeData)
        tf.Free(a)
        if done {
            return
        }
    }
}

// Runs one flood against a server and reports whether it sent
// GOAWAY(ENHANCE_YOUR_CALM).
RunServerFlood(sys: &System, lim: Limits, kind: int): bool {
    a := sys.heap.Alloc()
    (a: srv_c, b: cli_c) := pipe.ConnPair(sys.heap, 65536).Must()
    var empty: [0]u8 = []
    srv_box := Conn.Server(sys.heap, sys.io, srv_c, lim, &empty).Must()
    sink := Mutex[TestEchoSink].New(TestEchoSink(reqs: 0))
    var calm := false
    scope s := sys.io.Scope() {
        s.CancelAfter(core.DurationOf(5_000_000_000))
        s.go FloodEchoTask(sys.io, srv_box.Ref(), &sink)
        s.go TestWriterTask(sys.io, srv_box.Ref())
        TestSendClientPreface(sys.io, &cli_c)
        if kind == SrvFlood413Data {
            calm = FloodPaced413(a, sys.io, &cli_c)
        } else {
            if kind == SrvFloodUpdateClosed {
                FloodFinishOneRequest(a, sys.io, &cli_c)
            }
            s.go FloodServerPeer(sys.io, sys.heap, &cli_c, kind)
            calm = FloodSawCalm(a, sys.io, &cli_c)
        }
        s.Cancel()
    }
    cli_c.Abandon()
    srv_box.Take(a).Abandon()
    _ = sink.Into()
    return calm
}

FloodHeaderLimits(): Limits {
    var lim := TestDefaultLimits()
    lim.header_bytes = 1024
    return lim
}

FloodBodyLimits(): Limits {
    var lim := TestDefaultLimits()
    lim.body_bytes = 16
    return lim
}

test "H2 server cuts off a flood of 431 responses, with and without END_STREAM" (sys: &System) {
    Assert(RunServerFlood(sys, FloodHeaderLimits(), SrvFlood431End))
    Assert(RunServerFlood(sys, FloodHeaderLimits(), SrvFlood431Open))
}

test "H2 server cuts off a flood of 501 responses to CONNECT, with and without END_STREAM" (sys: &System) {
    Assert(RunServerFlood(sys, TestDefaultLimits(), SrvFlood501End))
    Assert(RunServerFlood(sys, TestDefaultLimits(), SrvFlood501Open))
}

test "H2 server cuts off a flood of 413 responses to an oversized content-length, with and without END_STREAM" (sys: &System) {
    Assert(RunServerFlood(sys, FloodBodyLimits(), SrvFlood413LengthEnd))
    Assert(RunServerFlood(sys, FloodBodyLimits(), SrvFlood413LengthOpen))
}

test "H2 server cuts off a flood of 413 responses to oversized DATA" (sys: &System) {
    Assert(RunServerFlood(sys, FloodBodyLimits(), SrvFlood413Data))
}

test "H2 server cuts off a flood of unknown frames" (sys: &System) {
    Assert(RunServerFlood(sys, TestDefaultLimits(), SrvFloodUnknown))
}

test "H2 server cuts off a flood of unsolicited PING ACKs" (sys: &System) {
    Assert(RunServerFlood(sys, TestDefaultLimits(), SrvFloodPingAck))
}

test "H2 server cuts off a flood of unsolicited SETTINGS ACKs" (sys: &System) {
    Assert(RunServerFlood(sys, TestDefaultLimits(), SrvFloodSettingsAck))
}

test "H2 server cuts off a flood of GOAWAY frames" (sys: &System) {
    Assert(RunServerFlood(sys, TestDefaultLimits(), SrvFloodGoaway))
}

test "H2 server cuts off a flood of WINDOW_UPDATEs on a stream it reset" (sys: &System) {
    Assert(RunServerFlood(sys, FloodHeaderLimits(), SrvFloodUpdateReset))
}

test "H2 server cuts off a flood of WINDOW_UPDATEs on a finished stream" (sys: &System) {
    Assert(RunServerFlood(sys, TestDefaultLimits(), SrvFloodUpdateClosed))
}

test "H2 server cuts off a flood of HEADERS on a stream it reset" (sys: &System) {
    Assert(RunServerFlood(sys, FloodHeaderLimits(), SrvFloodHeadersReset))
}

test "H2 server cuts off a flood of empty END_STREAM DATA on a stream it reset" (sys: &System) {
    Assert(RunServerFlood(sys, FloodHeaderLimits(), SrvFloodEmptyDataReset))
}

// Waits until the client has sent the HEADERS of stream 1, and for
// CliFloodHeadersReset also stream 3 and the reset of stream 1.
FloodAwaitClient(a: &Alloc, io: Io, peer: &net.Conn, kind: int): bool {
    var saw1 := false
    var saw3 := kind != CliFloodHeadersReset
    var saw_rst := kind != CliFloodHeadersReset
    for !saw1 || !saw3 || !saw_rst {
        rf := TestReadFrame(a, io, peer) else {
            return false
        }
        tf := rf else {
            return false
        }
        if tf.kind == TypeHeaders && tf.stream == 1 {
            saw1 = true
        } else if tf.kind == TypeHeaders && tf.stream == 3 {
            saw3 = true
        } else if tf.kind == TypeRstStream && tf.stream == 1 {
            saw_rst = true
        }
        tf.Free(a)
    }
    return true
}

FloodClientPeer(io: Io, h: &Heap, peer: &net.Conn, kind: int, calm: &Mutex[bool]) {
    a := h.Alloc()
    var empty: [0]u8 = []
    if kind == CliFloodPushPromise {
        // No SETTINGS ACK: a PUSH_PROMISE stays valid until one arrives.
        var pref: [24]u8 = [0; 24]
        ok := TestReadExact(io, peer, mut pref) else {
            return
        }
        if !ok {
            return
        }
        rf := TestReadFrame(a, io, peer) else {
            return
        }
        f0 := rf else {
            return
        }
        f0.Free(a)
        TestSendPeerSettings(io, peer, 65535, 16)
    } else {
        TestHandshakePeer(a, io, peer, 65535, 16)
    }
    if !FloodAwaitClient(a, io, peer, kind) {
        return
    }
    controls := FloodControlCount()
    if kind == CliFloodUnknown {
        FloodRepeat(io, peer, controls, 0xFA, 0, 0, &empty)
    } else if kind == CliFloodPingAck {
        var p8: [8]u8 = [0; 8]
        FloodRepeat(io, peer, controls, TypePing, FlagAck, 0, &p8)
    } else if kind == CliFloodSettingsAck {
        FloodRepeat(io, peer, controls, TypeSettings, FlagAck, 0, &empty)
    } else if kind == CliFloodGoaway {
        var gp: [8]u8 = [0, 0, 0, 1, 0, 0, 0, 0]
        FloodRepeat(io, peer, controls, TypeGoaway, 0, 0, &gp)
    } else if kind == CliFloodPushPromise {
        for i in 0..FloodResetCount() {
            var pp: [5]u8 = [0, 0, 0, 0, 0x82]
            PutBeU32(mut pp[0..4], Trunc[u32](2 + i * 2))
            TestSendRawFrame(io, peer, TypePushPromise, FlagEndHeaders, 1, &pp) else {
                break
            }
        }
    } else if kind == CliFloodHeadersReset {
        var pairs: [1](name: str, val: str) = [(name: ":status", val: "200")]
        var blk := FloodBlock(a, &pairs)
        defer blk.Free(a)
        FloodRepeat(io, peer, controls, TypeHeaders, FlagEndHeaders, 1, blk.Items())
    }
    saw := FloodSawCalm(a, io, peer)
    var g := calm.Lock(io.NoCancel()).Must()
    *g.Mut() = saw
    g.Unlock()
}

// Runs one flood against a client and reports whether it sent
// GOAWAY(ENHANCE_YOUR_CALM).
RunClientFlood(sys: &System, kind: int): bool {
    a := sys.heap.Alloc()
    (a: srv_conn, b: cli_conn) := pipe.ConnPair(sys.heap, 65536).Must()
    cli_box := Conn.Client(sys.heap, sys.io, cli_conn, TestDefaultLimits()).Must()
    cli := cli_box.Ref()
    calm := Mutex[bool].New(false)
    scope s := sys.io.Scope() {
        s.CancelAfter(core.DurationOf(5_000_000_000))
        s.go FloodClientPeer(sys.io, sys.heap, &srv_conn, kind, &calm)
        p := fields.Pseudo(method: "GET", scheme: "http", authority: "example.com", path: "/flood")
        var hs: [0]TestField = []
        var ar := Arena.New(sys.heap).Must()
        defer ar.Free()
        var empty_fv: [0]fields.FieldView = []
        s1 := cli.TryOpen(sys.io, &p, &hs, true).Must().Must()
        if kind == CliFloodHeadersReset {
            s3 := cli.TryOpen(sys.io, &p, &hs, true).Must().Must()
            cli.Release(s1)
            _ = cli.Head(&ar, sys.io, s3) else {
                (status: 0, list: empty_fv[..], content_length: none)
            }
            cli.Release(s3)
        } else {
            _ = cli.Head(&ar, sys.io, s1) else {
                (status: 0, list: empty_fv[..], content_length: none)
            }
            cli.Release(s1)
        }
    }
    srv_conn.Abandon()
    cli_box.Take(a).Abandon()
    return calm.Into()
}

test "H2 client cuts off a flood of unknown frames" (sys: &System) {
    Assert(RunClientFlood(sys, CliFloodUnknown))
}

test "H2 client cuts off a flood of unsolicited PING ACKs" (sys: &System) {
    Assert(RunClientFlood(sys, CliFloodPingAck))
}

test "H2 client cuts off a flood of unsolicited SETTINGS ACKs" (sys: &System) {
    Assert(RunClientFlood(sys, CliFloodSettingsAck))
}

test "H2 client cuts off a flood of GOAWAY frames" (sys: &System) {
    Assert(RunClientFlood(sys, CliFloodGoaway))
}

test "H2 client cuts off a flood of PUSH_PROMISEs sent before its SETTINGS are acknowledged" (sys: &System) {
    Assert(RunClientFlood(sys, CliFloodPushPromise))
}

test "H2 client cuts off a flood of HEADERS on a stream it reset" (sys: &System) {
    Assert(RunClientFlood(sys, CliFloodHeadersReset))
}

// Answers two requests, the first after `first` interim 103 heads and the
// second after `second`, then reads until the connection ends.
InterimPeer(io: Io, h: &Heap, peer: &net.Conn, first: int, second: int) {
    a := h.Alloc()
    TestHandshakePeer(a, io, peer, 65535, 16)
    var enc := fields.Encoder.New(a, 4096, true).Must()
    defer enc.Free(a)
    var served := 0
    for {
        rf := TestReadFrame(a, io, peer) else {
            return
        }
        tf := rf else {
            return
        }
        sid := tf.stream
        is_hdr := tf.kind == TypeHeaders
        tf.Free(a)
        if is_hdr && served < 2 {
            n := if served == 0 { first } else { second }
            served += 1
            for _ in 0..n {
                var p103: [1](name: str, val: str) = [(name: ":status", val: "103")]
                b103 := TestEncodeHeaders(a, mut enc, &p103)
                TestSendRawFrame(io, peer, TypeHeaders, FlagEndHeaders, sid, b103.Items()) else {
                    b103.Free(a)
                    return
                }
                b103.Free(a)
            }
            var p200: [1](name: str, val: str) = [(name: ":status", val: "200")]
            b200 := TestEncodeHeaders(a, mut enc, &p200)
            TestSendRawFrame(io, peer, TypeHeaders, FlagEndHeaders | FlagEndStream, sid, b200.Items()) else {
                b200.Free(a)
                return
            }
            b200.Free(a)
        }
    }
}

// The final status of one request: -1 for BadField, -2 for another error.
InterimHead(cli: &Conn, h: &Heap, io: Io): int {
    p := fields.Pseudo(method: "GET", scheme: "http", authority: "example.com", path: "/1xx")
    var hs: [0]TestField = []
    sr := cli.TryOpen(io, &p, &hs, true).Must().Must()
    var ar := Arena.New(h).Must()
    defer ar.Free()
    var code := 0
    var empty_fv: [0]fields.FieldView = []
    res := cli.Head(&ar, io, sr) else e {
        code = match e {
            BadField { -1 }
            _ { -2 }
        }
        (status: 0, list: empty_fv[..], content_length: none)
    }
    cli.Release(sr)
    if code != 0 {
        return code
    }
    return res.status
}

// Runs two requests in turn on a client with one stream slot, so the second
// reuses the first one's slot.
RunInterim(sys: &System, first: int, second: int): (a: int, b: int) {
    a := sys.heap.Alloc()
    (a: srv_conn, b: cli_conn) := pipe.ConnPair(sys.heap, 65536).Must()
    var lim := TestDefaultLimits()
    lim.streams = 1
    cli_box := Conn.Client(sys.heap, sys.io, cli_conn, lim).Must()
    cli := cli_box.Ref()
    var r1 := 0
    var r2 := 0
    scope s := sys.io.Scope() {
        s.CancelAfter(core.DurationOf(5_000_000_000))
        s.go InterimPeer(sys.io, sys.heap, &srv_conn, first, second)
        r1 = InterimHead(cli, sys.heap, sys.io)
        r2 = InterimHead(cli, sys.heap, sys.io)
        s.Cancel()
    }
    srv_conn.Abandon()
    cli_box.Take(a).Abandon()
    return (a: r1, b: r2)
}

test "H2 client takes 5 interim heads before the final one, counting each stream from zero" (sys: &System) {
    (a: r1, b: r2) := RunInterim(sys, 5, 3)
    Assert(r1 == 200 && r2 == 200)
}

test "H2 client fails a response with a sixth interim head and keeps the connection" (sys: &System) {
    (a: r1, b: r2) := RunInterim(sys, 6, 0)
    Assert(r1 == -1 && r2 == 200)
}
