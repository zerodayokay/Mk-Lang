// Why: Reserve, WithCapacity, Cap and ShrinkToFit change where a list keeps
// its elements, never which elements it holds; each must keep every element,
// keep the list's allocation-failure contract and leave the capacity it
// promises.
// What: tests of those calls on List and HeapList (exact and amortized
// capacities, pushes after a Reserve that ask the allocator nothing,
// OutOfMemory with the list unchanged, in-place and copying shrinks, zero-size
// and linear elements, and the panics of a negative count and a wrong
// allocator), and the helpers the capacity tests of the maps and deques
// share: CpRigid, an allocator that never resizes in place, CpTok, a linear
// element, and CpZ, a zero-size one.
// How: run by `mk test --std=std.coll` with the counting heap, so a leak
// fails with exit 102. mem.Failing numbers the allocator's requests, and
// mem.Counting gives the live bytes, which must equal the capacity's.
// Helper names start with Cp, because every file of std/coll is one module.

import std.core
import std.mem
import std.raw

// CpRigid passes allocations and frees to inner and refuses every resize,
// so a container that would grow or shrink in place must take a new buffer.
struct CpRigid {
    inner: *Alloc
}

const CpRigidTable = core.AllocTable(alloc: CpRigidAlloc, resize: CpRigidResize, free: CpRigidFree)

CpRigidAlloc(ctx: *u8, size: int, align: int): *u8 {
    unsafe "ctx is a live CpRigid whose inner allocator outlives it" {
        r := raw.Read(raw.PtrCast[u8, CpRigid](ctx))
        return core.AllocBytes(&*r.inner, size, align)
    }
}

CpRigidResize(ctx: *u8, p: *u8, old: int, new: int, align: int): bool {
    return false
}

CpRigidFree(ctx: *u8, p: *u8, size: int, align: int) {
    unsafe "ctx is a live CpRigid whose inner allocator outlives it" {
        r := raw.Read(raw.PtrCast[u8, CpRigid](ctx))
        core.FreeBytes(&*r.inner, p, size, align)
    }
}

// CpRigidOf is the allocator over r; each test keeps r alive past the last
// use of it.
CpRigidOf(r: &CpRigid): Alloc {
    unsafe "the tests keep r alive past the last request through the result" {
        return core.MakeAlloc(raw.PtrCast[CpRigid, u8](raw.Of(r)), &CpRigidTable)
    }
}

// CpTok is a linear element: a container must move it, never drop it.
linear struct CpTok {
    n: int
}

CpOpen(n: int): CpTok {
    return CpTok(n: n)
}

CpClose(t: CpTok): int {
    CpTok(n) := t
    return n
}

CpDrop(t: CpTok) {
    CpTok(n: _) := t
}

// CpZ is a zero-size element.
struct CpZ {}

// CpPushTok pushes a token holding n; on OutOfMemory it closes the token.
CpPushTok(l: mut HeapList[CpTok], a: &Alloc, n: int): OutOfMemory!void {
    t := CpOpen(n)
    onerr CpDrop(t)
    try l.Push(a, t)
}

test "List.WithCapacity is exact, and pushes up to the capacity Reserve promises keep the buffer" (sys: &System) {
    var l := try List[int].WithCapacity(sys.arena, 10)
    Assert(l.Len() == 0 && l.Cap() == 10)
    for i in 0..10 {
        try l.Push(i)
    }
    Assert(l.Cap() == 10)
    try l.Reserve(0)
    Assert(l.Cap() == 10)
    // Growth is amortized: one more slot doubles the capacity.
    try l.Reserve(1)
    Assert(l.Cap() == 20)
    try l.Reserve(10)
    Assert(l.Cap() == 20)
    // More than doubling takes exactly what is asked.
    try l.Reserve(100)
    Assert(l.Cap() == 110)
    for i in 10..110 {
        try l.Push(i)
    }
    Assert(l.Cap() == 110 && l.Len() == 110)
    for i in 0..110 {
        Assert(l[i] == i)
    }
    var e := try List[int].WithCapacity(sys.arena, 0)
    Assert(e.Cap() == 0 && e.Len() == 0 && e.Items().Len() == 0)
    try e.Push(7)
    Assert(e.Cap() == 4 && e[0] == 7)
    var z := try List[CpZ].WithCapacity(sys.arena, 3)
    Assert(z.Cap() == 3)
    try z.Reserve(100)
    Assert(z.Cap() >= 100)
    for _ in 0..103 {
        try z.Push(CpZ())
    }
    z.ShrinkToFit()
    Assert(z.Len() == 103 && z.Cap() == 103)
}

