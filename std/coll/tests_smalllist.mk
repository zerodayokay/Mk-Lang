// Why: SmallList and HeapSmallList must keep up to N elements inline without
// allocator traffic, move safely by value while inline or spilled, spill
// cleanly when growth exceeds N, and manage linear elements without leaks.
// What: unit tests for SmallList[T, const N: int] and HeapSmallList[T, const N: int].
// How: uses mem.Counting and mem.Failing to verify zero allocations up to N,
// outgrown heap buffer freeing after spill, value-move safety, Slice[T] methods,
// Iter / IterMut, and linear Free / FreeEach / FreeEmpty / Replace.

import std.mem

linear struct SlToken {
    id: int
    closed: &Cell[int]
}

SlClose(t: SlToken) {
    SlToken(id, closed) := t
    _ = id
    closed.Store(closed.Load() + 1)
}

SlPushMust[const N: int](l: mut HeapSmallList[SlToken, N], a: &Alloc, id: int, closed: &Cell[int]): OutOfMemory!void {
    t := SlToken(id: id, closed: closed)
    onerr SlClose(t)
    try l.Push(a, t)
}

struct SlEmpty {}

align(64) struct SlAligned64 {
    x: u64
    y: u64
}

MakeInlineSmall(a: &Arena): OutOfMemory!SmallList[int, 4] from a {
    var xs := SmallList[int, 4].New(a)
    try xs.Push(10)
    try xs.Push(20)
    try xs.Push(30)
    return xs
}

test "SmallList stays inline up to N with zero allocations and survives by-value move" (sys: &System) {
    var c := mem.Counting.New(sys.heap.Alloc())
    var ha := try Arena.NewIn(c.Alloc())
    onerr ha.Free()
    before := c.Live()

    s := try MakeInlineSmall(&ha)
    Assert(!s.IsSpilled() && s.Len() == 3 && s.Cap() == 4)
    Assert(c.Live() == before)

    // Move by value while inline, then push 4th (still inline).
    var s2 := s
    try s2.Push(40)
    Assert(!s2.IsSpilled() && s2.Len() == 4)
    Assert(*s2.Get(0).Must() == 10 && *s2.Get(3).Must() == 40)

    // Mutate inline elements via GetMut, Set, AsMutSlice, IterMut.
    *s2.GetMut(1).Must() = 200
    s2.Set(2, 300)
    for x in s2.IterMut() {
        *x += 1
    }
    Assert(s2.AsSlice()[0] == 11 && s2.AsSlice()[1] == 201 && s2.AsSlice()[2] == 301 && s2.AsSlice()[3] == 41)

    // 5th push spills cleanly to arena.
    try s2.Push(50)
    Assert(s2.IsSpilled() && s2.Cap() > 4 && s2.Len() == 5)
    Assert(s2[0] == 11 && s2[4] == 50)

    // Insert, Remove, Pop, Clear, Extend and Slice[T] methods work after spill.
    try s2.Insert(1, 999)
    Assert(s2.Len() == 6 && s2[1] == 999 && s2[2] == 201)
    Assert(s2.Remove(1) == 999 && s2.Len() == 5)
    Assert(s2.Pop().Must() == 50 && s2.Len() == 4)
    s2.Sort(fn(a: &int, b: &int): bool { return *a > *b })
    Assert(s2[0] == 301 && s2[3] == 11)
    extra_items := [7, 8, 9, 10, 11]
    try s2.Extend(&extra_items)
    Assert(s2.Len() == 9)
    s2.Clear()
    Assert(s2.Len() == 0 && s2.IsSpilled())
    try s2.Push(123)
    Assert(*s2.Get(0).Must() == 123)

    ha.Free()
    Assert(c.Live() == 0)
}

