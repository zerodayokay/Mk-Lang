// Why: a scanner with a small local buffer must tell a temporary refusal
// from a batch that can only be imported after more storage arrives.
// What: BufferPlan compares local, spill, one-refusal and persistent limits.
// How: encode each bin as a little-endian word. A failed append releases
// its partial batch before a retry. No transaction publishes a prefix.

import std.mem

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
