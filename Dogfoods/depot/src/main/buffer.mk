// Why: a scanner with a small local buffer must tell a temporary refusal
// from a batch that can only be imported after more storage arrives.
// What: BufferPlan compares local, spill, one-refusal and persistent limits.
// How: encode each bin as a little-endian word. A failed append releases
// its partial batch before a retry. No transaction publishes a prefix.

import std.mem
import std.testing

Encoded(a: &Alloc, rows: []int): OutOfMemory!int {
    var wire := HeapList[u8].New(a)
    defer wire.Free(a)
    for id in rows {
        try wire.Push(a, Trunc[u8](id))
        try wire.Push(a, Trunc[u8](id >> 8))
    }
    var sum := 0
    for i in 0..rows.Len() {
        n := int(wire[2 * i]) + int(wire[2 * i + 1]) * 256
        Assert(n == rows[i])
        sum += n
    }
    return sum
}

Retry(source: &mem.Failing, rows: []int, expected: int): int {
    for attempt in 0..2 {
        sum := Encoded(source.Alloc(), rows) else continue
        Assert(sum == expected)
        return attempt
    }
    return 2
}

BufferPlan(sys: &System, a: &Alloc, rows: []int, options: []int): Problem!void {
    if options.Len() != 2 || options[0] > 2048 {
        fail Invalid
    }
    size := options[0]
    failure := options[1]
    var scratch: [2048]u8 = Zero()
    var fixed := mem.FixedHeap.New(mut scratch[..size])
    local := Encoded(fixed.Alloc(), rows) else { -1 }
    fixed.Reset()
    var spill := mem.Fallback.New(a, mut scratch[..size])
    expected := try Encoded(spill.Alloc(), rows)
    spill.Reset()
    Assert(local == -1 || local == expected)

    count := mem.Counting.New(a)
    once := mem.Failing.New(count.Alloc(), failure)
    persistent := mem.Failing.NewFrom(count.Alloc(), failure)
    transient := Retry(&once, rows, expected)
    stopped := Retry(&persistent, rows, expected)
    Assert(once.Failed() <= 1 && transient < 2)
    Assert(persistent.Requests() >= persistent.Failed())
    Assert(count.Live() == 0 && count.Bytes() == 0)
    totals := count.Totals()
    Assert(totals.alloc_requests + totals.grow_requests <= once.Requests() + persistent.Requests())
    try sys.Print(
        "sum {expected} local {fits} retry {transient} persistent {stopped}\n",
        (expected, fits: local >= 0, transient, stopped),
    )
}

struct Recovery {
    sum: int
    points: int
    fallback: int
    retried: int
    stopped: int
    peak: int
}

// A fixed heap gives each attempt the same starting layout. A resize
// refusal can still succeed by copying into a fresh buffer. Count those
// separately from batches that had to be read twice.
Sweep(store: &Arena, rows: []int, persistent: bool): OutOfMemory!Recovery {
    scratch := try store.Slice[u8](32 << 10)
    fixed := mem.FixedHeap.New(mut scratch)
    var sum := 0
    for bin in rows { sum += bin }
    var fallback := 0
    var retried := 0
    var stopped := 0
    // Two bytes per row, at most a resize and a fresh allocation per
    // append, plus the final attempt without a refusal.
    stats := testing.CheckAllocations(fixed.Alloc(), 0, rows.Len() * 4 + 1, persistent, fn(
        f: &mem.Failing,
        at: int,
    ) {
        attempt := Retry(f, rows, sum)
        if f.Failed() == 0 {
            Assert(attempt == 0 && at == f.Requests())
        } else if persistent {
            Assert(attempt == 2)
            stopped += 1
        } else if attempt == 0 {
            fallback += 1
        } else {
            Assert(attempt == 1)
            retried += 1
        }
    }) else {
        Panic("unexpected allocation sequence or retained scanner storage")
    }
    Assert(stats.points == fallback + retried + stopped)
    return Recovery(sum, points: stats.points, fallback, retried, stopped, peak: stats.peak)
}

Audit(sys: &System, store: &Arena, rows: []int, mode: str): Problem!void {
    if mode != "once" && mode != "persistent" { fail Invalid }
    r := try Sweep(store, rows, mode == "persistent")
    try sys.Print(
        "sum {sum} requests {requests} fallback {fallback} retried {retried} stopped {stopped} peak {peak}\n",
        (
            sum: r.sum,
            requests: r.points,
            fallback: r.fallback,
            retried: r.retried,
            stopped: r.stopped,
            peak: r.peak,
        ),
    )
}
