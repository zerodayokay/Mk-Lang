// Why: a Ready that waits for either direction sits on its descriptor's
// both-direction wait list, which the poller reads at every edge while
// other carriers add to it; no such waiter may be lost or woken twice.
// What: test blocks that park many both-direction and read-only Ready
// waiters on one pipe at once, round after round, on Linux (io_uring or
// epoll, MK_IO) and macOS (kqueue); elsewhere they check nothing.
// How: each round parks the waiters, writes one byte, and wants every
// waiter to return with ReadyRead before a deadline, then drains the byte;
// a lost waiter shows as Canceled at the deadline.

import std.atomic
import std.core
import std.rt
import std.sys

// RbWait parks on fd for events and counts a return with ReadyRead in got;
// a cancel (the round's deadline) counts in lost.
RbWait(io: Io, fd: uint, events: u32, got: &atomic.Atomic[i64], lost: &atomic.Atomic[i64]) {
    ev := Ready(io, fd, events) else {
        _ = lost.FetchAdd(1, atomic.SeqCst)
        return
    }
    if (ev & ReadyRead) != 0 {
        _ = got.FetchAdd(1, atomic.SeqCst)
    }
}

// RbWrite writes one byte to wh after the waiters had time to park.
RbWrite(io: Io, wh: uint) {
    io.Sleep(core.DurationOf(2_000_000)) else {}
    var b: [1]u8 = [0x41]
    _ = core.IoWrite(io, wh, &b, -1)
}

// RbRounds runs rounds rounds of both waiters for ReadyRead | ReadyWrite
// and reads waiters for ReadyRead on one pipe's read end.
RbRounds(env: &System, rounds: int, both: int, reads: int) {
    if !core.IsNative(env.io) || (Target.os != core.Os.Linux && Target.os != core.Os.Macos) {
        return
    }
    p := sys.Pipe()
    Assert(p.err == core.SysErr.None)
    rfd := Trunc[uint](p.value)
    wfd := Trunc[uint](p.os)
    wh := rt.NewHandle(wfd, false)
    rh := rt.NewHandle(rfd, false)
    for _ in 0..rounds {
        got := atomic.Atomic[i64].New(0)
        lost := atomic.Atomic[i64].New(0)
        scope s := env.io.Scope() {
            s.CancelAfter(core.DurationOf(5_000_000_000))
            for _ in 0..both {
                s.go RbWait(env.io, rfd, ReadyRead | ReadyWrite, &got, &lost)
            }
            for _ in 0..reads {
                s.go RbWait(env.io, rfd, ReadyRead, &got, &lost)
            }
            s.go RbWrite(env.io, wh)
        }
        Assert(lost.Load(atomic.SeqCst) == 0)
        Assert(got.Load(atomic.SeqCst) == i64(both + reads))
        var buf: [1]u8 = [0]
        r := core.IoRead(env.io, rh, mut buf, -1)
        Assert(r.err == core.SysErr.None && r.value == 1 && buf[0] == 0x41)
    }
    rt.Abandon(rh)
    rt.Abandon(wh)
}

test "Runtime Ready both directions: waiters on one pipe all wake, 200 rounds of 8 and 8" (env: &System) {
    RbRounds(env, 200, 8, 8)
}

test "Runtime Ready both directions: both-direction waiters alone, 200 rounds of 16" (env: &System) {
    RbRounds(env, 200, 16, 0)
}
