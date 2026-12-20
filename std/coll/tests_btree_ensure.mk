// Why: a hit must keep the stored entry, and a failed split must return
// both arguments without changing an existing entry.
// What: comparison, allocation and ownership checks for BTree.Ensure and
// HeapBTree.Ensure, plus compile-time parity for ordered and hash walks.
// How: count Less calls against a lookup, record releases with Cells and
// refuse each allocation in turn with a Failing over a Counting.

import std.mem

struct BrCounted {
    id: int
    calls: &Cell[int]
}

impl Ord for BrCounted {
    Less(&self, other: &BrCounted): bool {
        self.calls.Store(self.calls.Load() + 1)
        return self.id < other.id
    }
}

test "BTree bounds and Ensure use one search per key and no comparisons while walking" (sys: &System) {
    calls := Cell[int].New(0)
    var arena := try Arena.New(sys.heap)
    defer arena.Free()
    var t := BTree[BrCounted, int].New(&arena)
    a := sys.heap.Alloc()
    var u := HeapBTree[BrCounted, int].New(a)
    defer u.Free(a)
    for round in 0..2 {
        for i in 0..257 {
            k := BrCounted(id: i * 37 % 257, calls: &calls)
            calls.Store(0)
            Assert(t.Has(&k) == (round == 1))
            want := calls.Load()
            Assert(i == 0 || want > 0)
            calls.Store(0)
            v := try t.Ensure(k, i)
            Assert(calls.Load() == want && *v == i + round)
            *v += 1
            calls.Store(0)
            w := try u.Ensure(a, k, i)
            Assert(calls.Load() == want && *w == i + round)
            *w += 1
        }
    }
    lo := BrCounted(id: 3, calls: &calls)
    hi := BrCounted(id: 201, calls: &calls)
    var it := u.RangeInclusive(&lo, &hi)
    calls.Store(0)
    Assert(t.First().Must().key.id == 0 && u.Last().Must().key.id == 256)
    for i in 3..202 {
        Assert(it.Next().Must().key.id == i)
    }
    Assert(it.Next().IsNone() && calls.Load() == 0)
}

linear struct BrOwned {
    id: int
    released: &Cell[int]
}

impl Ord for BrOwned {
    Less(&self, other: &BrOwned): bool {
        return self.id < other.id
    }
}

impl Free for BrOwned {
    Free(self, a: &Alloc) {
        BrOwned(released, ..) := self
        released.Store(released.Load() + 1)
    }
}

BrHeapEnsure(sys: &System, at: int): OutOfMemory!int {
    stored := Cell[int].New(0)
    unused := Cell[int].New(0)
    c := mem.Counting.New(sys.heap.Alloc())
    f := mem.Failing.New(c.Alloc(), at)
    a := f.Alloc()
    var t := HeapBTree[BrOwned, BrOwned].New(a)
    onerr t.Free(a)
    for i in 0..150 {
        k := BrOwned(id: i, released: &stored)
        v := BrOwned(id: 2 * i, released: &stored)
        onerr k.Free(a)
        onerr v.Free(a)
        bytes := c.Bytes()
        live := c.Live()
        x := t.Ensure(a, k, v) else {
            Assert(t.Len() == i && !t.Has(&k) && k.id == i && v.id == 2 * i)
            Assert(c.Bytes() == bytes && c.Live() == live && stored.Load() == 0)
            var j := 0
            for (key, value) in t.Iter() {
                Assert(key.id == j && value.id == 2 * j + 1)
                j += 1
            }
            Assert(j == i)
            try t.Ensure(a, k, v)
        }
        x.id += 1
    }
    before := f.Requests()
    for i in 0..150 {
        k := BrOwned(id: i, released: &unused)
        v := BrOwned(id: -1, released: &unused)
        onerr k.Free(a)
        onerr v.Free(a)
        x := try t.Ensure(a, k, v)
        Assert(x.id == 2 * i + 1)
        Assert(unused.Load() == 2 * i + 2 && stored.Load() == 0)
    }
    Assert(f.Requests() == before && t.Len() == 150)
    t.Free(a)
    Assert(stored.Load() == 300 && unused.Load() == 300)
    Assert(c.Live() == 0 && c.Bytes() == 0)
    Assert(f.Failed() == (if at < 0 { 0 } else { 1 }))
    return before
}

