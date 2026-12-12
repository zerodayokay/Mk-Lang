// Why: IndexMap and HeapIndexMap promise insertion order through removal,
// re-insertion, packing and growth, memory that stays flat under churn, and
// a failed insert that changes nothing.
// What: tests of order, growth, churn, OutOfMemory, release (Free, FreeEach,
// a present key's Set), IterMut, zero-size and nested types, and a map
// built at compile time.
// How: run by `mk test --std=std.coll` with the counting heap, so a block
// that leaves heap memory live fails; the OutOfMemory tests use
// tests_oom.mk's failing heap (CoFail). Helper names start with Im, because
// every file of std/coll is one module.

import std.core
import std.raw

// ImOrder is whether it yields exactly the keys of want, in order, each with
// the value 10 times its key.
ImOrder(it: IndexMapIter[int, int], want: []int): bool {
    var i := it
    for k in want {
        e := i.Next() else {
            return false
        }
        if *e.key != k || *e.value != 10 * k {
            return false
        }
    }
    return i.Next().IsNone()
}

test "IndexMap keeps insertion order through remove, re-insert and update" (sys: &System) {
    var m := IndexMap[int, int].New(sys.arena)
    Assert(m.Len() == 0 && m.Get(&1).IsNone() && !m.Has(&1) && m.Remove(&1).IsNone())
    Assert(m.Iter().Next().IsNone())
    for k in [5, 3, 9, 1, 7, 2] {
        try m.Set(k, 10 * k)
    }
    Assert(ImOrder(m.Iter(), &[5, 3, 9, 1, 7, 2]))
    Assert(m.Remove(&3).Must() == 30 && m.Remove(&7).Must() == 70 && m.Remove(&7).IsNone())
    Assert(ImOrder(m.Iter(), &[5, 9, 1, 2]))
    // A removed key set again goes last; a present key keeps its place.
    try m.Set(3, 30)
    try m.Set(5, 50)
    Assert((try m.Replace(9, 90)).Must() == 90)
    Assert(*(try m.Ensure(2, 0)) == 20)
    Assert(*(try m.Ensure(11, 110)) == 110)
    Assert((try m.Replace(4, 40)).IsNone())
    Assert(ImOrder(m.Iter(), &[5, 9, 1, 2, 3, 11, 4]))
    // Removing the first entries moves where iteration starts.
    Assert(m.Remove(&5).Must() == 50 && m.Remove(&9).Must() == 90)
    Assert(ImOrder(m.Iter(), &[1, 2, 3, 11, 4]))
    try m.Set(5, 50)
    Assert(ImOrder(m.Iter(), &[1, 2, 3, 11, 4, 5]) && m.Len() == 6)
    for k in [1, 2, 3, 11, 4, 5] {
        Assert(m.Remove(&k).Must() == 10 * k)
    }
    Assert(m.Len() == 0 && m.Iter().Next().IsNone())
    try m.Set(8, 80)
    Assert(ImOrder(m.Iter(), &[8]))
}

test "HeapIndexMap keeps insertion order through remove, re-insert and update" (sys: &System) {
    a := sys.heap.Alloc()
    var m := HeapIndexMap[int, int].New(a)
    defer m.Free(a)
    for k in [5, 3, 9, 1, 7, 2] {
        try m.Set(a, k, 10 * k)
    }
    Assert(m.Remove(&3).Must() == 30 && m.Remove(&7).Must() == 70)
    try m.Set(a, 3, 30)
    try m.Set(a, 5, 50)
    Assert((try m.Replace(a, 9, 90)).Must() == 90)
    Assert(*(try m.Ensure(a, 2, 0)) == 20)
    Assert(*(try m.Ensure(a, 11, 110)) == 110)
    Assert(ImOrder(m.Iter(), &[5, 9, 1, 2, 3, 11]) && m.Len() == 6)
    Assert(m.Has(&11) && !m.Has(&7) && *m.Get(&1).Must() == 10)
}

// ImPerm is the i-th of n keys, i * 7919 % n: a permutation of 0..n for a
// prime n other than 7919.
ImPerm(i: int, n: int): int {
    return i * 7919 % n
}