test "List.Reserve and WithCapacity out of memory leave the list as it was" (sys: &System) {
    // Request 0 is the arena's first chunk; every later one fails.
    var f := mem.Failing.NewFrom(sys.heap.Alloc(), 1)
    var ar := try Arena.NewIn(f.Alloc())
    defer ar.Free()
    var l := try List[int].WithCapacity(&ar, 5)
    for i in 0..5 {
        try l.Push(i * 3)
    }
    var failed := false
    l.Reserve(1 << 20) else {
        failed = true
    }
    Assert(failed && l.Len() == 5 && l.Cap() == 5)
    for i in 0..5 {
        Assert(l[i] == i * 3)
    }
    // A count past what an int can hold is out of memory, not an overflow.
    failed = false
    l.Reserve(0x7FFFFFFFFFFFFFFF) else {
        failed = true
    }
    Assert(failed && l.Len() == 5 && l.Cap() == 5)
    failed = false
    big := List[int].WithCapacity(&ar, 1 << 20) else {
        failed = true
        List[int].New(&ar)
    }
    Assert(failed && big.Cap() == 0)
    try l.Push(15)
    Assert(l.Len() == 6 && l[5] == 15)
}

test "List.ShrinkToFit gives the spare slots back when the buffer is the arena's last block, and else keeps them" (sys: &System) {
    var ar := try Arena.New(sys.heap)
    defer ar.Free()
    var l := try List[int].WithCapacity(&ar, 100)
    for i in 0..7 {
        try l.Push(i)
    }
    l.ShrinkToFit()
    Assert(l.Len() == 7 && l.Cap() == 7)
    for i in 0..7 {
        Assert(l[i] == i)
    }
    // Still the last block: the next growth is in place, and the slots read
    // back.
    try l.Push(7)
    Assert(l.Cap() == 14 && l[7] == 7)
    // A newer block in the arena: the list keeps its buffer and capacity.
    _ = try ar.Slice[u8](8)
    l.ShrinkToFit()
    Assert(l.Cap() == 14 && l.Len() == 8)
    for i in 0..8 {
        Assert(l[i] == i)
    }
    // An empty list that is the last block gives all of it back.
    var e := try List[int].WithCapacity(&ar, 16)
    e.ShrinkToFit()
    Assert(e.Cap() == 0 && e.Items().Len() == 0)
    try e.Push(1)
    Assert(e.Len() == 1 && e[0] == 1)
}

test "List.Reserve of a negative count panics [exit 101: List.Reserve: negative count]" (sys: &System) {
    var l := List[int].New(sys.arena)
    try l.Reserve(-1)
}

test "List.WithCapacity of a negative count panics [exit 101: List.WithCapacity: negative count]" (sys: &System) {
    l := try List[int].WithCapacity(sys.arena, -1)
    Assert(l.Len() == 0)
}

test "HeapList.WithCapacity, Reserve and ShrinkToFit keep the elements, and the live bytes follow the capacity" (sys: &System) {
    var c := mem.Counting.New(sys.heap.Alloc())
    var f := mem.Failing.New(c.Alloc(), -1)
    a := f.Alloc()
    {
        var l := try HeapList[int].WithCapacity(a, 10)
        defer l.Free(a)
        Assert(l.Len() == 0 && l.Cap() == 10 && c.Bytes() == 80)
        r0 := f.Requests()
        for i in 0..10 {
            try l.Push(a, i)
        }
        Assert(f.Requests() == r0 && l.Cap() == 10)
        try l.Reserve(a, 30)
        Assert(l.Cap() == 40 && c.Bytes() == 320)
        r1 := f.Requests()
        for i in 10..40 {
            try l.Push(a, i)
        }
        Assert(f.Requests() == r1 && l.Cap() == 40)
        try l.Reserve(a, 1)
        Assert(l.Cap() == 80 && c.Bytes() == 640)
        l.ShrinkToFit(a)
        Assert(l.Cap() == 40 && c.Bytes() == 320)
        for i in 0..40 {
            Assert(l[i] == i)
        }
        // A list that already fits asks nothing.
        r2 := f.Requests()
        l.ShrinkToFit(a)
        Assert(f.Requests() == r2 && l.Cap() == 40)
        // Emptied, it gives its buffer back and grows again from nothing.
        l.Clear()
        l.ShrinkToFit(a)
        Assert(l.Cap() == 0 && c.Bytes() == 0 && c.Live() == 0)
        try l.Push(a, 5)
        Assert(l.Len() == 1 && l[0] == 5 && l.Cap() == 4)
    }
    Assert(c.Live() == 0)
    {
        var e := try HeapList[int].WithCapacity(a, 0)
        defer e.FreeEmpty(a)
        Assert(e.Cap() == 0 && c.Live() == 0)
    }
    var z := try HeapList[CpZ].WithCapacity(a, 5)
    onerr z.Free(a)
    try z.Reserve(a, 100)
    z.Push(a, CpZ()) else {
    }
    z.ShrinkToFit(a)
    Assert(z.Len() == 1 && z.Cap() == 1 && c.Live() == 0)
    z.Free(a)
}

