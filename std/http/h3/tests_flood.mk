// Why: a peer that repeats frames or streams the session discards for free
// (frames on the control stream after SETTINGS, unknown frames and empty
// DATA on request streams, unknown unidirectional stream types, interim 1xx
// heads) must be cut off (RFC 9114 10.5), and cancelling a stream must never
// wait on the QPACK decoder stream.
//
// What: flood tests for Session and Exchange on both sides, interim-head
// tests for the client, and cancellation tests over a full decoder stream.
//
// How: a raw net.Mux peer from std.net.pipe writes each flood in one batch
// of several times the budget, so the refill over the run does not matter;
// the cancellation tests fill the decoder stream to the pipe's capacity and
// check that each cancelling call returns before a watchdog task drains it.

import hf = std.http.fields
import std.net
import std.net.pipe
import std.time

const FloodFrames = 2500

// Appends n frames of kind with payload after prefix.
H3FloodFrames(a: &Alloc, prefix: []u8, kind: u64, payload: []u8, n: int): HeapList[u8] from a {
    var out := HeapList[u8].New(a)
    out.Extend(a, prefix).Must()
    var hdr: [16]u8 = [0; 16]
    hl := WriteFrameHeader(mut hdr, kind, Cast[u64](payload.Len()))
    for _ in 0..n {
        out.Extend(a, hdr[0..hl]).Must()
        out.Extend(a, payload).Must()
    }
    return out
}

// Appends a HEADERS frame with the static-only QPACK section of pairs.
H3AppendHeaders(a: &Alloc, out: mut HeapList[u8], pairs: [](name: str, value: str)) {
    var sec: [512]u8 = [0; 512]
    slen := EncodeRawSection(mut sec[16..], pairs)
    hlen := 1 + VarintLen(Cast[u64](slen))
    start := 16 - hlen
    _ = WriteFrameHeader(mut sec[start..16], FrameHeaders, Cast[u64](slen))
    out.Extend(a, sec[start..16 + slen]).Must()
}

// Opens a control stream on peer, sends SETTINGS and FloodFrames frames of
// kind, and expects s to fail the connection with H3_EXCESSIVE_LOAD.
H3FloodControl(s: &Session, io: Io, peer: &net.Mux, kind: u64, payload: []u8): Error!void {
    a := s.heap.Alloc()
    u := (try peer.Open(io, true, true)).Must()
    defer peer.Release(u)
    var pre: [3]u8 = [0x00, 0x04, 0x00]
    var buf := H3FloodFrames(a, &pre, kind, payload, FloodFrames)
    defer buf.Free(a)
    try peer.Write(io, &u, buf.Items(), false)
    AssertPollFatal(s, io, H3ExcessiveLoad)
}

test "RFC 9114 10.5: a flood of frames on the control stream is a connection H3_EXCESSIVE_LOAD" (sys: &System) {
    var none_: [0]u8 = []
    var zero: [1]u8 = [0x00]
    // (server side, frame type, payload)
    for at_server in [false, true] {
        for kind in [u64(0x21), FrameGoaway, FrameMaxPushId] {
            if kind == FrameMaxPushId && !at_server {
                continue
            }
            payload := if kind == u64(0x21) { none_[..] } else { zero[..] }
            (client: cm, server: sm) := try pipe.MuxPair(sys.heap, 16384)
            defer cm.Abandon()
            defer sm.Abandon()
            if at_server {
                ss := try Session.Server(sys.heap, sys.io, &sm, 4096)
                defer ss.Free(sys.heap.Alloc())
                try H3FloodControl(ss.Ref(), sys.io, &cm, kind, payload)
            } else {
                cs := try Session.Client(sys.heap, sys.io, &cm, 4096)
                defer cs.Free(sys.heap.Alloc())
                try H3FloodControl(cs.Ref(), sys.io, &sm, kind, payload)
            }
        }
    }
}