test "growth keeps the order: removed thirds, re-inserted after" (sys: &System) {
    a := sys.heap.Alloc()
    n := 10007
    var m := HeapIndexMap[int, int].New(a)
    defer m.Free(a)
    var r := IndexMap[int, int].New(sys.arena)
    for i in 0..n {
        k := ImPerm(i, n)
        try m.Set(a, k, 10 * k)
        try r.Set(k, 10 * k)
    }
    for i in 0..n {
        if i % 3 == 0 {
            k := ImPerm(i, n)
            Assert(m.Remove(&k).Must() == 10 * k && r.Remove(&k).Must() == 10 * k)
        }
    }
    for i in 0..n {
        if i % 3 == 0 {
            k := ImPerm(i, n)
            try m.Set(a, k, 10 * k)
            try r.Set(k, 10 * k)
        }
    }
    // The kept two thirds in their first order, then the re-inserted third.
    var want := HeapList[int].New(a)
    defer want.Free(a)
    for i in 0..n {
        if i % 3 != 0 {
            try want.Push(a, ImPerm(i, n))
        }
    }
    for i in 0..n {
        if i % 3 == 0 {
            try want.Push(a, ImPerm(i, n))
        }
    }
    Assert(m.Len() == n && r.Len() == n)
    Assert(ImOrder(m.Iter(), want.Items()) && ImOrder(r.Iter(), want.Items()))
    for k in 0..n {
        Assert(*m.Get(&k).Must() == 10 * k && *r.Get(&k).Must() == 10 * k)
    }
    Assert(m.Get(&n).IsNone() && r.Get(&-1).IsNone())
}

// ImW is the window of the churn test.
const ImW = 100

test "churn packs in place: a sliding window allocates nothing after warm-up" (sys: &System) {
    var c := CoFail(inner: raw.Of(sys.heap.Alloc()), live: 0, reqs: 0, at: -1, fails: 0)
    unsafe "c outlives the heap made over it, freed below" {
        h := core.MakeHeap(raw.PtrCast[CoFail, u8](raw.Of(&c)), raw.Of(&CoFailTable))
        a := h.Alloc()
        {
            var m := HeapIndexMap[int, int].New(a)
            defer m.Free(a)
            w := ImW
            for k in 0..w {
                try m.Set(a, k, 10 * k)
            }
            var reqs := 0
            var live := 0
            for k in w..100000 {
                // The oldest entry is the first the iterator yields.
                first := *m.Iter().Next().Must().key
                Assert(first == k - w && m.Remove(&first).Must() == 10 * first)
                try m.Set(a, k, 10 * k)
                if k == 2 * w {
                    reqs = CoReqs(&c)
                    live = CoLive(&c)
                }
                if k > 2 * w {
                    Assert(CoReqs(&c) == reqs && CoLive(&c) == live)
                }
            }
            var want: [ImW]int = [0; ImW]
            for i in 0..w {
                want[i] = 100000 - w + i
            }
            Assert(m.Len() == w && ImOrder(m.Iter(), &want))
        }
        Assert(CoLive(&c) == 0)
    }
}

test "churn of one key in an arena map does not grow the arena" (sys: &System) {
    var ar := try Arena.New(sys.heap)
    defer ar.Free()
    var m := IndexMap[int, int].New(&ar)
    for k in 0..10 {
        try m.Set(k, 10 * k)
    }
    var held := 0
    for i in 0..100000 {
        _ = m.Remove(&3).Must()
        try m.Set(3, 30)
        if i == 100 {
            held = core.ArenaHeld(&ar)
        }
        if i > 100 {
            Assert(core.ArenaHeld(&ar) == held)
        }
    }
    Assert(ImOrder(m.Iter(), &[0, 1, 2, 4, 5, 6, 7, 8, 9, 3]))
}

// ImDigest folds the keys and values in iteration order.
ImDigest(it: IndexMapIter[int, CoRes]): int {
    var i := it
    var d := 17
    for {
        e := i.Next() else {
            break
        }
        d = d *% 31 +% *e.key
        d = d *% 31 +% e.value.n
    }
    return d
}

// ImIntDigest is ImDigest for int values.
ImIntDigest(it: IndexMapIter[int, int]): int {
    var i := it
    var d := 17
    for {
        e := i.Next() else {
            break
        }
        d = d *% 31 +% *e.key
        d = d *% 31 +% *e.value
    }
    return d
}

// ImEnsure is HeapIndexMap.Ensure of a new key, with v handed back when it
// fails.
ImEnsure(t: mut HeapIndexMap[int, CoRes], a: &Alloc, k: int, v: CoRes): ?CoRes {
    x := t.Ensure(a, k, v) else {
        return some(v)
    }
    Assert(x.n >= 0)
    return none
}

