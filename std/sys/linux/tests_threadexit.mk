// Why: a thread std starts must give back what it holds once its entry
// returns: on Linux its stack mapping (with the guard page) and its 64 KiB
// alternate signal stack, so a process that starts and ends many threads
// keeps its mapped memory bounded.
// What: test blocks of std.sys on Linux: the mapped bytes across many
// detached threads (started one batch at a time, and all at once), and
// across joined ones.
// How: TeMapped sums accessible (non-PROT_NONE) mappings in /proc/self/maps
// and TeThreads reads the Threads line of /proc/self/status; a block waits
// until every entry has run and the thread count is back to its sample, starts
// one more thread (whose start gives back what ended threads left), and
// compares the mapped bytes with the sample, measuring again for up to 10 s
// (TeSettle). Run by `mk test --std=std.sys --target x86_64-linux -run
// ThreadExit` (std/sys-threadexit_test.go).

import std.core
import std.raw

struct TeState {
    done: raw.Atomic[u64]
}

var Te: TeState = TeState(done: raw.Atomic[u64].New(0))

// TeBump is a thread entry that counts its run and ends.
TeBump(arg: *u8) {
    _ = Te.done.Add(1)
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

// TeQuiet waits, at most 2 s, until the process has at most want threads
// (nothing when want is 0: the count could not be read). Best effort: a
// thread the runtime starts meanwhile only ends the wait early, and
// TeSettle measures again.
TeQuiet(want: u64) {
    if want == 0 {
        return
    }
    t0 := Now()
    for TeThreads() > want && Now() - t0 < 2_000_000_000 {
        SleepNanos(1_000_000)
    }
}

// TeSettle gives the mapped bytes once they are below before + bound, or
// the last measure after 10 s: each try starts one thread (whose start
// gives back what ended threads left), waits for it, and measures.
TeSettle(before: u64, bound: u64): u64 {
    t0 := Now()
    for {
        threads := TeThreads()
        base := Te.done.Load()
        Assert(ThreadStart(TeBump, raw.Null[u8](), 1 << 16).err == core.SysErr.None)
        Assert(TeAwait(base, 1))
        TeQuiet(threads)
        m := TeMapped()
        if m < before + bound || Now() - t0 > 10_000_000_000 {
            return m
        }
        SleepNanos(5_000_000)
    }
}

// TeMapped sums the sizes of the process's accessible mappings (any of r/w/x
// set) in /proc/self/maps, skipping PROT_NONE reservations such as guard pages
// and uncommitted glibc malloc arena regions while counting every committed
// thread stack, alternate signal stack, and join record.
TeMapped(): u64 {
    o := OpenFile("/proc/self/maps", 0, false)
    if o.err != core.SysErr.None {
        return 0
    }
    var buf: [65536]u8 = [0; 65536]
    var total: u64 = 0
    var lo: u64 = 0
    var hi: u64 = 0
    var cur: u64 = 0
    var field := 0
    var pos: i64 = 0
    for {
        r := ReadSync(Trunc[uint](o.value), mut buf, pos)
        if r.err != core.SysErr.None || r.value <= 0 {
            break
        }
        n := Trunc[int](r.value)
        pos += r.value
        for i in 0..n {
            c := buf[i]
            if c == 10 {
                field = 0
                cur = 0
            } else if field == 0 && c == 45 {
                lo = cur
                cur = 0
                field = 1
            } else if field == 1 && c == 32 {
                hi = cur
                cur = 0
                field = 2
            } else if field < 2 {
                d: u64 = if c >= 97 { u64(c) - 87 } else { u64(c) - 48 }
                cur = cur * 16 + d
            } else if field < 5 {
                if c != 45 {
                    total += hi - lo
                    field = 5
                } else {
                    field += 1
                }
            }
        }
    }
    _ = Close(Trunc[uint](o.value))
    return total
}

// TeThreads is the Threads line of /proc/self/status; 0 when unread.
TeThreads(): u64 {
    o := OpenFile("/proc/self/status", 0, false)
    if o.err != core.SysErr.None {
        return 0
    }
    var buf: [8192]u8 = [0; 8192]
    r := ReadSync(Trunc[uint](o.value), mut buf, 0)
    _ = Close(Trunc[uint](o.value))
    if r.err != core.SysErr.None || r.value <= 0 {
        return 0
    }
    n := Trunc[int](r.value)
    key := "\nThreads:"
    for i in 0..n - key.Len() {
        var hit := true
        for k in 0..key.Len() {
            if buf[i + k] != key.Byte(k) {
                hit = false
                break
            }
        }
        if hit {
            var v: u64 = 0
            for j in i + key.Len()..n {
                c := buf[j]
                if c >= 48 && c <= 57 {
                    v = v * 10 + u64(c) - 48
                } else if c != 9 && c != 32 {
                    break
                }
            }
            return v
        }
    }
    return 0
}

// TeRound starts n detached threads with stacks of stack bytes, waits until
// all have run and (best effort) ended, then starts and waits for one
// more, whose start gives back what the ended ones left.
TeRound(n: int, stack: int) {
    threads := TeThreads()
    base := Te.done.Load()
    for _ in 0..n {
        Assert(ThreadStart(TeBump, raw.Null[u8](), stack).err == core.SysErr.None)
    }
    Assert(TeAwait(base, Trunc[u64](i64(n))))
    TeQuiet(threads)
    Assert(ThreadStart(TeBump, raw.Null[u8](), stack).err == core.SysErr.None)
    Assert(TeAwait(base, Trunc[u64](i64(n + 1))))
    TeQuiet(threads)
}

test "ThreadExit 256 detached threads, 32 at a time, give back their stacks and alternate stacks" {
    TeRound(8, 1 << 16)
    before := TeMapped()
    Assert(before > 0)
    for _ in 0..8 {
        TeRound(32, 1 << 16)
    }
    // A leak is 256 x (64 KiB stack + 64 KiB alternate stack), at least 32 MiB
    // committed (16 MiB for alternate stacks alone). Static mode leaves at most
    // one thread's mapping; system-libc mode can also commit 132 KiB per
    // contended glibc malloc arena.
    bound: u64 = if LibcBuild() { 6 << 20 } else { 2 << 20 }
    after := TeSettle(before, bound)
    Assert(after < before + bound)
}

test "ThreadExit 256 detached threads at once give back their stacks and alternate stacks" {
    TeRound(8, 1 << 20)
    before := TeMapped()
    TeRound(256, 1 << 20)
    // A leak is 256 x (1 MiB stack + 64 KiB alternate stack), at least 272 MiB
    // committed (16 MiB for alternate stacks alone). System-libc mode can also
    // commit 132 KiB per contended glibc malloc arena across the 256-thread
    // burst.
    bound: u64 = if LibcBuild() { 12 << 20 } else { 2 << 20 }
    after := TeSettle(before, bound)
    Assert(after < before + bound)
}

test "ThreadExit 128 joined threads give back their stacks and alternate stacks" {
    for _ in 0..4 {
        r := ThreadStartJoin(TeBump, raw.Null[u8](), 1 << 16)
        Assert(r.err == core.SysErr.None)
        ThreadJoin(r.value)
    }
    before := TeMapped()
    for _ in 0..128 {
        r := ThreadStartJoin(TeBump, raw.Null[u8](), 1 << 16)
        Assert(r.err == core.SysErr.None)
        ThreadJoin(r.value)
    }
    after := TeMapped()
    Assert(after < before + (2 << 20))
}

test "ThreadExit detached and joined threads mixed give back everything" {
    TeRound(8, 1 << 16)
    before := TeMapped()
    for _ in 0..16 {
        r := ThreadStartJoin(TeBump, raw.Null[u8](), 1 << 16)
        Assert(r.err == core.SysErr.None)
        TeRound(8, 1 << 16)
        ThreadJoin(r.value)
    }
    // A leak is 144 x (64 KiB stack + 64 KiB alternate stack), at least 18 MiB
    // committed (9 MiB for alternate stacks alone).
    bound: u64 = if LibcBuild() { 6 << 20 } else { 2 << 20 }
    after := TeSettle(before, bound)
    Assert(after < before + bound)
}
