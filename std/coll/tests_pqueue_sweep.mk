// Why: a hole left by cancellation can put a smaller child below a
// larger parent. Moving owned values across holes must keep one owner.
// What: tests of PriorityQueue.Sweep and HeapPriorityQueue.SweepWith.
// How: compare against key counts, check each linear token by id, and
// count allocator requests and comparisons across each rebuild.

import std.mem

struct SweepJob {
    key: int
    comparisons: &Cell[int]
}

impl Ord for SweepJob {
    Less(&self, other: &SweepJob): bool {
        self.comparisons.Store(self.comparisons.Load() + 1)
        return self.key < other.key
    }
}

test "PriorityQueue.Sweep keeps a multiset in heap order without growing" (sys: &System) {
    requests := mem.Failing.New(sys.heap.Alloc(), -1)
    ar := try Arena.NewIn(requests.Alloc())
    defer ar.Free()
    comparisons := Cell[int].New(0)
    var q := PriorityQueue[SweepJob].New(&ar)
    for n in 0..129 {
        var counts := [0; 13]
        for i in 0..n {
            key := (n * 7 + i * 11) % 13
            try q.Push(SweepJob(key, comparisons: &comparisons))
            counts[key] += 1
        }
        // Exercise partial last levels, all kept, all removed and ties.
        for cutoff in [0, n % 7, if n % 5 == 0 { 13 } else { 9 }] {
            before := q.Len()
            calls := Cell[int].New(0)
            comparisons.Store(0)
            allocated := requests.Requests()
            dropped := q.Sweep(fn(x: &SweepJob): bool {
                calls.Store(calls.Load() + 1)
                return x.key >= cutoff
            })
            Assert(calls.Load() == before && requests.Requests() == allocated)
            Assert(comparisons.Load() <= 2 * before)
            var removed := 0
            for i in 0..cutoff {
                removed += counts[i]
                counts[i] = 0
            }
            Assert(dropped == removed && q.Len() == before - removed)
            for i in 0..13 {
                if counts[i] > 0 {
                    Assert(q.Peek().Must().key == i && q.Pop().Must().key == i)
                    counts[i] -= 1
                    break
                }
            }
        }
        for i in 0..13 {
            for _ in 0..counts[i] {
                Assert(q.Pop().Must().key == i)
            }
        }
        Assert(q.Pop().IsNone() && q.Peek().IsNone())
    }
}

// CrTok has no Free implementation. Its owner has to account for every
// token, whether it is rejected, popped or still queued at teardown.
SweepClose(closed: &Cell[u64], t: CrTok) {
    bit := u64(1) << CrClose(t)
    Assert((closed.Load() & bit) == 0)
    closed.Store(closed.Load() | bit)
}

test "HeapPriorityQueue.SweepWith hands each rejected token to release once" (sys: &System) {
    count := mem.Counting.New(sys.heap.Alloc())
    requests := mem.Failing.New(count.Alloc(), -1)
    a := requests.Alloc()
    var q := HeapPriorityQueue[CrTok].New(a)
    onerr q.FreeEach(a, fn(t: CrTok) { _ = CrClose(t) })
    closed := Cell[u64].New(0)
    for i in 0..64 {
        t := CrTok(n: i * 43 % 64)
        q.Push(a, t) else {
            _ = CrClose(t)
            fail OutOfMemory
        }
    }
    before := requests.Requests()
    rejected := q.SweepWith(
        fn(t: &CrTok): bool { return t.n % 2 == 0 },
        fn(t: CrTok) { SweepClose(&closed, t) },
    )
    Assert(rejected == 32 && q.Len() == 32 && closed.Load() == 0xAAAAAAAAAAAAAAAA)
    Assert(requests.Requests() == before)
    for i in 0..16 {
        t := q.Pop().Must()
        Assert(t.n == 2 * i)
        SweepClose(&closed, t)
    }
    q.FreeEach(a, fn(t: CrTok) { SweepClose(&closed, t) })
    Assert(closed.Load() == 0xFFFFFFFFFFFFFFFF && count.Live() == 0 && count.Bytes() == 0)
}

test "HeapPriorityQueue.SweepWith releases owned buffers and keeps room for reuse" (sys: &System) {
    count := mem.Counting.New(sys.heap.Alloc())
    a := count.Alloc()
    var q := HeapPriorityQueue[CrKey].New(a)
    onerr q.Free(a)
    for i in 0..32 {
        key := try CrNewKey(a, 31 - i)
        q.Push(a, key) else {
            key.Free(a)
            fail OutOfMemory
        }
    }
    capacity := q.cap
    removed := q.SweepWith(
        fn(k: &CrKey): bool { return k.id % 3 == 0 },
        fn(k: CrKey) { k.Free(a) },
    )
    Assert(removed == 21 && q.Len() == 11 && q.cap == capacity)
    for i in 0..11 {
        k := q.Pop().Must()
        Assert(k.id == 3 * i)
        k.Free(a)
    }
    Assert(count.Live() == 1)
    q.FreeEmpty(a)
    Assert(count.Live() == 0 && count.Bytes() == 0)
}

struct SweepEmpty {}

impl Ord for SweepEmpty {
    Less(&self, other: &SweepEmpty): bool {
        return false
    }
}

test "PriorityQueue.Sweep visits zero-size elements individually" (sys: &System) {
    var q := PriorityQueue[SweepEmpty].New(sys.arena)
    for _ in 0..19 {
        try q.Push(SweepEmpty())
    }
    calls := Cell[int].New(0)
    n := q.Sweep(fn(x: &SweepEmpty): bool {
        calls.Store(calls.Load() + 1)
        return calls.Load() % 2 == 0
    })
    Assert(n == 10 && calls.Load() == 19 && q.Len() == 9)
    for _ in 0..9 {
        Assert(q.Pop().IsSome())
    }
    Assert(q.Pop().IsNone())
}

SweepBuild(ar: &Arena): OutOfMemory!int {
    var q := PriorityQueue[int].New(ar)
    for x in [6, 3, 9, 4, 1, 2, 7, 5, 8] {
        try q.Push(x)
    }
    var code := q.Sweep(fn(x: &int): bool { return *x % 2 == 0 })
    for x := q.Pop() {
        code = code * 10 + x
    }
    return code
}

const SweepCode = SweepBuild(EvalArena()).Must()

test "PriorityQueue.Sweep agrees at compile time and run time" (sys: &System) {
    Assert(SweepCode == 52468 && try SweepBuild(sys.arena) == SweepCode)
}
