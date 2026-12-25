// Why: a deque's ring wraps around the end of its buffer, so Reserve and
// ShrinkToFit must move the two runs of a wrapped ring into a buffer of
// another size and keep the order from the front.
// What: tests of Deque and HeapDeque WithCapacity, Reserve, Cap and
// ShrinkToFit over every layout of the ring (empty, unwrapped at the start
// or past it, wrapped with the shorter run at either end, full), with growth
// and shrinking in place, into a new buffer and through an allocator that
// never resizes; OutOfMemory with the deque unchanged; zero-size and linear
// elements; and the panics of a negative count and a wrong allocator.
// How: run by `mk test --std=std.coll` with the counting heap, so a leak
// fails with exit 102. A layout is k values pushed at the front of a deque
// made with WithCapacity(cap), then b at the back, so value i from the front
// is i - k. Helper names start with Cp, because every file of std/coll is
// one module.

import std.mem
import std.raw

// CpPow2 is the smallest power of two at or above n, for n >= 1.
CpPow2(n: int): int {
    var c := 1
    for c < n {
        c *= 2
    }
    return c
}

// CpFit is the capacity ShrinkToFit gives n values: 0 when empty, else
// CpPow2(n).
CpFit(n: int): int {
    if n == 0 { return 0 }
    return CpPow2(n)
}

// CpRings are the layouts: (cap, k, b, r), r the count reserved.
const CpRings: [12][4]int = [
    [8, 1, 5, 3],
    [8, 1, 5, 20],
    [8, 5, 1, 3],
    [8, 5, 1, 20],
    [8, 4, 4, 1],
    [8, 4, 4, 9],
    [8, 0, 6, 2],
    [8, 0, 6, 3],
    [8, 3, 0, 40],
    [4, 0, 0, 3],
    [0, 0, 0, 5],
    [16, 9, 6, 17],
]

// CpSameFrom checks that front and back, read in order, are the values
// from -k up.
CpSameFrom(front: []int, back: []int, k: int, n: int) {
    Assert(front.Len() + back.Len() == n)
    for i in 0..front.Len() {
        Assert(front[i] == i - k)
    }
    for i in 0..back.Len() {
        Assert(back[i] == front.Len() + i - k)
    }
}

// CpDequeReserve builds one layout in ar, with another block after the
// ring unless last, reserves r, and checks the capacity, the order and that
// the r pushes promised keep the buffer.
CpDequeReserve(ar: &Arena, cap: int, k: int, b: int, r: int, last: bool): OutOfMemory!void {
    var d := try Deque[int].WithCapacity(ar, cap)
    Assert(d.Cap() == cap)
    for i in 0..k {
        try d.PushFront(-1 - i)
    }
    for i in 0..b {
        try d.Push(i)
    }
    if !last {
        _ = try ar.Slice[u8](1)
    }
    n := k + b
    try d.Reserve(r)
    want := if r <= cap - n { cap } else { CpPow2(n + r) }
    Assert(d.Cap() == want && d.Len() == n)
    for i in 0..n {
        Assert(*d.Get(i).Must() == i - k)
    }
    for i in 0..r {
        try d.Push(b + i)
    }
    Assert(d.Cap() == want && d.Len() == n + r)
    s := d.AsSlices()
    CpSameFrom(s.front, s.back, k, n + r)
}

// CpDequeShrink builds one layout in ar, pops p values from the front,
// shrinks the deque and checks it: fitted when the ring is the arena's last
// block, else at its old capacity, with its values in order either way.
CpDequeShrink(ar: &Arena, cap: int, k: int, b: int, p: int, last: bool): OutOfMemory!void {
    var d := try Deque[int].WithCapacity(ar, cap)
    for i in 0..k {
        try d.PushFront(-1 - i)
    }
    for i in 0..b {
        try d.Push(i)
    }
    for _ in 0..p {
        _ = d.PopFront()
    }
    if !last {
        _ = try ar.Slice[u8](1)
    }
    n := k + b - p
    d.ShrinkToFit()
    want := if last { CpFit(n) } else { cap }
    Assert(d.Cap() == want && d.Len() == n)
    s := d.AsSlices()
    CpSameFrom(s.front, s.back, k - p, n)
    // It keeps working as a ring: both ends grow again.
    try d.PushFront(-1 - k)
    try d.Push(b)
    Assert(*d.Get(0).Must() == -1 - k && *d.Get(n + 1).Must() == b)
}

