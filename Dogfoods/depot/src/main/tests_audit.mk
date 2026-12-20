// Why: an allocation refusal can change the number of attempts even
// when a batch succeeds. All attempts must free their working buffers.
// What: scanner reports for every power of two up to the manifest limit.
// How: compare single and persistent failures with a direct bin sum and
// confirm that the heap returns to its starting size between manifests.

import std.testing

test "depot scanner audit releases the full manifest after each sweep" (sys: &System) {
    xs := try sys.arena.Slice[int](Limit)
    for i in 0..Limit {
        xs[i] = i
    }
    var n := 0
    for n <= Limit {
        before := testing.LiveHeap()
        var store := try Arena.New(sys.heap)
        onerr store.Free()
        mark := store.Mark()
        once := try Sweep(&store, xs[..n], false)
        store.Rewind(mark)
        always := try Sweep(&store, xs[..n], true)
        store.Free()
        after := testing.LiveHeap()
        Assert(before.bytes == after.bytes && before.count == after.count)
        Assert(once.sum == n * (n - 1) / 2 && once.sum == always.sum)
        Assert(once.points == always.points)
        Assert(once.peak >= always.peak && always.peak >= 2 * n)
        Assert(once.retried + once.fallback == once.points && once.stopped == 0)
        Assert(always.stopped == always.points && always.retried == 0 && always.fallback == 0)
        if n == 0 {
            Assert(once.points == 0)
            n = 1
        } else {
            Assert(once.retried == 1)
            n *= 2
        }
    }
}
