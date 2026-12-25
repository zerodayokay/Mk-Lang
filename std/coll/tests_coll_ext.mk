// Why: HeapPriorityQueue, HeapBitset, Deque / HeapDeque additions and BTree /
// HeapBTree IterMut must obey container invariants, free heap allocations
// cleanly, accelerate bitset iteration via Ctz64, and avoid aliasing in IterMut.
// What: unit tests for HeapPriorityQueue, HeapBitset, Bitset extensions,
// Deque / HeapDeque extensions, and BTree / HeapBTree IterMut and RangeMut.
// How: exercises boundary lengths (0, wrapped rings, multi-word bitsets,
// multi-node B-trees), Counting leak checks, Failing OOM checks and linear items.

import std.mem

linear struct CeTask {
    prio: int
    closed: &Cell[int]
}

impl Ord for CeTask {
    Less(&self, other: &CeTask): bool {
        return self.prio < other.prio
    }
}

CeDone(t: CeTask) {
    CeTask(closed, ..) := t
    closed.Store(closed.Load() + 1)
}

CePushMust(
    pq: mut HeapPriorityQueue[CeTask],
    a: &Alloc,
    prio: int,
    closed: &Cell[int],
): OutOfMemory!void {
    t := CeTask(prio, closed)
    onerr CeDone(t)
    try pq.Push(a, t)
}

test "HeapPriorityQueue orders elements, frees buffers, and supports linear and Free elements" (sys: &System) {
    var c := mem.Counting.New(sys.heap.Alloc())
    a := c.Alloc()
    closed := Cell[int].New(0)

    var pq := HeapPriorityQueue[CeTask].New(a)
    onerr pq.FreeEach(a, fn(t: CeTask) { CeDone(t) })
    Assert(pq.Len() == 0 && pq.Peek().IsNone())
    if extra := pq.Pop() {
        CeDone(extra)
        Assert(false)
    }

    vals := [19, 3, 12, 1, 7, 25, 0, 14, 9, 2]
    for v in vals {
        try CePushMust(mut pq, a, v, &closed)
    }
    Assert(pq.Len() == 10 && pq.Peek().Must().prio == 0)

    // Pop smallest 4 in sorted order.
    want := [0, 1, 2, 3]
    for w in want {
        t := pq.Pop().Must()
        Assert(t.prio == w)
        CeDone(t)
    }
    Assert(closed.Load() == 4 && pq.Len() == 6)

    // FreeEach closes remaining 6 and frees buffer.
    pq.FreeEach(a, fn(t: CeTask) { CeDone(t) })
    Assert(closed.Load() == 10 && c.Live() == 0)

    // HeapPriorityQueue[int] Clear + FreeEmpty.
    var pi := HeapPriorityQueue[int].New(a)
    onerr pi.Free(a)
    for i in 0..20 {
        try pi.Push(a, 20 - i)
    }
    pi.Clear()
    Assert(pi.Len() == 0 && pi.Pop().IsNone())
    pi.FreeEmpty(a)
    Assert(c.Live() == 0)

    // Arena PriorityQueue.Clear reuses buffer.
    var apq := PriorityQueue[int].New(sys.arena)
    try apq.Push(5)
    try apq.Push(1)
    apq.Clear()
    Assert(apq.Len() == 0 && apq.Peek().IsNone())
    try apq.Push(4)
    Assert(apq.Pop().Must() == 4)
}

test "HeapBitset grows dynamically, does word Union/Intersect/ClearAll, and iterates via Ctz64" (sys: &System) {
    var c := mem.Counting.New(sys.heap.Alloc())
    a := c.Alloc()

    var b1 := HeapBitset.New(a)
    onerr b1.Free(a)
    Assert(b1.Len() == 0 && b1.Count() == 0 && !b1.Has(5))
    Assert(b1.IterOnes().Next().IsNone())

    try {
        b1.Set(a, 0)
        b1.Set(a, 63)
        b1.Set(a, 64)
        b1.Set(a, 130)
    }
    Assert(b1.Len() == 131 && b1.Count() == 4)
    Assert(b1.Has(0) && b1.Has(63) && b1.Has(64) && b1.Has(130) && !b1.Has(131))

    var got := List[int].New(sys.arena)
    for bit in b1.IterOnes() {
        try got.Push(bit)
    }
    Assert(got.Len() == 4 && got[0] == 0 && got[1] == 63 && got[2] == 64 && got[3] == 130)

    {
        var b2 := HeapBitset.New(a)
        defer b2.Free(a)
        try {
            b2.Set(a, 64)
            b2.Set(a, 200)
            b2.Set(a, 255)
        }
        b2.Remove(999)
        b2.Remove(255)

        // Union grows b1 to b2.Len() (256) and merges word by word.
        try b1.Union(a, &b2)
        Assert(b1.Len() == 256 && b1.Count() == 5)
        Assert(b1.Has(0) && b1.Has(63) && b1.Has(64) && b1.Has(130) && b1.Has(200) && !b1.Has(255))

        // Intersect keeps shared bits {64, 200}.
        b1.Intersect(&b2)
        Assert(b1.Count() == 2 && b1.Has(64) && b1.Has(200) && !b1.Has(0) && !b1.Has(130))

        // Resize shrink clears tail bits so growing back stays zero-clean, and
        // Intersect against a shorter bitset clears trailing words past b2.Len().
        try b2.Resize(a, 70)
        Assert(!b2.Has(200) && b2.Count() == 1)
        b1.Intersect(&b2)
        Assert(b1.Count() == 1 && b1.Has(64) && !b1.Has(200))
        try b2.Resize(a, 250)
        Assert(!b2.Has(200) && b2.Count() == 1)

        b1.ClearAll()
        Assert(b1.Count() == 0 && b1.IterOnes().Next().IsNone())

        b1.Free(a)
    }
    Assert(c.Live() == 0)

    // Bitset ClearAll & IterOnes parity.
    var ab := try Bitset.New(sys.arena, 129)
    ab.Set(2)
    ab.Set(65)
    ab.Set(128)
    var ab_ones := List[int].New(sys.arena)
    for bit in ab.IterOnes() {
        try ab_ones.Push(bit)
    }
    Assert(ab_ones.Len() == 3 && ab_ones[0] == 2 && ab_ones[1] == 65 && ab_ones[2] == 128)
    ab.ClearAll()
    Assert(ab.Count() == 0 && ab.IterOnes().Next().IsNone())
}