test "RFC 9114 10.5: a flood of unknown unidirectional stream types is a connection H3_EXCESSIVE_LOAD" (sys: &System) {
    (client: cm, server: sm) := try pipe.MuxPairWith(sys.heap, 64, 4000, 64)
    defer cm.Abandon()
    defer sm.Abandon()
    cs := try Session.Client(sys.heap, sys.io, &cm, 4096)
    defer cs.Free(sys.heap.Alloc())
    var t: [1]u8 = [0x21]
    for _ in 0..FloodFrames {
        u := (try sm.Open(sys.io, true, true)).Must()
        sm.Write(sys.io, &u, &t, false).Must()
        sm.Release(u)
    }
    AssertPollFatal(cs.Ref(), sys.io, H3ExcessiveLoad)
}

test "RFC 9114 10.5: a flood of unknown frames on a request stream is a connection H3_EXCESSIVE_LOAD" (sys: &System) {
    a := sys.heap.Alloc()
    var empty: [0]u8 = []
    var get: [4](name: str, value: str) = [
        (name: ":method", value: "GET"),
        (name: ":scheme", value: "https"),
        (name: ":authority", value: "example.com"),
        (name: ":path", value: "/"),
    ]
    (client: cm, server: sm) := try pipe.MuxPair(sys.heap, 16384)
    defer cm.Abandon()
    defer sm.Abandon()
    ss := try Session.Server(sys.heap, sys.io, &sm, 4096)
    defer ss.Free(sys.heap.Alloc())
    b := (try cm.Open(sys.io, false, true)).Must()
    defer cm.Release(b)
    var req := H3FloodFrames(a, &empty, 0x21, &empty, FloodFrames)
    defer req.Free(a)
    H3AppendHeaders(a, mut req, &get)
    try cm.Write(sys.io, &b, req.Items(), true)
    sex := try Exchange.Accept(ss.Ref(), sys.io)
    defer sex.Release(ss.Ref())
    var fb := hf.FieldBlock.New(sys.heap.Alloc())
    defer fb.Free(sys.heap.Alloc())
    AssertReqViolation(&sex, sys.io, mut fb, H3ExcessiveLoad, true)
}

test "RFC 9114 10.5: a flood of unknown frames on a response stream is a connection H3_EXCESSIVE_LOAD" (sys: &System) {
    a := sys.heap.Alloc()
    var empty: [0]u8 = []
    var ok: [1](name: str, value: str) = [(name: ":status", value: "200")]
    (client: cm, server: sm) := try pipe.MuxPair(sys.heap, 16384)
    defer cm.Abandon()
    defer sm.Abandon()
    cs := try Session.Client(sys.heap, sys.io, &cm, 4096)
    defer cs.Free(sys.heap.Alloc())
    p := hf.Pseudo(method: "GET", scheme: "https", authority: "example.com", path: "/")
    var no_kv: [0]Kv = []
    cex := try Exchange.Open(cs.Ref(), sys.io, &p, &no_kv, true)
    defer cex.Release(cs.Ref())
    srv := (try sm.Accept(sys.io, false, true)).Must()
    defer sm.Release(srv)
    var resp := H3FloodFrames(a, &empty, 0x21, &empty, FloodFrames)
    defer resp.Free(a)
    H3AppendHeaders(a, mut resp, &ok)
    try sm.Write(sys.io, &srv, resp.Items(), true)
    AssertHeadViolation(&cex, sys.arena, sys.io, H3ExcessiveLoad, true)
}

// Expects ex.Read to fail the connection with H3_EXCESSIVE_LOAD, after
// reading at most the bytes of one DATA frame.
H3AssertReadFlood(ex: &Exchange, io: Io) {
    var buf: [16]u8 = [0; 16]
    var code: u64 = 0
    var stream: i64 = 0
    for _ in 0..4 {
        n := ex.Read(io, mut buf) else e {
            match e {
                Violation(code: c, stream: s) {
                    code = c
                    stream = s
                }
                _ { Assert(false) }
            }
            0
        }
        if code != 0 || n == 0 {
            break
        }
    }
    Assert(code == H3ExcessiveLoad && stream == -1)
}

