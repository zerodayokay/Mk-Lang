// Why: ThreadId answers from a cache keyed by stack address (tid.mk). A stale
// or misfiled entry would hand one thread another thread's id, which breaks
// every owner check built on it (a recursive mutex's owner, the runtime's
// carrier lookups).
// What: test blocks of std.sys on Linux: ThreadId equals gettid on the main
// thread; on threads std starts, run at once, at their entry, again from the
// same chunk, and from frames hundreds of KiB deeper (other cache chunks);
// on threads started one after another, which take over the stack table
// entries and stack mappings of the threads that ended before them; and the
// cache layout (every chunk hashes into the cache, every entry index fits).
// How: each check compares ThreadId with SlowThreadId (the gettid answer) and
// counts mismatches; the deep check recurses through frames whose buffers
// escape, so each frame keeps its stack bytes. Run by `mk test --std=std.sys
// --target x86_64-linux -run Tid`.

import std.core
import std.raw

struct TidState {
    runs: raw.Atomic[u64]
    bad: raw.Atomic[u64]
    // The last deep frame's buffer address: makes each frame's buffer escape.
    sink: raw.Atomic[u64]
}

var Tid: TidState = TidState(runs: raw.Atomic[u64].New(0), bad: raw.Atomic[u64].New(0), sink: raw.Atomic[u64].New(0))

// Frames of the deep check and the bytes each keeps: 64 x 4 KiB spans four 64 KiB cache chunks.
const TidDeepFrames: int = 64
const TidFrameBytes: int = 4096
// Stacks of the concurrent threads (room for the deep check) and of the reused ones.
const TidDeepStack: int = 1 << 20
const TidSmallStack: int = 1 << 16
// Threads run at once, and threads run one after another.
const TidConcurrent: int = 8
const TidSequential: int = 300
// How long a block waits for its threads.
const TidWaitNanos: i64 = 10_000_000_000
const TidPollNanos: i64 = 1_000_000

// TidCheck counts a mismatch between the cached and the kernel's answer for this frame's stack.
TidCheck() {
    var marker: u8 = 0
    var addr: uint = 0
    unsafe "the address of a local of this frame" {
        addr = raw.Addr(raw.OfMut(mut marker))
    }
    if ThreadId() != SlowThreadId(addr) {
        _ = Tid.bad.Add(1)
    }
}

// TidDeep checks at depth frames below the caller, each frame keeping TidFrameBytes.
TidDeep(depth: int): int {
    var buf: [4096]u8 = [0; 4096]
    buf[depth % TidFrameBytes] = Trunc[u8](depth)
    unsafe "the buffer's address, published only so the frame keeps it" {
        Tid.sink.Store(u64(raw.Addr(raw.OfMut(mut buf[0]))))
    }
    if depth == 0 {
        TidCheck()
        TidCheck()
        return int(buf[0])
    }
    return TidDeep(depth - 1) + int(buf[depth % TidFrameBytes])
}

// TidDeepEntry checks at entry, twice, deep, and at entry again.
TidDeepEntry(arg: *u8) {
    TidCheck()
    TidCheck()
    _ = TidDeep(TidDeepFrames)
    TidCheck()
    _ = Tid.runs.Add(1)
}

// TidShallowEntry checks at entry, twice.
TidShallowEntry(arg: *u8) {
    TidCheck()
    TidCheck()
    _ = Tid.runs.Add(1)
}

// TidAwait waits until n entries have run since base; false after TidWaitNanos.
TidAwait(base: u64, n: u64): bool {
    t0 := Now()
    for Tid.runs.Load() - base < n {
        if Now() - t0 > TidWaitNanos {
            return false
        }
        SleepNanos(TidPollNanos)
    }
    return true
}

test "Tid main thread: ThreadId is gettid" {
    bad := Tid.bad.Load()
    TidCheck()
    TidCheck()
    _ = TidDeep(TidDeepFrames / 4)
    Assert(Tid.bad.Load() == bad)
}

test "Tid concurrent threads: ThreadId is gettid at entry, again, and in deeper chunks" {
    bad := Tid.bad.Load()
    base := Tid.runs.Load()
    for _ in 0..TidConcurrent {
        Assert(ThreadStart(TidDeepEntry, raw.Null[u8](), TidDeepStack).err == core.SysErr.None)
    }
    Assert(TidAwait(base, u64(TidConcurrent)))
    Assert(Tid.bad.Load() == bad)
}

test "Tid reused entries and stacks: each new thread gets its own id" {
    bad := Tid.bad.Load()
    for _ in 0..TidSequential {
        base := Tid.runs.Load()
        Assert(ThreadStart(TidShallowEntry, raw.Null[u8](), TidSmallStack).err == core.SysErr.None)
        Assert(TidAwait(base, 1))
    }
    Assert(Tid.bad.Load() == bad)
}

// Chunks the layout check hashes: several times the cache words, so every bucket is reached many times.
const TidLayoutChunks: int = 4 * TidCacheSlots

test "Tid cache layout: every chunk hashes to a cache word and every entry index fits its field" {
    var seen: [TidCacheSlots]bool = [false; TidCacheSlots]
    for c in 0..TidLayoutChunks {
        b := TidBucket(Cast[u64](c))
        Assert(b >= 0 && b < TidCacheSlots)
        seen[b] = true
    }
    var hit := 0
    for s in seen {
        if s {
            hit += 1
        }
    }
    Assert(hit > TidCacheSlots / 2)
    Assert(Cast[u64](StackSlots + 1) <= TidIdxMask)
}