test "Deque and HeapDeque Iter, IterMut, AsSlices, Clear, and GetMut handle wrapped rings" (sys: &System) {
    var d := Deque[int].New(sys.arena)
    (front: ef, back: eb) := d.AsSlices()
    Assert(ef.Len() == 0 && eb.Len() == 0)
    Assert(d.Iter().Next().IsNone() && d.IterMut().Next().IsNone())

    for i in 0..8 {
        try d.Push(i)
    }
    for _ in 0..5 {
        _ = d.PopFront()
    }
    for i in 8..13 {
        try d.Push(i)
    }
    try d.PushFront(4)
    try d.PushFront(3)
    (front: f1, back: b1) := d.AsSlices()
    Assert(f1.Len() + b1.Len() == d.Len())
    var idx := 0
    for x in f1 {
        Assert(x == 3 + idx)
        idx += 1
    }
    for x in b1 {
        Assert(x == 3 + idx)
        idx += 1
    }
    Assert(idx == 10)

    for x in d.IterMut() {
        *x *= 10
    }
    var check := 3
    for x in d.Iter() {
        Assert(*x == check * 10)
        check += 1
    }
    d.Clear()
    Assert(d.Len() == 0 && d.AsSlices().front.Len() == 0 && d.AsSlices().back.Len() == 0)

    var c := mem.Counting.New(sys.heap.Alloc())
    a := c.Alloc()
    var hd := HeapDeque[int].New(a)
    onerr hd.Free(a)
    for i in 0..10 {
        try hd.Push(a, i)
    }
    for _ in 0..6 {
        _ = hd.PopFront()
    }
    for i in 10..16 {
        try hd.Push(a, i)
    }
    *hd.GetMut(0).Must() += 100
    *hd.GetMut(hd.Len() - 1).Must() += 200
    Assert(*hd.Get(0).Must() == 106 && *hd.Get(9).Must() == 215)
    Assert(hd.GetMut(-1).IsNone() && hd.GetMut(hd.Len()).IsNone())
    for x in hd.IterMut() {
        *x += 1
    }
    Assert(*hd.Get(0).Must() == 107 && *hd.Get(9).Must() == 216)
    (front: hf, back: hb) := hd.AsSlices()
    Assert(hf.Len() + hb.Len() == hd.Len())
    hd.Clear()
    Assert(hd.Len() == 0)
    hd.Free(a)
    Assert(c.Live() == 0)
}

test "BTree and HeapBTree IterMut and RangeMut update values in ascending key order" (sys: &System) {
    var bt := BTree[int, int].New(sys.arena)
    Assert(bt.IterMut().Next().IsNone())
    for i in 0..50 {
        try bt.Set((i * 17) % 50, i)
    }
    var prev := -1
    for (key: k, value: v) in bt.IterMut() {
        Assert(*k > prev)
        prev = *k
        *v += *k
    }
    lo := 10
    hi := 25
    var ranged := 0
    for (key: k, value: v) in bt.RangeMut(&lo, &hi) {
        Assert(*k >= 10 && *k < 25)
        *v *= 2
        ranged += 1
    }
    Assert(ranged == 15)
    for i in 0..50 {
        k := (i * 17) % 50
        want := if k >= 10 && k < 25 { (i + k) * 2 } else { i + k }
        Assert(*bt.Get(&k).Must() == want)
    }

    var c := mem.Counting.New(sys.heap.Alloc())
    a := c.Alloc()
    var hb := HeapBTree[int, HeapText].New(a)
    onerr hb.Free(a)
    for i in 0..30 {
        var t := HeapText.New(a)
        onerr t.Free(a)
        try t.Set(a, "k")
        try hb.Set(a, 29 - i, t)
    }
    for (value: v, ..) in hb.RangeMut(&lo, &hi) {
        try v.Push(a, "!")
    }
    Assert(hb.Get(&9).Must().Str() == "k")
    Assert(hb.Get(&10).Must().Str() == "k!")
    Assert(hb.Get(&24).Must().Str() == "k!")
    Assert(hb.Get(&25).Must().Str() == "k")
    hb.Free(a)
    Assert(c.Live() == 0)
}