test "RFC 9114 10.5: a flood of empty DATA or unknown frames in a request body is a connection H3_EXCESSIVE_LOAD" (sys: &System) {
    a := sys.heap.Alloc()
    var empty: [0]u8 = []
    var post: [4](name: str, value: str) = [
        (name: ":method", value: "POST"),
        (name: ":scheme", value: "https"),
        (name: ":authority", value: "example.com"),
        (name: ":path", value: "/"),
    ]
    for kind in [FrameData, u64(0x21)] {
        (client: cm, server: sm) := try pipe.MuxPair(sys.heap, 16384)
        defer cm.Abandon()
        defer sm.Abandon()
        ss := try Session.Server(sys.heap, sys.io, &sm, 4096)
        defer ss.Free(sys.heap.Alloc())
        b := (try cm.Open(sys.io, false, true)).Must()
        defer cm.Release(b)
        var req := HeapList[u8].New(a)
        defer req.Free(a)
        H3AppendHeaders(a, mut req, &post)
        var one: [4]u8 = [0; 4]
        on := WriteFrameHeader(mut one, FrameData, 1)
        one[on] = b'x'
        req.Extend(a, one[0..on + 1]).Must()
        var flood := H3FloodFrames(a, &empty, kind, &empty, FloodFrames)
        defer flood.Free(a)
        req.Extend(a, flood.Items()).Must()
        try cm.Write(sys.io, &b, req.Items(), true)
        sex := try Exchange.Accept(ss.Ref(), sys.io)
        defer sex.Release(ss.Ref())
        var fb := hf.FieldBlock.New(sys.heap.Alloc())
        defer fb.Free(sys.heap.Alloc())
        try sex.RequestHead(sys.io, mut fb)
        H3AssertReadFlood(&sex, sys.io)
    }
}

test "RFC 9114 10.5: a flood of empty DATA or unknown frames in a response body is a connection H3_EXCESSIVE_LOAD" (sys: &System) {
    a := sys.heap.Alloc()
    var empty: [0]u8 = []
    var ok: [1](name: str, value: str) = [(name: ":status", value: "200")]
    for kind in [FrameData, u64(0x21)] {
        (client: cm, server: sm) := try pipe.MuxPair(sys.heap, 16384)
        defer cm.Abandon()
        defer sm.Abandon()
        cs := try Session.Client(sys.heap, sys.io, &cm, 4096)
        defer cs.Free(sys.heap.Alloc())
        p := hf.Pseudo(method: "GET", scheme: "https", authority: "example.com", path: "/")
        var no_kv: [0]Kv = []
        cex := try Exchange.Open(cs.Ref(), sys.io, &p, &no_kv, true)
        defer cex.Release(cs.Ref())
        srv := (try sm.Accept(sys.io, false, true)).Must()
        defer sm.Release(srv)
        var resp := HeapList[u8].New(a)
        defer resp.Free(a)
        H3AppendHeaders(a, mut resp, &ok)
        var flood := H3FloodFrames(a, &empty, kind, &empty, FloodFrames)
        defer flood.Free(a)
        resp.Extend(a, flood.Items()).Must()
        try sm.Write(sys.io, &srv, resp.Items(), true)
        h := try cex.Head(sys.arena, sys.io)
        Assert(h.status == 200)
        H3AssertReadFlood(&cex, sys.io)
    }
}