// ImHeapRun fills a HeapIndexMap[int, CoRes] over a heap that fails its
// at-th request (none when at is negative) by Set, Replace and Ensure in
// turn, removing an earlier key every fifth step so that packing in place
// meets growth. Each failed call must hand k and v back and keep the
// length, the order, the contents and the live bytes; the retry succeeds.
ImHeapRun(a: &Alloc, at: int): CoRun {
    var c := CoFail(inner: raw.Of(a), live: 0, reqs: 0, at: at, fails: 0)
    unsafe "c outlives the heap made over it, freed below" {
        h := core.MakeHeap(raw.PtrCast[CoFail, u8](raw.Of(&c)), raw.Of(&CoFailTable))
        ha := h.Alloc()
        var t := HeapIndexMap[int, CoRes].New(ha)
        var oom := 0
        var deep := -1
        for i in 0..CoN {
            k := ImPerm(i, CoN)
            n := t.Len()
            before := CoLive(&c)
            d := ImDigest(t.Iter())
            v := CoRes(n: i)
            var ok := true
            if i % 3 == 0 {
                t.Set(ha, k, v) else {
                    ok = false
                    Assert(CoTake(v) == i)
                }
            } else if i % 3 == 1 {
                old := t.Replace(ha, k, v) else {
                    ok = false
                    Assert(CoTake(v) == i)
                    none
                }
                if o := old {
                    Assert(CoTake(o) < 0)
                }
            } else if r := ImEnsure(mut t, ha, k, v) {
                ok = false
                Assert(CoTake(r) == i)
            }
            if !ok {
                oom += 1
                deep = n
                Assert(t.Len() == n && !t.Has(&k) && CoLive(&c) == before && ImDigest(t.Iter()) == d)
                w := CoRes(n: i)
                t.Set(ha, k, w) else {
                    Assert(CoTake(w) < 0)
                }
            }
            if i % 5 == 4 {
                old := ImPerm(i - 2, CoN)
                Assert(CoTake(t.Remove(&old).Must()) == i - 2)
            }
        }
        Assert(t.Len() == CoN - CoN / 5)
        // The order: every key not removed, by when it went in.
        var it := t.Iter()
        for i in 0..CoN {
            if i % 5 != 2 || i + 2 >= CoN {
                e := it.Next().Must()
                Assert(*e.key == ImPerm(i, CoN) && e.value.n == i)
            }
        }
        Assert(it.Next().IsNone())
        reqs := CoReqs(&c)
        t.Free(ha)
        Assert(CoLive(&c) == 0)
        return CoRun(fails: CoFails(&c), oom: oom, deep: deep, reqs: reqs)
    }
}

test "HeapIndexMap under OutOfMemory keeps the map and hands back k and v" (sys: &System) {
    a := sys.heap.Alloc()
    ref := ImHeapRun(a, -1)
    Assert(ref.fails == 0 && ref.oom == 0 && ref.reqs > 3)
    var at := 0
    var deep := 0
    for {
        r := ImHeapRun(a, at)
        if r.fails == 0 {
            break
        }
        Assert(r.fails == 1 && r.oom == 1)
        if r.deep > deep {
            deep = r.deep
        }
        at += 1
    }
    // Every request of the clean run was one call's failure, the last of
    // them with over 400 entries in the map.
    Assert(at == ref.reqs && deep > 400)
}

// ImArenaRun is ImHeapRun for an arena IndexMap[int, int] whose arena takes
// its pages from the failing heap; a failed page is the call's
// OutOfMemory, or Arena.New's, which the run reports with deep -2.
ImArenaRun(a: &Alloc, at: int): CoRun {
    var c := CoFail(inner: raw.Of(a), live: 0, reqs: 0, at: at, fails: 0)
    unsafe "c outlives the heap made over it, freed below" {
        h := core.MakeHeap(raw.PtrCast[CoFail, u8](raw.Of(&c)), raw.Of(&CoFailTable))
        var ar := Arena.New(&h) else {
            Assert(CoFails(&c) == 1)
            return CoRun(fails: 1, oom: 0, deep: -2, reqs: CoReqs(&c))
        }
        var t := IndexMap[int, int].New(&ar)
        var oom := 0
        var deep := -1
        for i in 0..CoN {
            k := ImPerm(i, CoN)
            n := t.Len()
            d := ImIntDigest(t.Iter())
            t.Set(k, 10 * k) else {
                oom += 1
                deep = n
                Assert(t.Len() == n && t.Get(&k).IsNone() && ImIntDigest(t.Iter()) == d)
                t.Set(k, 10 * k) else {
                    Assert(false)
                }
            }
            if i % 5 == 4 {
                old := ImPerm(i - 2, CoN)
                Assert(t.Remove(&old).Must() == 10 * old)
            }
        }
        Assert(t.Len() == CoN - CoN / 5)
        reqs := CoReqs(&c)
        ar.Free()
        Assert(CoLive(&c) == 0)
        return CoRun(fails: CoFails(&c), oom: oom, deep: deep, reqs: reqs)
    }
}

