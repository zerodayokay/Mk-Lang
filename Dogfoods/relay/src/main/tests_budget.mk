// Why: a cancelled handler can leave a slot occupied or its copied bytes
// charged, preventing the next group of requests from making progress.
// What: the relay's admission, payload accounting and shutdown wait.
// How: fill every slot on a simulated clock, time out one more request,
// then cancel the handlers and reserve the whole budget again.

import std.atomic
import std.http
import std.sim
import std.sync
import std.time

HoldPayload(io: Io, b: &Budget, ready: &sync.Barrier) {
    var admission := b.Start(io, MaxBody).Must()
    defer admission.Finish(io)
    admission.RecordCopy(io, MaxBody)
    _ = ready.Wait(io).Must()
    io.Sleep(time.Millis(100)) else return
    Assert(false) // cancellation should interrupt the wait
}

test "Relay admission releases all slots and payloads on cancellation" (sys: &System) {
    sm := try sim.Sim.New(sys.arena, 41)
    defer sm.Free()
    io := sm.Io()
    upstream := http.Client.New(sys.heap, http.DefaultClientLimits)
    defer upstream.Close()
    relay := NewRelay(&upstream, "", http.HttpVersion.Http2, http.HttpVersion.Http2, false)
    origin := Origin(
        seen: atomic.AtomicInt.New(0),
        canceled: atomic.AtomicInt.New(0),
        bytes: atomic.AtomicInt.New(0),
        bad: atomic.AtomicInt.New(0),
        round: atomic.AtomicInt.New(0),
    )
    b := &relay.budget
    ready := sync.Barrier.New(MaxStreams + 1)
    scope workers := io.Scope() {
        for _ in 0..MaxStreams {
            workers.go HoldPayload(io, b, &ready)
        }
        _ = try ready.Wait(io)
        full := b.Read(io)
        Assert(full.active == MaxStreams && full.bytes == MaxRetained)
        scope blocked := io.Scope() {
            blocked.CancelAfter(time.Millis(2))
            match b.Start(io, 1) {
                ok(extra) {
                    extra.Finish(io)
                    Assert(false)
                }
                err(Canceled) { Assert(blocked.Expired()) }
            }
        }
        scope watch := io.Scope() {
            watch.CancelAfter(time.Millis(3))
            Assert(!Settled(io, &relay, &origin, 0) && watch.Expired())
        }
        workers.Cancel()
    }
    Assert(Settled(io, &relay, &origin, 0))
    idle := b.Read(io)
    Assert(idle.active == 0 && idle.bytes == 0 && idle.peak_bytes == MaxRetained)
    all := b.permits.TryAcquirePermit(MaxStreams).Must()
    Assert(!b.permits.TryAcquire(1))
    all.Release()
}