// Sends n interim 103 heads and a final 200 on a response, and returns the
// client's Head result: the status, or -code for a stream Violation.
H3InterimHead(sys: &System, n: int): Error!i64 {
    a := sys.heap.Alloc()
    var i103: [1](name: str, value: str) = [(name: ":status", value: "103")]
    var ok: [1](name: str, value: str) = [(name: ":status", value: "200")]
    (client: cm, server: sm) := try pipe.MuxPair(sys.heap, 16384)
    defer cm.Abandon()
    defer sm.Abandon()
    cs := try Session.Client(sys.heap, sys.io, &cm, 4096)
    defer cs.Free(sys.heap.Alloc())
    p := hf.Pseudo(method: "GET", scheme: "https", authority: "example.com", path: "/")
    var no_kv: [0]Kv = []
    cex := try Exchange.Open(cs.Ref(), sys.io, &p, &no_kv, true)
    defer cex.Release(cs.Ref())
    srv := (try sm.Accept(sys.io, false, true)).Must()
    defer sm.Release(srv)
    var resp := HeapList[u8].New(a)
    defer resp.Free(a)
    for _ in 0..n {
        H3AppendHeaders(a, mut resp, &i103)
    }
    H3AppendHeaders(a, mut resp, &ok)
    try sm.Write(sys.io, &srv, resp.Items(), true)
    match cex.Head(sys.arena, sys.io) {
        ok(h) { return i64(h.status) }
        err(e) {
            match e {
                Violation(code, stream) {
                    Assert(stream >= 0)
                    return -Cast[i64](code)
                }
                _ { fail e }
            }
        }
    }
}

test "RFC 9114 4.1: a client takes 5 interim heads and fails a sixth as a stream H3_EXCESSIVE_LOAD" (sys: &System) {
    Assert((try H3InterimHead(sys, 5)) == 200)
    Assert((try H3InterimHead(sys, 6)) == -Cast[i64](H3ExcessiveLoad))
}

// Inserts one entry through the peer's encoder stream qenc and polls s, so
// s owes one Insert Count Increment on its decoder stream.
H3OweIncrement(s: &Session, io: Io, peer: &net.Mux, qenc: &net.MuxStream) {
    var ins: [2]u8 = [0xd9, 0x00]
    peer.Write(io, qenc, &ins, false).Must()
    s.Poll(io).Must()
}

// Fills the decoder stream of s, whose 1-byte type is already unread in a
// pipe of cap bytes, and leaves one Insert Count Increment owed.
H3FillDecoder(s: &Session, io: Io, peer: &net.Mux, qenc: &net.MuxStream, cap: int) {
    var hdr: [3]u8 = [0x02, 0x3f, 0x21]
    peer.Write(io, qenc, &hdr, false).Must()
    for _ in 0..cap - 1 {
        H3OweIncrement(s, io, peer, qenc)
        s.FlushQpackDecoder(io).Must()
    }
    H3OweIncrement(s, io, peer, qenc)
}

// Marks rescued, then drains qdec once, unless cancelled first.
H3RescueDecoder(io: Io, peer: &net.Mux, qdec: &net.MuxStream, rescued: &Mutex[bool]) {
    io.Sleep(time.Millis(2000)) else {
        return
    }
    {
        var g := rescued.Lock(io.NoCancel()).Must()
        defer g.Unlock()
        *g.Mut() = true
    }
    var buf: [64]u8 = [0; 64]
    _ = peer.Read(io.NoCancel(), qdec, mut buf, false) else {
        none
    }
}

// Reads every byte now readable on qdec and returns the sum of the Insert
// Count Increments among them.
H3DrainIncrements(io: Io, peer: &net.Mux, qdec: &net.MuxStream): Error!int {
    var sum := 0
    var buf: [64]u8 = [0; 64]
    for {
        n := (try peer.Read(io, qdec, mut buf, false)) else {
            return sum
        }
        if n == 0 {
            return sum
        }
        for i in 0..n {
            if buf[i] & 0xC0 == 0 {
                sum += int(buf[i])
            }
        }
    }
}

// Ways an exchange gives up its stream.
const CancelByCancel = 0
const CancelByReset = 1
const CancelByStopReading = 2
const CancelByRelease = 3

