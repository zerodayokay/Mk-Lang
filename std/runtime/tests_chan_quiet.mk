// Why: a wake-up that a channel loses can stay unseen while others use the
// channel, since the next call wakes the forgotten task by chance.
// What: test blocks where a sender and a receiver, both tasks, share a channel
// with two threads that are no task, and have to go on when the threads leave.
// How: the threads call TrySend, TryRecv and ChanReady until both tasks have
// begun, and then for a number of rounds that differs from channel to channel.
// After that nobody but the two tasks touches the channel. The last thread
// closes it when more values have arrived. If a task was forgotten, none do,
// and the block ends in its timeout.

import std.atomic
import std.core
import std.raw
import std.sys

// QuietRun is one channel with its counts. begun has a bit for each of the two
// tasks, and left is the number of threads that are done with the channel.
struct QuietRun {
    ch: core.Chan[OffBig]
    rounds: int
    begun: atomic.Atomic[i64]
    left: atomic.Atomic[i64]
    sent: atomic.Atomic[i64]
    got: atomic.Atomic[i64]
}

const QuietThreads: int = 2

// QuietThread runs on a thread of its own.
QuietThread(arg: *u8) {
    unsafe "arg is the test's QuietRun, live until the joins return" {
        c := raw.PtrCast[u8, QuietRun](arg)
        var i := 0
        for i < (*c).rounds {
            _ = core.ChanReady(&(*c).ch)
            r := (*c).ch.TrySend(OffBigOf(1)) else {
                Assert(false)
                none
            }
            if !r.IsSome() {
                _ = (*c).sent.FetchAdd(1, atomic.SeqCst)
            }
            v := (*c).ch.TryRecv() else {
                Assert(false)
                none
            }
            if v.IsSome() {
                _ = (*c).got.FetchAdd(1, atomic.SeqCst)
            }
            // The rounds count from when both tasks have begun.
            if (*c).begun.Load(atomic.SeqCst) == 3 {
                i += 1
            }
        }
        if (*c).left.FetchAdd(1, atomic.SeqCst) + 1 < Cast[i64](QuietThreads) {
            return
        }
        // One value may be on its way already, so a few more have to come.
        enough := (*c).got.Load(atomic.SeqCst) + 8
        for (*c).got.Load(atomic.SeqCst) < enough {
            sys.ThreadYield()
        }
        (*c).ch.Close()
    }
}

QuietSend(io: Io, c: &QuietRun) {
    _ = c.begun.FetchOr(1, atomic.SeqCst)
    for {
        c.ch.Send(io, OffBigOf(1)) else return
        _ = c.sent.FetchAdd(1, atomic.SeqCst)
    }
}

QuietRecv(io: Io, c: &QuietRun) {
    _ = c.begun.FetchOr(2, atomic.SeqCst)
    for {
        v := c.ch.Recv(io) else return
        Assert(v.w[0] == 1 && v.w[255] == 1)
        _ = c.got.FetchAdd(1, atomic.SeqCst)
    }
}

// QuietMany makes channels of capacity cap, one after another.
QuietMany(env: &System, cap: int, channels: int) {
    for n in 0..channels {
        a := env.heap.Alloc()
        var c := QuietRun(
            ch: core.Chan[OffBig].New(a, cap).Must(),
            rounds: 1 + n * 37 % 1500,
            begun: atomic.Atomic[i64].New(0),
            left: atomic.Atomic[i64].New(0),
            sent: atomic.Atomic[i64].New(0),
            got: atomic.Atomic[i64].New(0),
        )
        var hs: [QuietThreads]i64 = [0; QuietThreads]
        unsafe "c outlives every thread: each is joined below, before c goes" {
            arg := raw.PtrCast[QuietRun, u8](raw.OfMut(mut c))
            for t in 0..QuietThreads {
                r := sys.ThreadStartJoin(QuietThread, arg, 1 << 20)
                Assert(r.err == core.SysErr.None)
                hs[t] = r.value
            }
        }
        scope s := env.io.Scope() {
            s.go QuietSend(env.io, &c)
            s.go QuietRecv(env.io, &c)
        }
        for t in 0..QuietThreads {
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
        QuietRun(ch, ..) := c
        ch.Free(a)
    }
}

test "Chan tasks go on by themselves after threads that are no task, rendezvous" (env: &System) {
    QuietMany(env, 0, 40)
}

test "Chan tasks go on by themselves after threads that are no task, buffered" (env: &System) {
    QuietMany(env, 2, 40)
}
