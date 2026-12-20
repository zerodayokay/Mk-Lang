// Why: a split can move a key to a sibling or a parent, and a merge can
// change both ends of a range.
// What: models First, Last, Ensure and bounded walks of both B-tree maps.
// How: a fixed array in key order supplies the expected rows independently
// of the tree. The first and last slots are the signed integer extremes.

import std.mem

// More than two full levels of 31-key nodes. Interior keys leave gaps.
const BrCount = 1031
const BrMin: i64 = -9223372036854775808
const BrMax: i64 = 9223372036854775807

BrKey(i: int): i64 {
    if i == 0 {
        return BrMin
    }
    if i == BrCount - 1 {
        return BrMax
    }
    return i64(2 * i - BrCount)
}

struct BrModel {
    live: [1031]bool
    values: [1031]int
    n: int
}

const BrAny = 0
const BrClosed = 1
const BrOpen = 2

BrEnd(kind: int, k: &i64): Bound[i64] from k {
    return match kind {
        BrAny { Bound[i64].Unbounded }
        BrClosed { Bound.Included(key: k) }
        _ { Bound.Excluded(key: k) }
    }
}

BrModel.Walk(&self, it: BTreeIter[i64, int], lo: i64, l: int, hi: i64, h: int) {
    var p := it
    for i in 0..BrCount {
        if !self.live[i] {
            continue
        }
        k := BrKey(i)
        if l != BrAny && (k < lo || (k == lo && l == BrOpen)) {
            continue
        }
        if h != BrAny && (k > hi || (k == hi && h == BrOpen)) {
            continue
        }
        row := p.Next().Must()
        Assert(*row.key == k && *row.value == self.values[i])
    }
    Assert(p.Next().IsNone() && p.Next().IsNone())
}

BrModel.Edge(&self, row: ?(key: &i64, value: &int), first: bool) {
    for j in 0..BrCount {
        i := if first { j } else { BrCount - j - 1 }
        if self.live[i] {
            e := row.Must()
            Assert(*e.key == BrKey(i) && *e.value == self.values[i])
            return
        }
    }
    Assert(row.IsNone())
}

BrModel.Check(&self, t: &BTree[i64, int], u: &HeapBTree[i64, int], step: int) {
    Assert(self.n == t.Len() && self.n == u.Len())
    self.Edge(t.First(), true)
    self.Edge(u.First(), true)
    self.Edge(t.Last(), false)
    self.Edge(u.Last(), false)
    lo := BrKey(step * 19 % BrCount)
    hi := BrKey(step * 61 % BrCount)
    l := step % 3
    h := step / 3 % 3
    self.Walk(t.RangeBounds(BrEnd(l, &lo), BrEnd(h, &hi)), lo, l, hi, h)
    self.Walk(u.RangeBounds(BrEnd(l, &lo), BrEnd(h, &hi)), lo, l, hi, h)
}

BrModel.Bands(&self, t: &BTree[i64, int], u: &HeapBTree[i64, int], lo: i64, hi: i64) {
    self.Walk(t.Range(&lo, &hi), lo, BrClosed, hi, BrOpen)
    self.Walk(u.Range(&lo, &hi), lo, BrClosed, hi, BrOpen)
    self.Walk(t.RangeInclusive(&lo, &hi), lo, BrClosed, hi, BrClosed)
    self.Walk(u.RangeInclusive(&lo, &hi), lo, BrClosed, hi, BrClosed)
    for l in 0..3 {
        for h in 0..3 {
            self.Walk(t.RangeBounds(BrEnd(l, &lo), BrEnd(h, &hi)), lo, l, hi, h)
            self.Walk(u.RangeBounds(BrEnd(l, &lo), BrEnd(h, &hi)), lo, l, hi, h)
        }
    }
}