// CpHeapDequeReserve is CpDequeReserve on an allocator whose live bytes c
// counts, and then shrinks the deque back to fit.
CpHeapDequeReserve(
    c: &mem.Counting,
    a: &Alloc,
    cap: int,
    k: int,
    b: int,
    r: int,
): OutOfMemory!void {
    var d := try HeapDeque[int].WithCapacity(a, cap)
    onerr d.Free(a)
    Assert(d.Cap() == cap && c.Bytes() == cap * 8)
    for i in 0..k {
        try d.PushFront(a, -1 - i)
    }
    for i in 0..b {
        try d.Push(a, i)
    }
    n := k + b
    try d.Reserve(a, r)
    want := if r <= cap - n { cap } else { CpPow2(n + r) }
    Assert(d.Cap() == want && d.Len() == n && c.Bytes() == want * 8)
    for i in 0..n {
        Assert(*d.Get(i).Must() == i - k)
    }
    for i in 0..r {
        try d.Push(a, b + i)
    }
    Assert(d.Cap() == want && c.Bytes() == want * 8)
    s := d.AsSlices()
    CpSameFrom(s.front, s.back, k, n + r)
    // Drop the pushes and a front value, so the ring is off its start.
    for _ in 0..r {
        _ = d.Pop()
    }
    if n > 0 {
        _ = d.PopFront()
    }
    m := d.Len()
    d.ShrinkToFit(a)
    Assert(d.Cap() == CpFit(m) && c.Bytes() == CpFit(m) * 8)
    t := d.AsSlices()
    CpSameFrom(t.front, t.back, k - (n - m), m)
    d.Free(a)
}

test "Deque.Reserve grows every ring layout to the capacity it promises, in place and into a new buffer, and keeps the order" (sys: &System) {
    for row in CpRings {
        var ar := try Arena.New(sys.heap)
        defer ar.Free()
        try CpDequeReserve(&ar, row[0], row[1], row[2], row[3], true)
        try CpDequeReserve(&ar, row[0], row[1], row[2], row[3], false)
    }
    var d := try Deque[int].WithCapacity(sys.arena, 5)
    Assert(d.Cap() == 8)
    var e := try Deque[int].WithCapacity(sys.arena, 1)
    Assert(e.Cap() == 1)
    try e.Push(1)
    try e.PushFront(0)
    Assert(e.Cap() == 2 && *e.Get(0).Must() == 0 && *e.Get(1).Must() == 1)
}

test "Deque.ShrinkToFit fits every ring layout when the ring is the arena's last block, and keeps its buffer otherwise" (sys: &System) {
    for row in CpRings {
        var ar := try Arena.New(sys.heap)
        defer ar.Free()
        cap := row[0] + row[3]
        k := row[1]
        b := row[2]
        p := if k + b > 0 { 1 } else { 0 }
        try CpDequeShrink(&ar, CpPow2(cap), k, b, p, true)
        try CpDequeShrink(&ar, CpPow2(cap), k, b, p, false)
    }
    // Emptied, a last block gives its whole buffer back.
    var last := try Arena.New(sys.heap)
    defer last.Free()
    var d := try Deque[int].WithCapacity(&last, 64)
    try d.Push(1)
    _ = d.Pop()
    d.ShrinkToFit()
    Assert(d.Cap() == 0 && d.Len() == 0)
    try d.PushFront(3)
    Assert(*d.Get(0).Must() == 3)
}

test "HeapDeque.WithCapacity, Reserve and ShrinkToFit keep every ring layout in order, and the live bytes follow the capacity" (sys: &System) {
    var c := mem.Counting.New(sys.heap.Alloc())
    for row in CpRings {
        try CpHeapDequeReserve(&c, c.Alloc(), row[0], row[1], row[2], row[3])
    }
    Assert(c.Live() == 0)
    // An allocator that never resizes in place: every change copies.
    rg := CpRigid(inner: raw.Of(c.Alloc()))
    ra := CpRigidOf(&rg)
    for row in CpRings {
        try CpHeapDequeReserve(&c, &ra, row[0], row[1], row[2], row[3])
    }
    Assert(c.Live() == 0)
}