// Runs one cancelling call on ex with its session's decoder stream full and
// an instruction owed; returns whether it needed the watchdog to return.
H3CancelBlocked(s: &Session, io: Io, peer: &net.Mux, qdec: &net.MuxStream, ex: Exchange, how: int): bool {
    rescued := Mutex[bool].New(false)
    var waited := false
    scope w := io.Scope() {
        w.go H3RescueDecoder(io, peer, qdec, &rescued)
        if how == CancelByCancel {
            ex.Cancel()
        } else if how == CancelByReset {
            ex.Reset(H3RequestCancelled)
        } else if how == CancelByStopReading {
            ex.StopReading(H3NoError)
        }
        if how == CancelByRelease {
            ex.Release(s)
        } else {
            {
                var g := rescued.Lock(io.NoCancel()).Must()
                defer g.Unlock()
                waited = *g.Ref()
            }
            ex.Release(s)
        }
        {
            var g2 := rescued.Lock(io.NoCancel()).Must()
            defer g2.Unlock()
            waited = waited || *g2.Ref()
        }
        w.Cancel()
    }
    return waited
}

test "Cancelling a client exchange never waits on a full QPACK decoder stream, and the owed instructions follow on the next request" (sys: &System) {
    var no_kv: [0]Kv = []
    p := hf.Pseudo(method: "GET", scheme: "https", authority: "example.com", path: "/")
    for how in [CancelByCancel, CancelByReset, CancelByStopReading, CancelByRelease] {
        (client: cm, server: sm) := try pipe.MuxPair(sys.heap, 64)
        defer cm.Abandon()
        defer sm.Abandon()
        cs := try Session.ClientWithQpack(sys.heap, sys.io, &cm, 4096, 4096, 4)
        defer cs.Free(sys.heap.Alloc())
        u_ctrl := (try sm.Accept(sys.io, true, true)).Must()
        defer sm.Release(u_ctrl)
        u_qdec := (try sm.Accept(sys.io, true, true)).Must()
        defer sm.Release(u_qdec)
        u_qenc := (try sm.Open(sys.io, true, true)).Must()
        defer sm.Release(u_qenc)
        cex := try Exchange.Open(cs.Ref(), sys.io, &p, &no_kv, false)
        H3FillDecoder(cs.Ref(), sys.io, &sm, &u_qenc, 64)
        Assert(!H3CancelBlocked(cs.Ref(), sys.io, &sm, &u_qdec, cex, how))
        // The decoder stream held the type byte and 63 increments of 1.
        var first: [1]u8 = [0]
        Assert((try sm.Read(sys.io, &u_qdec, mut first, false)).Must() == 1 && first[0] == 0x03)
        Assert((try H3DrainIncrements(sys.io, &sm, &u_qdec)) == 63)
        // The increment owed at the cancel goes out with the next request.
        cex2 := try Exchange.Open(cs.Ref(), sys.io, &p, &no_kv, true)
        cex2.Release(cs.Ref())
        Assert((try H3DrainIncrements(sys.io, &sm, &u_qdec)) == 1)
    }
}

test "Cancelling a server exchange never waits on a full QPACK decoder stream, and the owed instructions follow on the next accept" (sys: &System) {
    var get: [4](name: str, value: str) = [
        (name: ":method", value: "GET"),
        (name: ":scheme", value: "https"),
        (name: ":authority", value: "example.com"),
        (name: ":path", value: "/"),
    ]
    for how in [CancelByCancel, CancelByReset, CancelByStopReading, CancelByRelease] {
        (client: cm, server: sm) := try pipe.MuxPair(sys.heap, 64)
        defer cm.Abandon()
        defer sm.Abandon()
        ss := try Session.ServerWithQpack(sys.heap, sys.io, &sm, 4096, 4096, 4)
        defer ss.Free(sys.heap.Alloc())
        u_ctrl := (try cm.Accept(sys.io, true, true)).Must()
        defer cm.Release(u_ctrl)
        u_qdec := (try cm.Accept(sys.io, true, true)).Must()
        defer cm.Release(u_qdec)
        u_qenc := (try cm.Open(sys.io, true, true)).Must()
        defer cm.Release(u_qenc)
        b := (try cm.Open(sys.io, false, true)).Must()
        defer cm.Release(b)
        try WriteRawHeaders(sys.io, &cm, &b, &get, false)
        sex := try Exchange.Accept(ss.Ref(), sys.io)
        H3FillDecoder(ss.Ref(), sys.io, &cm, &u_qenc, 64)
        Assert(!H3CancelBlocked(ss.Ref(), sys.io, &cm, &u_qdec, sex, how))
        var first: [1]u8 = [0]
        Assert((try cm.Read(sys.io, &u_qdec, mut first, false)).Must() == 1 && first[0] == 0x03)
        Assert((try H3DrainIncrements(sys.io, &cm, &u_qdec)) == 63)
        // The increment owed at the cancel goes out with the next accept.
        b2 := (try cm.Open(sys.io, false, true)).Must()
        defer cm.Release(b2)
        try WriteRawHeaders(sys.io, &cm, &b2, &get, true)
        sex2 := try Exchange.Accept(ss.Ref(), sys.io)
        sex2.Release(ss.Ref())
        Assert((try H3DrainIncrements(sys.io, &cm, &u_qdec)) == 1)
    }
}

