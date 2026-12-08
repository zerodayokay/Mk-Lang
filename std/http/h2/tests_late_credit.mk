// Why: a peer credits DATA as its application reads it, so WINDOW_UPDATEs
// for a stream often arrive after the stream ended and its slot was freed;
// those must stay free, while updates that credit more than was sent must
// still be charged (RFC 9113 6.9, 10.5).
//
// What: tests that a server keeps a client crediting finished streams late,
// at once or in batches, and cuts off one that credits them beyond the DATA
// it received; unit tests for LateCredit.
//
// How: the test task plays the client over a pipe.ConnPair against an echo
// server, sends 16 KiB POSTs one after another, reads each echo to its end,
// and then sends the connection and stream WINDOW_UPDATEs for it.

import std.core
import std.http.fields
import std.net
import std.net.pipe

LcEncodePost(a: &Alloc): HeapList[u8] from a {
    var pairs: [4](name: str, val: str) = [
        (name: ":method", val: "POST"),
        (name: ":scheme", val: "https"),
        (name: ":authority", val: "example.com"),
        (name: ":path", val: "/up"),
    ]
    var enc := fields.Encoder.New(a, fields.DefaultTableBytes, true).Must()
    defer enc.Free(a)
    return TestEncodeHeaders(a, mut enc, &pairs)
}

LcEchoTask(io: Io, conn: &Conn, st: &Mutex[TestEchoSink]) {
    conn.Serve(io, st, TestEchoDeliver) else {}
}

LcPutU32(p: mut []u8, v: u32) {
    p[0] = Trunc[u8](v >> 24)
    p[1] = Trunc[u8](v >> 16)
    p[2] = Trunc[u8](v >> 8)
    p[3] = Trunc[u8](v)
}

// Sends per WINDOW_UPDATEs on sid that add up to got, then extra more of
// got / per each; false when the connection refused a write.
LcCreditStream(io: Io, peer: &net.Conn, sid: u32, got: int, per: int, extra: int): bool {
    var inc: [4]u8 = [0; 4]
    LcPutU32(mut inc, Trunc[u32](got / per))
    for _ in 0..per + extra {
        TestSendRawFrame(io, peer, TypeWindowUpdate, 0, sid, &inc) else {
            return false
        }
    }
    return true
}

// Reads frames until stream sid ends, returning its DATA octets, or -1 on a
// GOAWAY(ENHANCE_YOUR_CALM) and -2 at the end of the connection.
LcReadEcho(a: &Alloc, io: Io, peer: &net.Conn, sid: u32): int {
    var got := 0
    for {
        rf := TestReadFrame(a, io, peer) else {
            return -2
        }
        tf := rf else {
            return -2
        }
        if tf.kind == TypeGoaway && tf.payload.Len() >= 8 {
            calm := TestBeU32(tf.payload.Items()[4..8]) == EnhanceYourCalm
            tf.Free(a)
            return if calm { -1 } else { -2 }
        }
        if tf.stream == sid && tf.kind == TypeData {
            got += tf.payload.Len()
        }
        fin := tf.stream == sid && (tf.flags & FlagEndStream) != 0 && (tf.kind == TypeData || tf.kind == TypeHeaders)
        tf.Free(a)
        if fin {
            return got
        }
    }
}