test "IndexMap under OutOfMemory keeps the map" (sys: &System) {
    a := sys.heap.Alloc()
    ref := ImArenaRun(a, -1)
    Assert(ref.fails == 0 && ref.oom == 0 && ref.reqs > 1)
    var at := 0
    var met := 0
    var pages := 0
    for {
        r := ImArenaRun(a, at)
        if r.fails == 0 {
            break
        }
        Assert(r.fails == 1)
        if r.deep == -2 {
            pages += 1
        }
        met += r.oom
        at += 1
    }
    Assert(at == ref.reqs && met + pages == at && met > 0)
}

// ImKey is a key that owns heap memory: hashed and compared by id, and Free.
linear struct ImKey {
    id: int
    name: HeapText
}

impl Hash for ImKey {
    Hash(&self, h: mut Hasher) {
        h.U64(Trunc[u64](self.id))
    }
}

impl Eq for ImKey {
    Eq(&self, other: &ImKey): bool {
        return self.id == other.id
    }
}

impl Free for ImKey {
    Free(self, a: &Alloc) {
        ImKey(id: _, name) := self
        name.Free(a)
    }
}

ImNewKey(a: &Alloc, id: int): OutOfMemory!ImKey from a {
    return ImKey(id: id, name: try CrText(a, id + 9))
}

test "HeapIndexMap releases displaced keys and values and frees the rest" (sys: &System) {
    a := sys.heap.Alloc()
    var m := HeapIndexMap[ImKey, CrRes].New(a)
    onerr m.Free(a)
    for round in 0..3 {
        for i in 0..40 {
            k := try ImNewKey(a, i)
            v := CrNewRes(a, round * 100 + i) else {
                k.Free(a)
                fail OutOfMemory
            }
            // A present key's Set releases the given key and the old value.
            m.Set(a, k, v) else {
                k.Free(a)
                v.Free(a)
                fail OutOfMemory
            }
        }
    }
    Assert(m.Len() == 40)
    for i in 0..40 {
        probe := ImKey(id: i, name: HeapText.New(a))
        Assert(m.Get(&probe).Must().id == 200 + i)
        probe.Free(a)
    }
    m.Free(a)
}

test "HeapIndexMap.Replace and Ensure release what they do not keep" (sys: &System) {
    a := sys.heap.Alloc()
    var m := HeapIndexMap[ImKey, int].New(a)
    onerr m.Free(a)
    for i in 0..20 {
        k := try ImNewKey(a, i)
        _ = m.Replace(a, k, i) else {
            k.Free(a)
            fail OutOfMemory
        }
    }
    for i in 0..20 {
        k := try ImNewKey(a, i)
        old := m.Replace(a, k, -i) else {
            k.Free(a)
            fail OutOfMemory
        }
        Assert(old.Must() == i)
        k2 := try ImNewKey(a, i)
        v := m.Ensure(a, k2, 99) else {
            k2.Free(a)
            fail OutOfMemory
        }
        Assert(*v == -i)
    }
    m.Free(a)
}

test "HeapIndexMap.FreeEach hands every entry over in insertion order" (sys: &System) {
    a := sys.heap.Alloc()
    var m := HeapIndexMap[int, CrTok].New(a)
    onerr m.FreeEach(a, fn(k: int, t: CrTok) { _ = CrClose(t) })
    for i in 0..100 {
        t := CrTok(n: i)
        m.Set(a, i, t) else {
            _ = CrClose(t)
            fail OutOfMemory
        }
    }
    for i in 0..50 {
        Assert(CrClose(m.Remove(&i).Must()) == i)
    }
    for i in 100..150 {
        t := CrTok(n: i)
        m.Set(a, i, t) else {
            _ = CrClose(t)
            fail OutOfMemory
        }
    }
    l := CrNewLog()
    m.FreeEach(a, fn(k: int, t: CrTok) {
        Assert(CrClose(t) == k)
        CrSee(&l, k)
    })
    Assert(l.n.Load() == 100 && l.ordered.Load() && l.last.Load() == 149)
}

test "HeapIndexMap.FreeEmpty frees a map emptied of linear values" (sys: &System) {
    a := sys.heap.Alloc()
    {
        var m := HeapIndexMap[int, CrTok].New(a)
        defer m.FreeEmpty(a)
        for i in 0..10 {
            t := CrTok(n: i)
            m.Set(a, i, t) else {
                _ = CrClose(t)
            }
        }
        for i in 0..10 {
            _ = CrClose(m.Remove(&i).Must())
        }
    }
    HeapIndexMap[int, CrTok].New(a).FreeEmpty(a)
}