test "HeapList.Reserve and WithCapacity out of memory leave everything as it was" (sys: &System) {
    var c := mem.Counting.New(sys.heap.Alloc())
    var f0 := mem.Failing.NewFrom(c.Alloc(), 0)
    var failed := false
    l0 := HeapList[int].WithCapacity(f0.Alloc(), 8) else {
        failed = true
        HeapList[int].New(f0.Alloc())
    }
    Assert(failed && l0.Cap() == 0 && c.Live() == 0)
    l0.FreeEmpty(f0.Alloc())
    // Request 0 is WithCapacity's; every later one fails.
    var f := mem.Failing.NewFrom(c.Alloc(), 1)
    a := f.Alloc()
    {
        var l := try HeapList[int].WithCapacity(a, 5)
        defer l.Free(a)
        for i in 0..5 {
            try l.Push(a, i * 3)
        }
        bytes := c.Bytes()
        failed = false
        l.Reserve(a, 1) else {
            failed = true
        }
        Assert(failed && l.Len() == 5 && l.Cap() == 5 && c.Bytes() == bytes)
        for i in 0..5 {
            Assert(l[i] == i * 3)
        }
        failed = false
        l.Reserve(a, 0x7FFFFFFFFFFFFFFF) else {
            failed = true
        }
        Assert(failed && l.Cap() == 5 && c.Bytes() == bytes)
        // A Reserve that fits asks nothing, so it cannot fail.
        try l.Reserve(a, 0)
    }
    Assert(c.Live() == 0)
}

test "HeapList.ShrinkToFit copies linear elements into a fitted buffer when the allocator cannot shrink in place, and keeps the old one when that fails" (sys: &System) {
    var c := mem.Counting.New(sys.heap.Alloc())
    rg := CpRigid(inner: raw.Of(c.Alloc()))
    ra := CpRigidOf(&rg)
    // Request 0 is WithCapacity's; request 1, the shrink's new buffer, fails.
    var f := mem.Failing.New(&ra, 1)
    a := f.Alloc()
    var l := try HeapList[CpTok].WithCapacity(a, 64)
    onerr l.FreeEach(a, fn(t: CpTok) { _ = CpClose(t) })
    for i in 0..10 {
        try CpPushTok(mut l, a, i)
    }
    Assert(c.Bytes() == 64 * 8)
    l.ShrinkToFit(a)
    Assert(f.Failed() == 1 && l.Cap() == 64 && l.Len() == 10 && c.Bytes() == 64 * 8)
    l.ShrinkToFit(a)
    Assert(l.Cap() == 10 && c.Bytes() == 10 * 8 && c.Live() == 1)
    for i in 0..10 {
        Assert(l[i].n == i)
    }
    // Growth on the rigid allocator copies too.
    try l.Reserve(a, 50)
    Assert(l.Cap() == 60 && c.Bytes() == 60 * 8 && c.Live() == 1)
    for i in 0..10 {
        Assert(l[i].n == i)
    }
    var sum := 0
    l.FreeEach(a, fn(t: CpTok) { sum += CpClose(t) })
    Assert(sum == 45 && c.Live() == 0)
}

test "HeapList.Reserve that fits does not look at the allocator" (sys: &System) {
    a := sys.heap.Alloc()
    w := sys.arena.Alloc()
    var l := try HeapList[int].WithCapacity(a, 4)
    onerr l.Free(a)
    try l.Reserve(w, 4)
    for i in 0..4 {
        try l.Push(w, i)
    }
    // Full: Reserve(0) and ShrinkToFit have nothing to do.
    try l.Reserve(w, 0)
    l.ShrinkToFit(w)
    Assert(l.Cap() == 4 && l[3] == 3)
    l.Free(a)
}

test "HeapList.Reserve that grows with another allocator panics [exit 101: wrong allocator: HeapList.Reserve]" (sys: &System) {
    a := sys.heap.Alloc()
    var l := HeapList[int].New(a)
    l.Reserve(sys.arena.Alloc(), 1) else {
    }
    l.Free(a)
}

test "HeapList.ShrinkToFit with another allocator panics [exit 101: wrong allocator: HeapList.ShrinkToFit]" (sys: &System) {
    a := sys.heap.Alloc()
    var l := HeapList[int].New(a)
    l.Push(a, 1) else {
    }
    l.ShrinkToFit(sys.arena.Alloc())
    l.Free(a)
}

test "HeapList.Reserve of a negative count panics [exit 101: HeapList.Reserve: negative count]" (sys: &System) {
    a := sys.heap.Alloc()
    var l := HeapList[int].New(a)
    l.Reserve(a, -1) else {
    }
    l.Free(a)
}