// Runs n echoed POSTs of 16 KiB one after another. After each echo ends the
// client credits the connection for it at once; it credits each stream with
// per updates adding up to its DATA, plus extra unbacked ones, either at
// once (batch 1) or for batch streams together. Returns whether the server
// sent GOAWAY(ENHANCE_YOUR_CALM) and how many echoes ended.
LcRun(sys: &System, n: int, per: int, extra: int, batch: int): (calm: bool, finished: int) {
    a := sys.heap.Alloc()
    (a: srv_c, b: cli_c) := pipe.ConnPair(sys.heap, 65536).Must()
    var empty: [0]u8 = []
    srv_box := Conn.Server(sys.heap, sys.io, srv_c, TestDefaultLimits(), &empty).Must()
    sink := Mutex[TestEchoSink].New(TestEchoSink(reqs: 0))
    var calm := false
    var finished := 0
    scope s := sys.io.Scope() {
        s.CancelAfter(core.DurationOf(120_000_000_000))
        s.go LcEchoTask(sys.io, srv_box.Ref(), &sink)
        s.go TestWriterTask(sys.io, srv_box.Ref())
        TestSendClientPreface(sys.io, &cli_c)
        var body: [16384]u8 = [0x42; 16384]
        var blk := LcEncodePost(a)
        var owed_ids: [256]u32 = [0; 256]
        var owed_got: [256]int = [0; 256]
        var owed := 0
        var refused := false
        for i in 0..n {
            sid := Trunc[u32](1 + i * 2)
            TestSendRawFrame(sys.io, &cli_c, TypeHeaders, FlagEndHeaders, sid, blk.Items()) else {
                refused = true
                break
            }
            TestSendRawFrame(sys.io, &cli_c, TypeData, FlagEndStream, sid, &body) else {
                refused = true
                break
            }
            got := LcReadEcho(a, sys.io, &cli_c, sid)
            if got < 0 {
                calm = got == -1
                break
            }
            Assert(got == 16384)
            finished += 1
            var inc: [4]u8 = [0; 4]
            LcPutU32(mut inc, Trunc[u32](got))
            TestSendRawFrame(sys.io, &cli_c, TypeWindowUpdate, 0, 0, &inc) else {
                refused = true
                break
            }
            owed_ids[owed] = sid
            owed_got[owed] = got
            owed += 1
            if owed == batch || i + 1 == n {
                for k in 0..owed {
                    if !LcCreditStream(sys.io, &cli_c, owed_ids[k], owed_got[k], per, extra) {
                        refused = true
                        break
                    }
                }
                owed = 0
            }
            if refused {
                break
            }
        }
        if refused {
            calm = FloodSawCalm(a, sys.io, &cli_c)
        } else if !calm && finished == n {
            // A PING round trip: every update above was read before the pong.
            var p8: [8]u8 = [7; 8]
            TestSendRawFrame(sys.io, &cli_c, TypePing, 0, 0, &p8).Must()
            for {
                rf := TestReadFrame(a, sys.io, &cli_c) else {
                    break
                }
                tf := rf else {
                    break
                }
                pong := tf.kind == TypePing && (tf.flags & FlagAck) != 0
                if tf.kind == TypeGoaway && tf.payload.Len() >= 8 {
                    calm = TestBeU32(tf.payload.Items()[4..8]) == EnhanceYourCalm
                }
                tf.Free(a)
                if pong || calm {
                    break
                }
            }
        }
        blk.Free(a)
        s.Cancel()
    }
    cli_c.Abandon()
    srv_box.Take(a).Abandon()
    _ = sink.Into()
    return (calm: calm, finished: finished)
}

test "RFC 9113 6.9: an H2 server keeps a client that credits each finished stream in 4 KiB updates for the DATA it received" (sys: &System) {
    r := LcRun(sys, 600, 4, 0, 1)
    Assert(!r.calm)
    Assert(r.finished == 600)
}

test "RFC 9113 6.9: an H2 server keeps a client that credits each finished stream in one or in 1 KiB updates" (sys: &System) {
    r1 := LcRun(sys, 600, 1, 0, 1)
    Assert(!r1.calm)
    Assert(r1.finished == 600)
    r16 := LcRun(sys, 600, 16, 0, 1)
    Assert(!r16.calm)
    Assert(r16.finished == 600)
}

test "RFC 9113 6.9: an H2 server keeps a client that credits finished streams in batches of 200" (sys: &System) {
    r := LcRun(sys, 600, 4, 0, 200)
    Assert(!r.calm)
    Assert(r.finished == 600)
}

test "RFC 9113 10.5: an H2 server cuts off a client that credits finished streams beyond the DATA they were sent" (sys: &System) {
    r := LcRun(sys, 600, 4, 4, 1)
    Assert(r.calm)
    r2 := LcRun(sys, 600, 4, 4, 200)
    Assert(r2.calm)
}

// A gate that sent n octets.
LcGate(n: int): UpdateGate {
    var g := UpdateGate.New()
    g.SentBytes(n)
    return g
}

test "LateCredit frees updates up to the DATA a released stream sent and charges the rest" {
    var lc := LateCredit.New()
    g := LcGate(16384)
    lc.Record(5, &g)
    for _ in 0..4 {
        Assert(!lc.Charge(5, 4096))
    }
    Assert(lc.Charge(5, 4096))
    // A stream never recorded, and stream 0, are always charged.
    Assert(lc.Charge(7, 4096))
    Assert(lc.Charge(0, 4096))
}

test "LateCredit charges updates under MinWindowGrant and forgets the stream's credit after one" {
    var lc := LateCredit.New()
    g := LcGate(16384)
    lc.Record(9, &g)
    Assert(lc.Charge(9, MinWindowGrant - 1))
    Assert(lc.Charge(9, MinWindowGrant))
    var lc2 := LateCredit.New()
    lc2.Record(9, &g)
    Assert(!lc2.Charge(9, MinWindowGrant))
}

test "LateCredit keeps no entry for a stream released with all its DATA credited" {
    var lc := LateCredit.New()
    g := UpdateGate.New()
    lc.Record(3, &g)
    Assert(lc.len == 0)
    Assert(lc.Charge(3, 4096))
}

test "LateCredit keeps the last 256 streams and drops the oldest first" {
    var lc := LateCredit.New()
    g := LcGate(8192)
    for i in 0..257 {
        lc.Record(Trunc[u32](1 + i * 2), &g)
    }
    Assert(lc.len == 256)
    // Stream 1 was dropped; streams 3 and 513 are kept.
    Assert(lc.Charge(1, 4096))
    Assert(!lc.Charge(3, 4096))
    Assert(!lc.Charge(513, 8192))
}
