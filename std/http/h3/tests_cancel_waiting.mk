// Why: a task that gives up an exchange (Cancel, Reset, StopReading) must
// not wait for another task blocked in Head, RequestHead or Read on the same
// exchange, or a silent peer holds the canceller as long as it likes.
//
// What: tests that each cancelling call returns while a second task waits
// in each blocking read of a client and a server exchange, that the peer
// sees the stream given up, and that the exchange refuses later writes.
//
// How: a waiter task blocks on a silent peer over a pipe.MuxPair; the test
// task cancels and records whether a watchdog, which unblocks the waiter
// after two seconds, had already fired; the scope then cancels the rest.

import hf = std.http.fields
import std.net
import std.net.pipe
import std.time

// Where the waiting task blocks.
const WaitClientHead = 0
const WaitClientRead = 1
const WaitServerHead = 2
const WaitServerRead = 3

// How the test task gives up the exchange.
const GiveCancel = 0
const GiveReset = 1
const GiveStop = 2

// Blocks in the read wait names on ex until data comes or the scope ends.
CwWaiter(io: Io, h: &Heap, ex: &Exchange, wait: int) {
    if wait == WaitClientHead {
        var ar := Arena.New(h) else {
            return
        }
        match ex.Head(&ar, io) {
            ok(_) {}
            err(_) {}
        }
        ar.Free()
    } else if wait == WaitServerHead {
        var fb := hf.FieldBlock.New(h.Alloc())
        ex.RequestHead(io, mut fb) else {}
        fb.Free(h.Alloc())
    } else {
        var buf: [16]u8 = [0; 16]
        _ = ex.Read(io, mut buf) else {
            0
        }
    }
}

// After two seconds marks rescued and sends what the waiter waits for.
CwRescue(io: Io, peer: &net.Mux, s: &net.MuxStream, wait: int, rescued: &Mutex[bool]) {
    io.Sleep(time.Millis(2000)) else {
        return
    }
    {
        var g := rescued.Lock(io.NoCancel()).Must()
        defer g.Unlock()
        *g.Mut() = true
    }
    if wait == WaitClientHead {
        var ok: [1](name: str, value: str) = [(name: ":status", value: "200")]
        WriteRawHeaders(io.NoCancel(), peer, s, &ok, false) else {}
    } else {
        var d: [3]u8 = [0x00, 0x01, 0x78]
        peer.Write(io.NoCancel(), s, &d, false) else {}
    }
}

// Gives up ex while a second task waits in wait on it, and returns whether
// giving up needed the watchdog: true means the call blocked.
CwGiveUpWhileWaiting(h: &Heap, io: Io, ex: &Exchange, peer: &net.Mux, ps: &net.MuxStream, wait: int, give: int): bool {
    rescued := Mutex[bool].New(false)
    var waited := false
    scope w := io.Scope() {
        w.go CwWaiter(io, h, ex, wait)
        w.go CwRescue(io, peer, ps, wait, &rescued)
        io.Sleep(time.Millis(300)) else {}
        if give == GiveCancel {
            ex.Cancel()
        } else if give == GiveReset {
            ex.Reset(H3RequestCancelled)
        } else {
            ex.StopReading(H3RequestCancelled)
        }
        {
            var g := rescued.Lock(io.NoCancel()).Must()
            defer g.Unlock()
            waited = *g.Ref()
        }
        w.Cancel()
    }
    return waited
}

// Reports whether the peer's write on ps fails because the stream was
// stopped, after giving the stop time to land.
CwPeerWriteStopped(io: Io, peer: &net.Mux, ps: &net.MuxStream): bool {
    var d: [3]u8 = [0x00, 0x01, 0x79]
    peer.Write(io, ps, &d, false) else e {
        match e {
            net.StreamReset(code: _) { return true }
            _ { return false }
        }
    }
    return false
}

// Reports whether the peer's read on ps fails because the stream was reset.
CwPeerReadReset(io: Io, peer: &net.Mux, ps: &net.MuxStream): bool {
    var buf: [64]u8 = [0; 64]
    for {
        n := (peer.Read(io, ps, mut buf, true) else e {
            match e {
                net.StreamReset(code: _) { return true }
                _ { return false }
            }
        }) else {
            return false
        }
        if n == 0 {
            return false
        }
    }
}

// Runs one client case: the request is sent whole, so only the receive
// half is open when the exchange is given up.
CwClientCase(sys: &System, wait: int, give: int): Error!void {
    a := sys.heap.Alloc()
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
    if wait == WaitClientRead {
        var ok: [1](name: str, value: str) = [(name: ":status", value: "200")]
        var resp := HeapList[u8].New(a)
        defer resp.Free(a)
        H3AppendHeaders(a, mut resp, &ok)
        try sm.Write(sys.io, &srv, resp.Items(), false)
        h := try cex.Head(sys.arena, sys.io)
        Assert(h.status == 200)
    }
    Assert(!CwGiveUpWhileWaiting(sys.heap, sys.io, &cex, &sm, &srv, wait, give))
    Assert(CwPeerWriteStopped(sys.io, &sm, &srv))
}

// Runs one server case: the request stays open, so both halves are open
// when the exchange is given up.
CwServerCase(sys: &System, wait: int, give: int): Error!void {
    var post: [4](name: str, value: str) = [
        (name: ":method", value: "POST"),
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
    if wait == WaitServerHead {
        // One byte of a frame header: the exchange is accepted and its head
        // read then waits on the rest.
        var one: [1]u8 = [0x01]
        try cm.Write(sys.io, &b, &one, false)
    } else {
        try WriteRawHeaders(sys.io, &cm, &b, &post, false)
    }
    sex := try Exchange.Accept(ss.Ref(), sys.io)
    defer sex.Release(ss.Ref())
    if wait == WaitServerRead {
        var fb := hf.FieldBlock.New(sys.heap.Alloc())
        defer fb.Free(sys.heap.Alloc())
        try sex.RequestHead(sys.io, mut fb)
    }
    Assert(!CwGiveUpWhileWaiting(sys.heap, sys.io, &sex, &cm, &b, wait, give))
    Assert(CwPeerWriteStopped(sys.io, &cm, &b))
    if give != GiveStop {
        Assert(CwPeerReadReset(sys.io, &cm, &b))
        // The send half is reset, so a later response is refused.
        var no_kv: [0]Kv = []
        var refused := false
        sex.Respond(sys.io, 200, &no_kv, true) else {
            refused = true
        }
        Assert(refused)
    }
}

test "Cancel, Reset and StopReading return while another task waits in a client Head" (sys: &System) {
    for give in [GiveCancel, GiveReset, GiveStop] {
        try CwClientCase(sys, WaitClientHead, give)
    }
}

test "Cancel, Reset and StopReading return while another task waits in a client Read" (sys: &System) {
    for give in [GiveCancel, GiveReset, GiveStop] {
        try CwClientCase(sys, WaitClientRead, give)
    }
}

test "Cancel, Reset and StopReading return while another task waits in a server RequestHead" (sys: &System) {
    for give in [GiveCancel, GiveReset, GiveStop] {
        try CwServerCase(sys, WaitServerHead, give)
    }
}

test "Cancel, Reset and StopReading return while another task waits in a server Read" (sys: &System) {
    for give in [GiveCancel, GiveReset, GiveStop] {
        try CwServerCase(sys, WaitServerRead, give)
    }
}