test "HeapDeque.Reserve asks nothing for the pushes it promises, at either end" (sys: &System) {
    var f := mem.Failing.New(sys.heap.Alloc(), -1)
    a := f.Alloc()
    var d := HeapDeque[int].New(a)
    onerr d.Free(a)
    try d.Reserve(a, 100)
    r0 := f.Requests()
    Assert(d.Cap() == 128)
    for i in 0..64 {
        try d.Push(a, i)
        try d.PushFront(a, -1 - i)
    }
    Assert(f.Requests() == r0 && d.Cap() == 128 && d.Len() == 128)
    for i in 0..128 {
        Assert(*d.Get(i).Must() == i - 64)
    }
    d.Free(a)
}

test "HeapDeque.WithCapacity, Reserve and ShrinkToFit out of memory leave the deque as it was" (sys: &System) {
    var c := mem.Counting.New(sys.heap.Alloc())
    var f0 := mem.Failing.NewFrom(c.Alloc(), 0)
    var failed := false
    d0 := HeapDeque[int].WithCapacity(f0.Alloc(), 8) else {
        failed = true
        HeapDeque[int].New(f0.Alloc())
    }
    Assert(failed && d0.Cap() == 0 && c.Live() == 0)
    d0.FreeEmpty(f0.Alloc())
    // Request 0 is WithCapacity's; every later one fails.
    var f := mem.Failing.NewFrom(c.Alloc(), 1)
    a := f.Alloc()
    {
        var d := try HeapDeque[int].WithCapacity(a, 8)
        defer d.Free(a)
        for i in 0..3 {
            try d.PushFront(a, -1 - i)
        }
        for i in 0..5 {
            try d.Push(a, i)
        }
        failed = false
        d.Reserve(a, 1) else {
            failed = true
        }
        Assert(failed && d.Cap() == 8 && d.Len() == 8 && c.Bytes() == 64)
        failed = false
        d.Reserve(a, 0x7FFFFFFFFFFFFFFF) else {
            failed = true
        }
        Assert(failed && d.Cap() == 8 && c.Bytes() == 64)
        s := d.AsSlices()
        CpSameFrom(s.front, s.back, 3, 8)
    }
    // On an allocator that never resizes, the shrink's new buffer (request
    // 1) fails and the deque keeps its own.
    rg := CpRigid(inner: raw.Of(c.Alloc()))
    ra := CpRigidOf(&rg)
    var g := mem.Failing.New(&ra, 1)
    b := g.Alloc()
    {
        var e := try HeapDeque[int].WithCapacity(b, 64)
        defer e.Free(b)
        for i in 0..3 {
            try e.PushFront(b, -1 - i)
        }
        for i in 0..2 {
            try e.Push(b, i)
        }
        e.ShrinkToFit(b)
        Assert(g.Failed() == 1 && e.Cap() == 64 && c.Bytes() == 512)
        t := e.AsSlices()
        CpSameFrom(t.front, t.back, 3, 5)
        e.ShrinkToFit(b)
        Assert(e.Cap() == 8 && c.Bytes() == 64)
        u := e.AsSlices()
        CpSameFrom(u.front, u.back, 3, 5)
    }
    Assert(c.Live() == 0)
}

test "Deque.Reserve and WithCapacity out of memory leave the deque as it was" (sys: &System) {
    var f := mem.Failing.NewFrom(sys.heap.Alloc(), 1)
    var ar := try Arena.NewIn(f.Alloc())
    defer ar.Free()
    var d := try Deque[int].WithCapacity(&ar, 4)
    try {
        d.PushFront(-1)
        d.Push(0)
        d.Push(1)
    }
    var failed := false
    d.Reserve(1 << 20) else {
        failed = true
    }
    Assert(failed && d.Cap() == 4 && d.Len() == 3)
    failed = false
    d.Reserve(0x7FFFFFFFFFFFFFFF) else {
        failed = true
    }
    Assert(failed && d.Cap() == 4)
    s := d.AsSlices()
    CpSameFrom(s.front, s.back, 1, 3)
    failed = false
    big := Deque[int].WithCapacity(&ar, 1 << 20) else {
        failed = true
        Deque[int].New(&ar)
    }
    Assert(failed && big.Cap() == 0)
}