// Ways a peer ends a unidirectional stream before its type is complete.
const UniEndEmpty = 0
const UniEndPartial = 1
const UniResetEmpty = 2
const UniResetPartial = 3

// Opens n unidirectional streams on peer and ends each as how says before
// its stream type is whole.
H3EndUnisUntyped(io: Io, peer: &net.Mux, n: int, how: int) {
    var none_: [0]u8 = []
    // The first byte of a two-byte varint.
    var half: [1]u8 = [0x40]
    for _ in 0..n {
        u := peer.Open(io, true, true).Must().Must()
        if how == UniEndEmpty {
            peer.Write(io, &u, &none_, true).Must()
        } else if how == UniEndPartial {
            peer.Write(io, &u, &half, true).Must()
        } else if how == UniResetEmpty {
            peer.Reset(&u, 0x21)
        } else {
            peer.Write(io, &u, &half, false).Must()
            peer.Reset(&u, 0x21)
        }
        peer.Release(u)
    }
}

test "RFC 9114 10.5: a flood of unidirectional streams ended or reset before their type is a connection H3_EXCESSIVE_LOAD" (sys: &System) {
    for how in [UniEndEmpty, UniEndPartial, UniResetEmpty, UniResetPartial] {
        for at_server in [false, true] {
            (client: cm, server: sm) := try pipe.MuxPairWith(sys.heap, 64, 4000, 64)
            defer cm.Abandon()
            defer sm.Abandon()
            if at_server {
                ss := try Session.Server(sys.heap, sys.io, &sm, 4096)
                defer ss.Free(sys.heap.Alloc())
                H3EndUnisUntyped(sys.io, &cm, FloodFrames, how)
                AssertPollFatal(ss.Ref(), sys.io, H3ExcessiveLoad)
            } else {
                cs := try Session.Client(sys.heap, sys.io, &cm, 4096)
                defer cs.Free(sys.heap.Alloc())
                H3EndUnisUntyped(sys.io, &sm, FloodFrames, how)
                AssertPollFatal(cs.Ref(), sys.io, H3ExcessiveLoad)
            }
        }
    }
}

test "RFC 9114 10.5: a few unidirectional streams ended or reset before their type keep the connection" (sys: &System) {
    for how in [UniEndEmpty, UniEndPartial, UniResetEmpty, UniResetPartial] {
        (client: cm, server: sm) := try pipe.MuxPairWith(sys.heap, 64, 4000, 64)
        defer cm.Abandon()
        defer sm.Abandon()
        cs := try Session.Client(sys.heap, sys.io, &cm, 4096)
        defer cs.Free(sys.heap.Alloc())
        H3EndUnisUntyped(sys.io, &sm, FrameBudget / 2, how)
        try cs.Ref().Poll(sys.io)
        try cs.Ref().CheckFatal(sys.io)
    }
}