test "BTree bounds survive every refused HeapBTree.Ensure allocation and retry" (sys: &System) {
    requests := try BrHeapEnsure(sys, -1)
    Assert(requests > 12)
    for at in 0..requests {
        _ = try BrHeapEnsure(sys, at)
    }
}

test "BTree bounds survive persistent allocation refusal at a root split" (sys: &System) {
    c := mem.Counting.New(sys.heap.Alloc())
    f := mem.Failing.NewFrom(c.Alloc(), 2)
    a := f.Alloc()
    var t := HeapBTree[int, int].New(a)
    onerr t.Free(a)
    for i in 0..31 {
        _ = try t.Ensure(a, i, i)
    }
    before := c.Bytes()
    for i in 31..36 {
        _ = t.Ensure(a, i, i) else {
            Assert(c.Bytes() == before && c.Live() == 1 && t.Len() == 31)
            Assert(t.First().Must().value.Eq(&0) && t.Last().Must().value.Eq(&30))
            Assert(*try t.Ensure(a, 14, -1) == 14)
            continue
        }
        Assert(false)
    }
    Assert(f.Failed() == 5)
    t.Free(a)
    Assert(c.Live() == 0)
}

BrArenaEnsure(a: &Alloc): OutOfMemory!bool {
    // Only a failed constructor can bypass the insert-and-retry checks.
    var ar := Arena.NewIn(a) else return false
    defer ar.Free()
    var t := BTree[int, int].New(&ar)
    for i in 0..BrCount {
        p := t.Ensure(i, i) else {
            Assert(t.Len() == i && !t.Has(&i))
            for j in 0..i {
                Assert(*t.Get(&j).Must() == j + 1)
            }
            try t.Ensure(i, i)
        }
        *p += 1
    }
    Assert(t.Len() == BrCount)
    for i in 0..BrCount {
        Assert(*t.Get(&i).Must() == i + 1)
    }
    return true
}

test "BTree bounds survive every refused arena page and retry" (sys: &System) {
    c := mem.Counting.New(sys.heap.Alloc())
    probe := mem.Failing.New(c.Alloc(), -1)
    Assert(try BrArenaEnsure(probe.Alloc()))
    Assert(c.Live() == 0)
    var refused := 0
    for at in 0..probe.Requests() {
        f := mem.Failing.New(c.Alloc(), at)
        ran := try BrArenaEnsure(f.Alloc())
        Assert(f.Failed() == 1 && c.Live() == 0 && c.Bytes() == 0)
        if ran {
            refused += 1
        }
    }
    Assert(refused > 0)
}

BrDigest(ar: &Arena): OutOfMemory!int {
    var s := Set[int].New(ar)
    var t := BTree[int, int].New(ar)
    for i in 0..97 {
        k := i * 19 % 64
        _ = try s.Add(k)
        v := try t.Ensure(k, 0)
        *v += 1
    }
    var total := s.Len() + *t.First().Must().key + *t.Last().Must().key
    for x in s.Iter() {
        total += *x
    }
    for (value, ..) in t.RangeBounds(Bound.Excluded(key: &2), Bound.Included(key: &47)) {
        total += *value
    }
    return total
}

const BrAtCompileTime = BrDigest(EvalArena()).Must()

test "BTree bounds and Set.Iter agree at compile time and run time" (sys: &System) {
    // 64 keys, extrema 0 and 63, key sum 2016 and 68 visits in (2, 47].
    Assert(BrAtCompileTime == 2211)
    Assert(BrAtCompileTime == try BrDigest(sys.arena))
}