test "BTree bounds match a sorted model through splits, merges and reuse" (sys: &System) {
    var f := mem.Failing.New(sys.heap.Alloc(), -1)
    a := f.Alloc()
    var t := BTree[i64, int].New(sys.arena)
    var u := HeapBTree[i64, int].New(a)
    defer u.Free(a)
    var m: BrModel = Zero()
    m.Check(&t, &u, 0)
    m.Bands(&t, &u, BrMin, BrMax)
    for round in 0..2 {
        for j in 0..BrCount {
            i := if round == 0 { j } else { j * 43 % BrCount }
            k := BrKey(i)
            x := try t.Ensure(k, j)
            y := try u.Ensure(a, k, j)
            Assert(*x == j && *y == j)
            *x += 7
            *y += 7
            m.values[i] = j + 7
            m.live[i] = true
            m.n += 1
            m.Check(&t, &u, j)
        }
        before := f.Requests()
        for i in 0..BrCount {
            k := BrKey(i)
            x := try t.Ensure(k, -1)
            y := try u.Ensure(a, k, -1)
            Assert(*x == m.values[i] && *y == m.values[i])
            *x += 3
            *y += 3
            m.values[i] += 3
        }
        for lo in [BrMin, -1001, -10, -1, 0, 7, 10, 1001, BrMax] {
            for hi in [BrMin, -1001, -10, -1, 0, 7, 10, 1001, BrMax] {
                m.Bands(&t, &u, lo, hi)
            }
        }
        Assert(f.Requests() == before)
        for j in 0..BrCount {
            i := if round == 0 { j * 31 % BrCount } else { BrCount - j - 1 }
            k := BrKey(i)
            Assert(t.Remove(&k).Must() == m.values[i] && u.Remove(&k).Must() == m.values[i])
            m.live[i] = false
            m.n -= 1
            m.Check(&t, &u, j)
        }
    }
}

test "BTree bounds update only selected values and do not retain the end keys" (sys: &System) {
    a := sys.heap.Alloc()
    var t := BTree[int, int].New(sys.arena)
    var u := HeapBTree[int, int].New(a)
    defer u.Free(a)
    for k in 0..100 {
        try t.Set(k, k)
        try u.Set(a, k, k)
    }
    for (key, value) in t.RangeInclusiveMut(&15, &63) {
        *value += *key
    }
    for (key, value) in u.RangeInclusiveMut(&15, &63) {
        *value += *key
    }
    var cut := 31
    var tx := t.RangeBoundsMut(Bound.Excluded(key: &cut), Bound[int].Unbounded)
    var ux := u.RangeBoundsMut(Bound.Excluded(key: &cut), Bound[int].Unbounded)
    cut = 99
    for (value, ..) in tx {
        *value += 1
    }
    for (value, ..) in ux {
        *value += 1
    }
    Assert(cut == 99)
    for i in 0..100 {
        want := (if i >= 15 && i <= 63 { 2 * i } else { i }) + (if i > 31 { 1 } else { 0 })
        Assert(*t.Get(&i).Must() == want && *u.Get(&i).Must() == want)
    }
}

test "BTree bounds include a non-numeric endpoint and zero-size entries" (sys: &System) {
    var t := BTree[str, int].New(sys.arena)
    for k in ["an", "ant", "ante", "anthem"] {
        try t.Set(k, k.Len())
    }
    var words := t.RangeBounds(Bound.Excluded(key: &"an"), Bound.Included(key: &"ante"))
    Assert(*words.Next().Must().key == "ant")
    Assert(*words.Next().Must().key == "ante" && words.Next().IsNone())
    var z := BTree[StUnit, StUnit].New(sys.arena)
    _ = try z.Ensure(StUnit(), StUnit())
    _ = try z.Ensure(StUnit(), StUnit())
    Assert(z.Len() == 1 && z.First().IsSome() && z.Last().IsSome())
    var it := z.RangeInclusive(&StUnit(), &StUnit())
    Assert(it.Next().IsSome() && it.Next().IsNone())
    Assert(z.Range(&StUnit(), &StUnit()).Next().IsNone())
}
