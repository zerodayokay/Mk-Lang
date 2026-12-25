// Why: cancellation can arrive while a history batch is between its two
// locks, or before the pending lock is taken.
//
// What: History.Flush cancellation and HistoryWriter shutdown tests.
//
// How: hold recent across cancellation in a simulated run. A large batch
// forces buffered writes, and a later line exercises the final flush.

import std.fs
import std.sim

test "history shutdown leaves pending intact on cancellation before the first lock" (sys: &System) {
    var simrun := try sim.Sim.New(sys.arena, 17)
    defer simrun.Free()
    io := simrun.Io()
    h := History.New()
    var log: ?fs.File = none
    defer Shut(io, log)
    try h.Record(io, "#sim", "ann", "one")
    var canceled := false
    scope s := io.Scope() {
        s.Cancel()
        _ = h.Flush(io, mut log) else e {
            match e {
                Canceled {
                    canceled = true
                }
                _ {
                    Panic("a history without a file cannot have a disk error")
                }
            }
            0
        }
    }
    Assert(canceled)
    Assert(try h.Flush(io, mut log) == 1)
    Assert(try h.Flush(io, mut log) == 0)
    g := try h.recent.Lock(io)
    Assert(g.Ref().Len() == 1 && g.Ref().At(0).Text() == "one")
    g.Unlock()
}

test "history shutdown finishes a claimed batch once and then drains later arrivals" (sys: &System) {
    var simrun := try sim.Sim.New(sys.arena, 17)
    defer simrun.Free()
    io := simrun.Io()
    h := History.New()
    var log: ?fs.File = some(try fs.Create(io, "history.log"))
    onerr Shut(io, log)
    var failed: ?LogError = none
    var written := 0
    var expected := Text.New(sys.arena)
    for i in 0..64 {
        msg := try sys.arena.Fmt(
            "message {i} abcdefghijklmnopqrstuvwxyz ABCDEFGHIJKLMNOPQRSTUVWXYZ",
        )
        try {
            h.Record(io, "#sim", "ann", msg)
            expected.Push("#sim <ann> ")
            expected.Push(msg)
            expected.Push("\n")
        }
    }
    Assert(expected.Len() > 4096)
    try expected.Push("#sim <bob> last\n")
    held := try h.recent.Lock(io)
    scope writer := io.Scope() {
        writer.go HistoryWriter(io, &h, mut log, mut failed, mut written)
        // The only runnable task takes the batch, then waits on recent.
        io.Yield() else {}
        p := h.pending.Lock(io).Must()
        Assert(p.Ref().Len() == 0)
        p.Unlock()
        h.Record(io, "#sim", "bob", "last").Must()
        writer.Cancel()
        io.NoCancel().Yield() else {}
        held.Unlock()
    }
    Shut(io, log)
    text := try fs.ReadText(sys.arena, io, "history.log")
    Assert(failed.IsNone())
    Assert(written == 65 && text == expected.Str())
    g := try h.recent.Lock(io)
    Assert(g.Ref().Len() == 64 && g.Ref().At(63).Text() == "last")
    g.Unlock()
}
