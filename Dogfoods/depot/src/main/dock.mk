// Why: two loading lanes share a single forklift. A job can arrive while
// a previous job is still in progress.
// What: Dock calculates the departure times for two arrival orders.
// How: rotate the lead job behind the queue for handover, accumulate
// service times in place, then compare the physical spans with FIFO order.

import std.coll

CheckTimes(front: []int, back: []int): int {
    var prev := 0
    for part in [front, back] {
        for end in part {
            Assert(end >= prev)
            prev = end
        }
    }
    return prev
}

Dock(sys: &System, a: &Alloc, arena: &Arena, first: []int, second: []int): Problem!void {
    var inq := try coll.Deque[int].WithCapacity(arena, 4)
    var outq := try coll.HeapDeque[int].WithCapacity(a, 4)
    defer outq.Free(a)
    try inq.Reserve(first.Len())
    try outq.Reserve(a, second.Len())
    for duration in first {
        try inq.Push(duration)
    }
    for duration in second {
        try outq.Push(a, duration)
    }
    if head := inq.PopFront() {
        try inq.Push(head)
        *inq.GetMut(0).Must() += 1
    }
    if head := outq.PopFront() {
        try outq.Push(a, head)
        *outq.GetMut(0).Must() += 1
    }
    var inbound := 0
    for n in inq.IterMut() {
        inbound += *n
        *n = inbound
    }
    var outbound := inbound
    for n in outq.IterMut() {
        outbound += *n
        *n = outbound
    }
    p := inq.AsSlices()
    q := outq.AsSlices()
    Assert(CheckTimes(p.front, p.back) == inbound)
    Assert(CheckTimes(q.front, q.back) == (if second.Len() == 0 { 0 } else { outbound }))
    inq.ShrinkToFit()
    outq.ShrinkToFit(a)
    Assert(inq.Len() <= inq.Cap() && outq.Len() <= outq.Cap())
    for n in inq.Iter() {
        try sys.Print("in {end}\n", (end: *n))
    }
    for n in outq.Iter() {
        try sys.Print("out {end}\n", (end: *n))
    }
    inq.Clear()
    outq.Clear()
    Assert(inq.Len() + outq.Len() == 0)
}
