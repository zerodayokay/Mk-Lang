// Why: Chan.Close, TrySend, TryRecv and ChanReady take no Io and promise to
// work on any thread; on a thread that is no task, a contended channel lock
// must not be waited for through the native Io, which can only park tasks.
// What: test blocks that run those calls on threads sys.ThreadStart made
// while tasks keep the channel's lock contended.
// How: large values make every hold of the lock long, so a thread finds it
// held while tasks queue on it; the run must end with every value sent
// received, not with panic 16. The threads can be done before the first task
// starts, so they go on until a value was received: a hand-over that is lost
// ends in the timeout, and a slow start does not count as one.

import std.atomic
import std.core
import std.raw
import std.sys

// OffBig is a value large enough that copying it under the channel's lock
// keeps the lock held past a contender's spin.
struct OffBig {
    w: [256]u64
}

// OffChan is one run's shared state: the channel, the rounds each thread
// runs, and the counts of values sent and received.
struct OffChan {
    ch: core.Chan[OffBig]
    rounds: int
    sent: atomic.Atomic[i64]
    got: atomic.Atomic[i64]
}

OffBigOf(v: u64): OffBig {
    var b := OffBig(w: [0; 256])
    b.w[0] = v
    b.w[255] = v
    return b
}

// OffChanThread runs on a thread of its own: TrySend, ChanReady and
// ChanHasWatcher until the rounds run out and something was received, or the
// channel is closed, then Close twice, then a TrySend that fails with Closed.
OffChanThread(arg: *u8) {
    unsafe "arg is the test's OffChan, live until the joins return" {
        c := raw.PtrCast[u8, OffChan](arg)
        var open := true
        var i := 0
        for open && (i < (*c).rounds || (*c).got.Load(atomic.SeqCst) == 0) {
            _ = core.ChanReady(&(*c).ch)
            if i % 16 == 0 {
                _ = core.ChanHasWatcher(&(*c).ch)
            }
            r := (*c).ch.TrySend(OffBigOf(1)) else {
                open = false
                none
            }
            if open && !r.IsSome() {
                _ = (*c).sent.FetchAdd(1, atomic.SeqCst)
            }
            i += 1
        }
        (*c).ch.Close()
        (*c).ch.Close()
        var refused := false
        _ = (*c).ch.TrySend(OffBigOf(1)) else {
            refused = true
            none
        }
        Assert(refused)
    }
}

// OffChanTakeThread runs on a thread of its own: TryRecv and ChanReady until
// the rounds run out and something was received, or the channel is closed and
// empty. Then it closes the channel and takes what is left, until TryRecv
// fails with Closed.
OffChanTakeThread(arg: *u8) {
    unsafe "arg is the test's OffChan, live until the joins return" {
        c := raw.PtrCast[u8, OffChan](arg)
        var i := 0
        for i < (*c).rounds || (*c).got.Load(atomic.SeqCst) == 0 {
            _ = core.ChanReady(&(*c).ch)
            if !OffChanTake(&*c) {
                break
            }
            i += 1
        }
        (*c).ch.Close()
        for OffChanTake(&*c) {}
    }
}

// OffChanTake counts a value that TryRecv gives; false when the channel is
// closed and empty.
OffChanTake(c: &OffChan): bool {
    r := c.ch.TryRecv() else return false
    if v := r {
        Assert(v.w[0] == 1 && v.w[255] == 1)
        _ = c.got.FetchAdd(1, atomic.SeqCst)
    }
    return true
}

OffChanSend(io: Io, c: &OffChan) {
    for {
        c.ch.Send(io, OffBigOf(1)) else return
        _ = c.sent.FetchAdd(1, atomic.SeqCst)
    }
}

OffChanRecv(io: Io, c: &OffChan) {
    for {
        v := c.ch.Recv(io) else return
        Assert(v.w[0] == 1 && v.w[255] == 1)
        _ = c.got.FetchAdd(1, atomic.SeqCst)
    }
}

// OffChanJoin is Blocking's f: sys.ThreadJoin blocks a pool thread, not a
// carrier.
OffChanJoin(h: i64): i64 {
    sys.ThreadJoin(h)
    return h
}

// OffChanRun runs tasks senders and tasks receivers on a channel of
// capacity cap while a thread for each of bodies (at most 4), none a task,
// calls it without an Io; every value sent is received.
OffChanRun(env: &System, cap: int, tasks: int, bodies: []fn(*u8), rounds: int) {
    a := env.heap.Alloc()
    var c := OffChan(ch: core.Chan[OffBig].New(
        a,
        cap,
    ).Must(), rounds, sent: atomic.Atomic[i64].New(0),
        got: atomic.Atomic[i64].New(0))
    var hs: [4]i64 = [0; 4]
    unsafe "c outlives every thread: each is joined below, before c goes" {
        arg := raw.PtrCast[OffChan, u8](raw.OfMut(mut c))
        for t, body in bodies {
            r := sys.ThreadStartJoin(body, arg, 1 << 20)
            Assert(r.err == core.SysErr.None)
            hs[t] = r.value
        }
    }
    scope s := env.io.Scope() {
        for _ in 0..tasks {
            s.go OffChanSend(env.io, &c)
            s.go OffChanRecv(env.io, &c)
        }
    }
    for t in 0..bodies.Len() {
        _ = Blocking(env.io, hs[t], OffChanJoin) else {
            Assert(false)
            0
        }
    }
    for {
        _ = c.ch.Recv(env.io) else break
        _ = c.got.FetchAdd(1, atomic.SeqCst)
    }
    Assert(c.sent.Load(atomic.SeqCst) == c.got.Load(atomic.SeqCst))
    Assert(c.got.Load(atomic.SeqCst) > 0)
    OffChan(ch, ..) := c
    ch.Free(a)
}

test "Chan Close, TrySend and ChanReady on a thread that is no task, buffered, under contention" (env: &System) {
    OffChanRun(env, 4, 4, &[OffChanThread], 200_000)
}

test "Chan Close, TrySend and ChanReady on a thread that is no task, rendezvous, under contention" (env: &System) {
    OffChanRun(env, 0, 4, &[OffChanThread], 200_000)
}

test "Chan Close, TrySend and ChanReady on four threads that are no task, under contention" (env: &System) {
    OffChanRun(env, 2, 4, &[OffChanThread, OffChanThread, OffChanThread, OffChanThread], 100_000)
}

test "Chan TryRecv on a thread that is no task, buffered, under contention" (env: &System) {
    OffChanRun(env, 4, 4, &[OffChanTakeThread], 200_000)
}

test "Chan TryRecv on a thread that is no task, rendezvous, under contention" (env: &System) {
    OffChanRun(env, 0, 4, &[OffChanTakeThread], 200_000)
}

test "Chan TryRecv beside TrySend on four threads that are no task, under contention" (env: &System) {
    OffChanRun(
        env,
        2,
        4,
        &[OffChanTakeThread, OffChanThread, OffChanTakeThread, OffChanThread],
        100_000,
    )
}
