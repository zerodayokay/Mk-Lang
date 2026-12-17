// Why: a thread std starts must give back what it holds once its entry
// returns; on Windows that is its thread handle, so a process that starts
// and ends many threads keeps its handle count bounded.
// What: test blocks of std.sys on Windows: the handle count across many
// detached and joined threads, ThreadInterrupt on a started thread's value
// while it runs and after it has ended, and what the values are.
// How: each block starts threads whose entry bumps a counter, waits until
// every entry has run, then polls HandleCount until it is back near the
// sample taken before (or a deadline passes). Run by `mk test
// --std=std.sys -run ThreadExit` (std/sys-threadexit_test.go).

import std.core
import std.raw

struct TeState {
    done: raw.Atomic[u64]
    hold: raw.Atomic[u64]
    id: raw.Atomic[u64]
}

var Te: TeState = Zero[TeState]()

// TeId records the calling thread's id, then counts its run.
TeId(arg: *u8) {
    Te.id.Store(ThreadId())
    _ = Te.done.Add(1)
}

// TeBump is a thread entry that counts its run and ends.
TeBump(arg: *u8) {
    _ = Te.done.Add(1)
}

// TeHold counts its run and then runs until hold is set.
TeHold(arg: *u8) {
    _ = Te.done.Add(1)
    for Te.hold.Load() == 0 {
        SleepNanos(1_000_000)
    }
}

// TeAwait waits until n entries have run since base; false after 10 s.
TeAwait(base: u64, n: u64): bool {
    t0 := Now()
    for Te.done.Load() - base < n {
        if Now() - t0 > 10_000_000_000 {
            return false
        }
        SleepNanos(1_000_000)
    }
    return true
}

// TeSettle polls HandleCount until it is at most limit and gives the last
// count read; it stops after 5 s.
TeSettle(limit: int): int {
    t0 := Now()
    var n := HandleCount()
    for n > limit && Now() - t0 < 5_000_000_000 {
        SleepNanos(2_000_000)
        n = HandleCount()
    }
    return n
}

test "ThreadExit 512 started threads that end give back their handles" {
    // A warm-up round first, so whatever the first threads make once
    // exists before the sample.
    base := Te.done.Load()
    for _ in 0..8 {
        Assert(ThreadStart(TeBump, raw.Null[u8](), 65536).err == core.SysErr.None)
    }
    Assert(TeAwait(base, 8))
    _ = TeSettle(0)
    before := HandleCount()
    Assert(before > 0)
    for i in 0..512 {
        Assert(ThreadStart(TeBump, raw.Null[u8](), 65536).err == core.SysErr.None)
        if i % 64 == 63 {
            Assert(TeAwait(base, Trunc[u64](i64(8 + i + 1))))
        }
    }
    Assert(TeAwait(base, 520))
    after := TeSettle(before + 16)
    Assert(after <= before + 16)
}

test "ThreadExit 256 joined threads give back their handles" {
    base := Te.done.Load()
    for _ in 0..4 {
        r := ThreadStartJoin(TeBump, raw.Null[u8](), 65536)
        Assert(r.err == core.SysErr.None)
        ThreadJoin(r.value)
    }
    _ = TeSettle(0)
    before := HandleCount()
    for _ in 0..256 {
        r := ThreadStartJoin(TeBump, raw.Null[u8](), 65536)
        Assert(r.err == core.SysErr.None)
        ThreadJoin(r.value)
    }
    Assert(Te.done.Load() - base == 260)
    after := TeSettle(before + 16)
    Assert(after <= before + 16)
}

test "ThreadExit 64 threads alive at once hold their handles only while they run" {
    base := Te.done.Load()
    _ = TeSettle(0)
    before := HandleCount()
    var vals: [64]i64 = [0; 64]
    for i in 0..64 {
        r := ThreadStart(TeHold, raw.Null[u8](), 65536)
        Assert(r.err == core.SysErr.None)
        Assert(r.value != 0)
        vals[i] = r.value
    }
    Assert(TeAwait(base, 64))
    // Every running thread can be interrupted through its value (it has no
    // synchronous call in progress, so nothing is cancelled).
    for i in 0..64 {
        Assert(ThreadInterrupt(Trunc[uint](vals[i])))
    }
    Te.hold.Store(1)
    after := TeSettle(before + 16)
    Assert(after <= before + 16)
    // An ended thread's value interrupts nothing and is no error.
    for i in 0..64 {
        Assert(ThreadInterrupt(Trunc[uint](vals[i])))
    }
    Assert(HandleCount() <= before + 16)
}

test "ThreadExit a started thread's value is its id, and a joined thread's an open handle" {
    base := Te.done.Load()
    r := ThreadStart(TeId, raw.Null[u8](), 65536)
    Assert(r.err == core.SysErr.None)
    Assert(TeAwait(base, 1))
    Assert(Cast[u64](r.value) == Te.id.Load())
    j := ThreadStartJoin(TeId, raw.Null[u8](), 65536)
    Assert(j.err == core.SysErr.None)
    ThreadJoin(j.value)
    Assert(Te.id.Load() != Cast[u64](r.value) && Te.id.Load() != 0)
    Assert(Te.done.Load() - base == 2)
}

test "ThreadExit interrupts sent while threads end and slots are reused all answer true, and no handle stays" {
    base := Te.done.Load()
    _ = TeSettle(0)
    before := HandleCount()
    var ids: [32]i64 = [0; 32]
    var started: u64 = 0
    for _ in 0..64 {
        for i in 0..32 {
            r := ThreadStart(TeBump, raw.Null[u8](), 65536)
            Assert(r.err == core.SysErr.None)
            ids[i] = r.value
        }
        started += 32
        // Interrupt every thread of the round, again and again, while they
        // run, end and give their table entries to the next round's.
        for Te.done.Load() - base < started {
            for i in 0..32 {
                Assert(ThreadInterrupt(Trunc[uint](ids[i])))
            }
        }
        for i in 0..32 {
            Assert(ThreadInterrupt(Trunc[uint](ids[i])))
        }
    }
    after := TeSettle(before + 16)
    Assert(after <= before + 16)
}
