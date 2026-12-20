// Why: a slow client receiving HISTORY must not prevent the history
// writer from finishing a batch during shutdown.
//
// What: a simulated output sink that replaces recent history during a
// reply and checks that the reply comes from a single snapshot.
//
// How: on the first unbuffered write, run a second task. Cancel its wait
// after a yield so holding the lock across output fails without hanging.

import std.log
import std.mem
import std.sim
import std.text
import src.hub

struct HistoryReply {
    io: Io
    h: &hub.History
    changed: bool
    bytes: [128]u8
    n: int
}

ChangeHistory(io: Io, h: &hub.History, changed: mut bool) {
    var g := h.recent.Lock(io) else return
    for _ in 0..64 {
        g.Mut().Add("#sim", "eve", "new")
    }
    g.Unlock()
    *changed = true
}

CaptureHistory(reply: mut HistoryReply, data: []u8): WriteError!void {
    if reply.n == 0 {
        var changed := false
        scope s := reply.io.Scope() {
            s.go ChangeHistory(reply.io, reply.h, mut changed)
            reply.io.Yield() else {}
            s.Cancel()
        }
        reply.changed = changed
    }
    for b in data {
        reply.bytes[reply.n] = b
        reply.n += 1
    }
}

const HistorySink = text.Sink[HistoryReply].New(CaptureHistory)

test "history shutdown can update recent while a client receives a consistent reply" (sys: &System) {
    var simrun := try sim.Sim.New(sys.arena, 17)
    defer simrun.Free()
    io := simrun.Io()
    cfg := hub.Config(max_clients: 1, queue: 1, ..zero)
    hb := try hub.Hub.New(sys.heap, io, cfg, "", log.Stderr(log.Level.Warn))
    var g := hb.history.recent.Lock(io).Must()
    g.Mut().Add("#sim", "ann", "one")
    g.Mut().Add("#two", "ann", "skip")
    g.Mut().Add("#sim", "bob", "two")
    g.Unlock()
    var usage := mem.Counting.New(sys.heap.Alloc())
    c := Ctx(io, id: 0, arena: sys.arena, ca: usage.Alloc(), use: &usage)
    var reply := HistoryReply(io, h: &hb.history, ..zero)
    var buf: [0]u8 = []
    var w := (&HistorySink).Writer(mut reply, mut buf)
    History(&c, &hb, mut w, "#sim", 2).Must()
    w.Flush().Must()
    Assert(reply.changed)
    got := str.From(reply.bytes[..reply.n]).Must()
    Assert(got == "HIST #sim <ann> one\nHIST #sim <bob> two\nOK history 2\n")
    _ = hb.Release(io)
}