test "SmallList N=0, ZST and align(64) types work inline and spilled" (sys: &System) {
    var z0 := SmallList[int, 0].New(sys.arena)
    Assert(z0.Cap() == 0 && !z0.IsSpilled() && z0.AsSlice().Len() == 0)
    try z0.Push(5)
    Assert(z0.IsSpilled() && z0.Len() == 1 && z0[0] == 5)

    var ze := SmallList[SlEmpty, 3].New(sys.arena)
    for _ in 0..6 {
        try ze.Push(SlEmpty())
    }
    Assert(ze.Len() == 6 && ze.IsSpilled())
    var cnt := 0
    for _ in ze.Iter() {
        cnt += 1
    }
    Assert(cnt == 6)

    var za := SmallList[SlAligned64, 2].New(sys.arena)
    try za.Push(SlAligned64(x: 1, y: 2))
    try za.Push(SlAligned64(x: 3, y: 4))
    Assert(!za.IsSpilled())
    for item in za.IterMut() {
        item.x += item.y
    }
    Assert(za[0].x == 3 && za[1].x == 7)
    try za.Push(SlAligned64(x: 9, y: 10))
    Assert(za.IsSpilled() && za.Len() == 3 && za[1].x == 7 && za[2].y == 10)
}

test "HeapSmallList keeps zero heap bytes until spill, frees outgrown buffers immediately, and handles linear T" (sys: &System) {
    var c := mem.Counting.New(sys.heap.Alloc())
    a := c.Alloc()
    closed := Cell[int].New(0)

    // Inline path never touches Counting.
    var h1 := HeapSmallList[SlToken, 4].New(a)
    onerr h1.FreeEach(a, fn(t: SlToken) { SlClose(t) })
    for i in 0..4 {
        try SlPushMust(mut h1, a, i + 1, &closed)
    }
    Assert(!h1.IsSpilled() && c.Live() == 0 && h1.Len() == 4)
    old := h1.Replace(2, SlToken(id: 30, closed: &closed))
    Assert(old.id == 3)
    SlClose(old)
    Assert(closed.Load() == 1)
    h1.FreeEach(a, fn(t: SlToken) { SlClose(t) })
    Assert(closed.Load() == 5 && c.Live() == 0)

    // Spill and grow frees previous buffers immediately and deep Free cleans up HeapText.
    var h2 := HeapSmallList[HeapText, 2].New(a)
    onerr h2.Free(a)
    for _ in 0..20 {
        var txt := HeapText.New(a)
        onerr txt.Free(a)
        try txt.Set(a, "row")
        try h2.Push(a, txt)
    }
    Assert(h2.IsSpilled() && h2.Len() == 20 && c.Live() > 0)
    h2.Free(a)
    Assert(c.Live() == 0)

    // Empty after Pop/Remove ends via FreeEmpty even when spilled.
    var h3 := HeapSmallList[SlToken, 2].New(a)
    onerr h3.FreeEach(a, fn(t: SlToken) { SlClose(t) })
    for i in 0..5 {
        try SlPushMust(mut h3, a, i, &closed)
    }
    Assert(h3.IsSpilled() && c.Live() > 0)
    SlClose(h3.Remove(2))
    for {
        if t := h3.Pop() {
            SlClose(t)
        } else {
            break
        }
    }
    h3.FreeEmpty(a)
    Assert(closed.Load() == 10 && c.Live() == 0)
}

test "HeapSmallList OOM on spill preserves inline elements and returns x" (sys: &System) {
    var c := mem.Counting.New(sys.heap.Alloc())
    var f := mem.Failing.New(c.Alloc(), 0) // refuse first heap allocation
    closed := Cell[int].New(0)
    var h := HeapSmallList[SlToken, 2].New(f.Alloc())
    onerr h.FreeEach(f.Alloc(), fn(t: SlToken) { SlClose(t) })
    try SlPushMust(mut h, f.Alloc(), 1, &closed)
    try SlPushMust(mut h, f.Alloc(), 2, &closed)
    extra := SlToken(id: 3, closed: &closed)
    var failed := false
    h.Push(f.Alloc(), extra) else {
        failed = true
        SlClose(extra)
    }
    Assert(failed && !h.IsSpilled() && h.Len() == 2 && c.Live() == 0)
    h.FreeEach(f.Alloc(), fn(t: SlToken) { SlClose(t) })
    Assert(closed.Load() == 3 && c.Live() == 0)
}
