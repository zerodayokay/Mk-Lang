// Why: retries and fallback allocations can hide a refusal from a test
// that stops on the first successful result.
// What: CheckAllocations covers growth, repeat failures, bounds and leaks.
// How: run a real list, then inspect an outstanding arena while it is
// still live and after releasing it. No allocation escapes the test.

import std.mem

test "CheckAllocations visits each initial allocation and growing resize" (sys: &System) {
    for persistent in [false, true] {
        storage := try sys.arena.Slice[u8](65536)
        fixed := mem.Fixed.New(storage)
        var visits := 0
        result := try CheckAllocations(fixed.Alloc(), 0, 8, persistent, fn(
            f: &mem.Failing,
            at: int,
        ) {
            Assert(at == visits)
            visits += 1
            alloc := f.Alloc()
            var xs := HeapList[int].WithCapacity(alloc, 1) else {
                Assert(at == 0 && f.Failed() == 1)
                return
            }
            defer xs.Free(alloc)
            xs.Push(alloc, 42).Must()
            // Growth first tries an in-place resize, then a replacement
            // buffer. Fixed can grow its last allocation in place.
            xs.Reserve(alloc, 4096) else {
                Assert(persistent && at == 1 && f.Failed() == 2)
                Assert(xs.Len() == 1 && xs.Cap() == 1 && xs.Items()[0] == 42)
                return
            }
            if at == 1 {
                Assert(!persistent && f.Failed() == 1 && f.Requests() == 3)
            } else {
                Assert(at == 2 && f.Failed() == 0 && f.Requests() == 2)
            }
            Assert(xs.Items()[0] == 42 && xs.Cap() >= 4097)
        })
        Assert(visits == 3 && result.points == 2 && result.peak >= 4097 * 8)
    }
}

test "CheckAllocations includes successful retries and skipped setup" (sys: &System) {
    var n := 0
    result := try CheckAllocations(sys.heap.Alloc(), 1, 3, false, fn(f: &mem.Failing, at: int) {
        var a := Arena.NewIn(f.Alloc()).Must()
        defer a.Free()
        n += 1
        var b := Arena.NewIn(f.Alloc()) else { Arena.NewIn(f.Alloc()).Must() }
        b.Free()
        Assert(f.Failed() == if at == 1 { 1 } else { 0 })
    })
    Assert(n == 2 && result.points == 1 && result.peak > 0)
}

NoRequests(f: &mem.Failing, at: int) {
    Assert(f.Requests() == 0 && f.Failed() == 0)
}

test "CheckAllocations diagnoses a missing final run and an invalid prefix" (sys: &System) {
    heap := sys.heap.Alloc()
    empty := try CheckAllocations(heap, 0, 1, false, NoRequests)
    Assert(empty.points == 0 && empty.peak == 0)
    for first in [-1, 1, 2] {
        match CheckAllocations(heap, first, 2, true, NoRequests) {
            err(AllocationLimit(at, requests)) { Assert(at == first && requests == 0) }
            _ { Assert(false) }
        }
    }
    match CheckAllocations(heap, 0, 1, false, fn(f: &mem.Failing, at: int) {
        var a := Arena.NewIn(f.Alloc()) else return
        a.Free()
    }) {
        err(AllocationLimit(at, requests)) { Assert(at == 1 && requests == 1) }
        _ { Assert(false) }
    }
}

test "CheckAllocations reports the offending point and live storage" (sys: &System) {
    counter := mem.Counting.New(sys.heap.Alloc())
    var a := try Arena.NewIn(counter.Alloc())
    match CheckReleased(&counter, 7) {
        err(AllocationLeak(at, blocks, bytes)) {
            Assert(at == 7 && blocks == 1 && bytes == counter.Bytes() && bytes > 0)
        }
        ok(_) { Assert(false) }
    }
    a.Free()
    try CheckReleased(&counter, 7)
}