test "IterMut writes each value once, in insertion order, both maps" (sys: &System) {
    a := sys.heap.Alloc()
    var m := HeapIndexMap[int, int].New(a)
    defer m.Free(a)
    var r := IndexMap[int, int].New(sys.arena)
    for k in [4, 8, 15, 16, 23, 42] {
        try m.Set(a, k, k)
        try r.Set(k, k)
    }
    _ = m.Remove(&4).Must()
    _ = r.Remove(&15).Must()
    var step := 0
    var i := m.IterMut()
    for {
        e := i.Next() else {
            break
        }
        *e.value = 10 * *e.key + step - step
        step += 1
    }
    Assert(step == 5 && ImOrder(m.Iter(), &[8, 15, 16, 23, 42]))
    var j := r.IterMut()
    for {
        e := j.Next() else {
            break
        }
        *e.value *= 10
    }
    Assert(ImOrder(r.Iter(), &[4, 8, 16, 23, 42]))
    *m.GetMut(&8).Must() = 0
    *r.GetMut(&8).Must() = 0
    Assert(*m.Get(&8).Must() == 0 && *r.Get(&8).Must() == 0 && m.GetMut(&4).IsNone() && r.GetMut(&15).IsNone())
}

// ImUnit is a zero-size key: every ImUnit is the same key.
struct ImUnit {}

impl Hash for ImUnit {
    Hash(&self, h: mut Hasher) {
    }
}

impl Eq for ImUnit {
    Eq(&self, other: &ImUnit): bool {
        return true
    }
}

test "zero-size keys and values" (sys: &System) {
    a := sys.heap.Alloc()
    var s := HeapIndexMap[int, ImUnit].New(a)
    defer s.Free(a)
    for k in 0..1000 {
        try s.Set(a, k, ImUnit())
    }
    for k in 0..1000 {
        if k % 2 == 0 {
            Assert(s.Remove(&k).IsSome())
        }
    }
    Assert(s.Len() == 500 && s.Has(&1) && !s.Has(&2))
    var it := s.Iter()
    for k in 0..1000 {
        if k % 2 == 1 {
            Assert(*it.Next().Must().key == k)
        }
    }
    Assert(it.Next().IsNone())
    var u := IndexMap[ImUnit, ImUnit].New(sys.arena)
    for _ in 0..100 {
        try u.Set(ImUnit(), ImUnit())
        Assert(u.Len() == 1 && u.Has(&ImUnit()))
        Assert(u.Remove(&ImUnit()).IsSome() && u.Len() == 0)
    }
    try u.Set(ImUnit(), ImUnit())
    Assert(u.Iter().Next().IsSome())
}

test "nested maps: a HeapIndexMap of HeapIndexMaps frees the inner ones" (sys: &System) {
    a := sys.heap.Alloc()
    var outer := HeapIndexMap[int, HeapIndexMap[str, int]].New(a)
    onerr outer.Free(a)
    for i in 0..30 {
        var inner := HeapIndexMap[str, int].New(a)
        for j in 0..i {
            inner.Set(a, ["a", "b", "c", "a key longer than sixteen bytes"][j % 4], j) else {
                inner.Free(a)
                fail OutOfMemory
            }
        }
        // Set over a present key releases the old inner map.
        outer.Set(a, i % 20, inner) else {
            inner.Free(a)
            fail OutOfMemory
        }
    }
    Assert(outer.Len() == 20)
    for i in 0..20 {
        n := if i < 10 { i + 20 } else { i }
        Assert(outer.Get(&i).Must().Len() == if n < 4 { n } else { 4 })
    }
    // The order of first insertion: 0..20, though 0..10 were set again.
    var it := outer.Iter()
    for i in 0..20 {
        Assert(*it.Next().Must().key == i)
    }
    outer.Free(a)
}

// ImBuild makes a map in a with removals and re-insertions and returns its
// digest in iteration order.
ImBuild(a: &Arena): OutOfMemory!int {
    var m := IndexMap[int, int].New(a)
    for i in 0..300 {
        try m.Set(ImPerm(i, 307), i)
    }
    for i in 0..300 {
        if i % 4 == 1 {
            _ = m.Remove(&ImPerm(i, 307))
        }
    }
    for i in 0..300 {
        if i % 8 == 1 {
            try m.Set(ImPerm(i, 307), -i)
        }
    }
    return ImIntDigest(m.Iter())
}

const ImBuiltAtCompileTime = ImBuild(EvalArena()).Must()

test "an IndexMap built at compile time has the order of one built at run time" (sys: &System) {
    Assert(ImBuiltAtCompileTime == try ImBuild(sys.arena))
}