test "HeapDeque.Reserve and ShrinkToFit move linear elements of a wrapped ring" (sys: &System) {
    var c := mem.Counting.New(sys.heap.Alloc())
    rg := CpRigid(inner: raw.Of(c.Alloc()))
    ra := CpRigidOf(&rg)
    a := &ra
    var d := try HeapDeque[CpTok].WithCapacity(a, 8)
    onerr d.FreeEach(a, fn(t: CpTok) { _ = CpClose(t) })
    for i in 0..3 {
        t := CpOpen(-1 - i)
        onerr CpDrop(t)
        try d.PushFront(a, t)
    }
    for i in 0..4 {
        t := CpOpen(i)
        onerr CpDrop(t)
        try d.Push(a, t)
    }
    try d.Reserve(a, 20)
    Assert(d.Cap() == 32 && c.Bytes() == 256)
    for i in 0..7 {
        Assert(d.Get(i).Must().n == i - 3)
    }
    _ = CpClose(d.PopFront().Must())
    d.ShrinkToFit(a)
    Assert(d.Cap() == 8 && c.Bytes() == 64)
    for i in 0..6 {
        Assert(d.Get(i).Must().n == i - 2)
    }
    var sum := 0
    d.FreeEach(a, fn(t: CpTok) { sum += CpClose(t) })
    Assert(sum == 3 && c.Live() == 0)
}

test "Deque and HeapDeque of a zero-size element reserve and shrink without memory" (sys: &System) {
    var d := try Deque[CpZ].WithCapacity(sys.arena, 3)
    Assert(d.Cap() >= 3)
    for _ in 0..5 {
        try d.Push(CpZ())
    }
    try d.Reserve(100)
    d.ShrinkToFit()
    Assert(d.Len() == 5 && d.Cap() >= 5)
    var c := mem.Counting.New(sys.heap.Alloc())
    a := c.Alloc()
    var h := try HeapDeque[CpZ].WithCapacity(a, 3)
    onerr h.Free(a)
    try h.Reserve(a, 10)
    for _ in 0..10 {
        try h.PushFront(a, CpZ())
    }
    h.ShrinkToFit(a)
    Assert(h.Len() == 10 && h.Cap() >= 10 && c.Live() == 0)
    h.Free(a)
}

test "HeapDeque.Reserve and ShrinkToFit that fit do not look at the allocator" (sys: &System) {
    a := sys.heap.Alloc()
    w := sys.arena.Alloc()
    var d := try HeapDeque[int].WithCapacity(a, 4)
    onerr d.Free(a)
    for i in 0..4 {
        try d.Push(a, i)
    }
    try d.Reserve(w, 0)
    d.ShrinkToFit(w)
    Assert(d.Cap() == 4)
    d.Free(a)
}

test "HeapDeque.Reserve that grows with another allocator panics [exit 101: wrong allocator: HeapDeque.Reserve]" (sys: &System) {
    a := sys.heap.Alloc()
    var d := HeapDeque[int].New(a)
    d.Reserve(sys.arena.Alloc(), 1) else {
    }
    d.Free(a)
}

test "HeapDeque.ShrinkToFit with another allocator panics [exit 101: wrong allocator: HeapDeque.ShrinkToFit]" (sys: &System) {
    a := sys.heap.Alloc()
    var d := HeapDeque[int].New(a)
    d.Push(a, 1) else {
    }
    d.ShrinkToFit(sys.arena.Alloc())
    d.Free(a)
}

test "Deque.Reserve of a negative count panics [exit 101: Deque.Reserve: negative count]" (sys: &System) {
    var d := Deque[int].New(sys.arena)
    try d.Reserve(-1)
}
