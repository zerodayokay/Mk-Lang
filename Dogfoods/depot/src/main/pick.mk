// Why: a closure can invalidate multiple requests for the same bin.
// What: Pick prints the first wave in aisle order, the recent stops and
// how much work survives for a second wave.
// How: compare cancellation against a bounded set of closed bins and
// drain the same priority run from both arena and owning queues.

import std.coll

const Wave = 8

Pick(sys: &System, a: &Alloc, arena: &Arena, jobs: []int, closures: []int): Problem!void {
    var closed := coll.HeapSet[int].New(a)
    defer closed.Free(a)
    for id in closures {
        _ = try closed.Add(a, id)
    }
    var plan := coll.PriorityQueue[int].New(arena)
    var work := coll.HeapPriorityQueue[int].New(a)
    onerr work.Free(a)
    for id in jobs {
        try plan.Push(id)
        try work.Push(a, id)
    }
    dropped := Cell[int].New(0)
    n := plan.Sweep(fn(bin: &int): bool { return !closed.Has(bin) })
    rejected := work.SweepWith(
        fn(bin: &int): bool { return !closed.Has(bin) },
        fn(bin: int) {
            Assert(closed.Has(&bin))
            dropped.Store(dropped.Load() + 1)
        },
    )
    Assert(n == rejected && n == dropped.Load())
    Assert(plan.Len() == work.Len() && n + plan.Len() == jobs.Len())
    try sys.Print("cancelled {n} queued {queued}\n", (n, queued: plan.Len()))
    if work.Len() == 0 {
        plan.Clear()
        work.Clear()
        work.Free(a)
        return
    }

    var recent := coll.FixedRing[int, 3].New([0, 0, 0])
    for _ in 0..Wave {
        next := work.Peek() else break
        Assert(*plan.Peek().Must() == *next)
        id := work.Pop().Must()
        Assert(plan.Pop().Must() == id)
        _ = recent.Overwrite(id)
        try sys.Print("pick {id}\n", (id))
    }
    if recent.Len() > 0 {
        id := recent.PopFront().Must()
        try sys.Print("resume {id}\n", (id))
    }
    recent.Clear()
    var remaining := 0
    for bin := plan.Pop() {
        remaining += bin
    }
    try sys.Print("later {later} bin-sum {remaining}\n", (later: work.Len(), remaining))
    if work.Len() == 0 {
        work.FreeEmpty(a)
    } else {
        work.FreeEach(a, fn(bin: int) { remaining -= bin })
        Assert(remaining == 0)
    }
}
