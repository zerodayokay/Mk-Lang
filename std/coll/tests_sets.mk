// Why: an Add that fails half-way must leave a set as it was, a heap set
// must free what its members own on every path, and both sets must work
// for zero-size, reference and struct members and at compile time.
// What: the "sets: " test blocks of BTreeSet and HeapSet: OutOfMemory over
// a failing heap, release of displaced and remaining members, zero-size,
// reference and struct members, and a build at compile time.
// How: the failing heap of tests_oom.mk (CoFail) fails exactly the at-th
// request, for every at until a run meets none; each failed Add must keep
// the set's length, members and live bytes and hand x back, the retried
// Add succeeds, and the final set holds every member. Helper names start
// with St, because every file of std/coll is one module.

import std.core
import std.raw

// StRes is linear and Free, a member a HeapSet must release.
linear struct StRes {
    n: int
}

impl Free for StRes {
    Free(self, a: &Alloc) {
        StRes(n: _) := self
    }
}

impl Hash for StRes {
    Hash(&self, h: mut Hasher) {
        h.U64(Trunc[u64](self.n))
    }
}

impl Eq for StRes {
    Eq(&self, other: &StRes): bool {
        return self.n == other.n
    }
}

StTake(r: StRes): int {
    StRes(n) := r
    return n
}

// StKey is the i-th key of a run: i * 7919 % CoN is a permutation of
// 0..CoN.
StKey(i: int): int {
    return i * 7919 % CoN
}

// StArenaAdd fills a BTreeSet[int] by Add over an arena whose pages come
// from a heap that fails its at-th request (none when at is negative),
// then adds every member again, removes half and adds them back, none of
// which may allocate. A failed page is Add's OutOfMemory, or Arena.New's,
// which the run reports with deep -2.
StArenaAdd(a: &Alloc, at: int): CoRun {
    var c := CoFail(inner: raw.Of(a), live: 0, reqs: 0, at: at, fails: 0)
    unsafe "c outlives the heap made over it, freed below" {
        h := core.MakeHeap(raw.PtrCast[CoFail, u8](raw.Of(&c)), raw.Of(&CoFailTable))
        var ar := Arena.New(&h) else {
            Assert(CoFails(&c) == 1)
            return CoRun(fails: 1, oom: 0, deep: -2, reqs: CoReqs(&c))
        }
        var s := BTreeSet[int].New(&ar)
        var oom := 0
        var deep := -1
        for i in 0..CoN {
            k := StKey(i)
            n := s.Len()
            added := s.Add(k) else {
                oom += 1
                deep = n
                Assert(s.Len() == n && !s.Has(&k))
                again := s.Add(k) else {
                    false
                }
                again
            }
            Assert(added)
        }
        Assert(s.Len() == CoN)
        reqs := CoReqs(&c)
        for i in 0..CoN {
            k := StKey(i)
            again := s.Add(k) else {
                true
            }
            Assert(!again)
        }
        for k in 0..CoN {
            if k % 2 == 0 {
                Assert(s.Remove(&k))
            }
        }
        for k in 0..CoN {
            if k % 2 == 0 {
                back := s.Add(k) else {
                    false
                }
                Assert(back)
            }
        }
        Assert(s.Len() == CoN && CoReqs(&c) == reqs)
        var it := s.Iter()
        for k in 0..CoN {
            Assert(*it.Next().Must() == k)
        }
        Assert(it.Next().IsNone())
        ar.Free()
        Assert(CoLive(&c) == 0)
        return CoRun(fails: CoFails(&c), oom: oom, deep: deep, reqs: reqs)
    }
}

test "sets: BTreeSet.Add under OutOfMemory keeps the set" (sys: &System) {
    a := sys.heap.Alloc()
    ref := StArenaAdd(a, -1)
    Assert(ref.fails == 0 && ref.oom == 0 && ref.reqs > 1)
    var at := 0
    var met := 0
    var pages := 0
    for {
        r := StArenaAdd(a, at)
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
    // Every request of the clean run failed once: Arena.New's own page
    // requests (deep -2), and every other one an Add.
    Assert(at == ref.reqs && met + pages == at && met > 0)
}

// StHeapAdd fills a HeapSet[StRes] by Add over a heap that fails its at-th
// request (none when at is negative), then adds every member again, which
// releases the given one and allocates nothing, takes and re-adds a third,
// and frees the set.
StHeapAdd(a: &Alloc, at: int): CoRun {
    var c := CoFail(inner: raw.Of(a), live: 0, reqs: 0, at: at, fails: 0)
    unsafe "c outlives the heap made over it, freed below" {
        h := core.MakeHeap(raw.PtrCast[CoFail, u8](raw.Of(&c)), raw.Of(&CoFailTable))
        ha := h.Alloc()
        var s := HeapSet[StRes].New(ha)
        var oom := 0
        var deep := -1
        for i in 0..CoN {
            n := s.Len()
            before := CoLive(&c)
            x := StRes(n: StKey(i))
            added := s.Add(ha, x) else {
                oom += 1
                deep = n
                Assert(StTake(x) == StKey(i))
                probe := StRes(n: StKey(i))
                Assert(s.Len() == n && !s.Has(&probe) && CoLive(&c) == before)
                Assert(StTake(probe) == StKey(i))
                y := StRes(n: StKey(i))
                again := s.Add(ha, y) else {
                    Assert(StTake(y) < 0)
                    false
                }
                again
            }
            Assert(added)
        }
        Assert(s.Len() == CoN)
        live := CoLive(&c)
        reqs := CoReqs(&c)
        for i in 0..CoN {
            x := StRes(n: StKey(i))
            again := s.Add(ha, x) else {
                Assert(StTake(x) < 0)
                true
            }
            Assert(!again)
        }
        for k in 0..CoN {
            if k % 3 == 0 {
                probe := StRes(n: k)
                Assert(StTake(s.Take(&probe).Must()) == k)
                Assert(StTake(probe) == k)
                gone := StRes(n: k)
                Assert(!s.Has(&gone))
                Assert(StTake(gone) == k)
            }
        }
        Assert(s.Len() == CoN - (CoN + 2) / 3)
        for k in 0..CoN {
            if k % 3 == 0 {
                x := StRes(n: k)
                back := s.Add(ha, x) else {
                    Assert(StTake(x) < 0)
                    false
                }
                Assert(back)
            }
        }
        Assert(s.Len() == CoN && CoLive(&c) == live && CoReqs(&c) == reqs)
        var seen := 0
        var it := s.Iter()
        for {
            m := it.Next() else {
                break
            }
            Assert(m.n >= 0 && m.n < CoN)
            seen += 1
        }
        Assert(seen == CoN)
        s.Free(ha)
        Assert(CoLive(&c) == 0)
        return CoRun(fails: CoFails(&c), oom: oom, deep: deep, reqs: reqs)
    }
}

test "sets: HeapSet.Add under OutOfMemory keeps the set and hands x back" (sys: &System) {
    a := sys.heap.Alloc()
    ref := StHeapAdd(a, -1)
    Assert(ref.fails == 0 && ref.oom == 0 && ref.reqs > 2)
    var at := 0
    var deep := 0
    for {
        r := StHeapAdd(a, at)
        if r.fails == 0 {
            break
        }
        Assert(r.fails == 1 && r.oom == 1)
        if r.deep > deep {
            deep = r.deep
        }
        at += 1
    }
    // Every request of the clean run was one Add's failure, the last of them
    // at the growth past 768 members, so the hash array and the slot array
    // each failed at every size.
    Assert(at == ref.reqs && deep == 768)
}

// StOwn is a member that owns 16 bytes from an allocator, freed by its
// Free; its identity is n.
linear struct StOwn {
    p: *u8
    n: int
}

impl Free for StOwn {
    Free(self, a: &Alloc) {
        StOwn(p, n: _) := self
        core.FreeBytes(a, p, 16, 8)
    }
}

impl Hash for StOwn {
    Hash(&self, h: mut Hasher) {
        h.U64(Trunc[u64](self.n))
    }
}

impl Eq for StOwn {
    Eq(&self, other: &StOwn): bool {
        return self.n == other.n
    }
}

StOwnNew(a: &Alloc, n: int): StOwn {
    p := core.AllocBytes(a, 16, 8)
    Assert(!raw.IsNull(p))
    return StOwn(p: p, n: n)
}

// StFill adds n members that own memory, each twice: the second Add frees
// the given member.
StFill(s: mut HeapSet[StOwn], a: &Alloc, n: int) {
    for i in 0..n {
        for _ in 0..2 {
            x := StOwnNew(a, i)
            _ = s.Add(a, x) else {
                x.Free(a)
                Panic("out of memory")
            }
        }
    }
}

test "sets: HeapSet frees what its members own" (sys: &System) {
    var c := CoFail(inner: raw.Of(sys.heap.Alloc()), live: 0, reqs: 0, at: -1, fails: 0)
    unsafe "c outlives the heap made over it, freed below" {
        h := core.MakeHeap(raw.PtrCast[CoFail, u8](raw.Of(&c)), raw.Of(&CoFailTable))
        ha := h.Alloc()
        // Free: every member's Free, then the arrays.
        {
            var s := HeapSet[StOwn].New(ha)
            defer s.Free(ha)
            StFill(mut s, ha, 100)
            Assert(s.Len() == 100)
        }
        Assert(CoLive(&c) == 0)
        // Take hands a member back with what it owns (Remove of a linear
        // member is E0701), and FreeEach ends the rest.
        var t := HeapSet[StOwn].New(ha)
        StFill(mut t, ha, 50)
        for k in 0..25 {
            probe := StOwn(p: raw.Null[u8](), n: k * 2)
            got := t.Take(&probe).Must()
            StOwn(p: _, n: _) := probe
            Assert(got.n == k * 2)
            got.Free(ha)
        }
        Assert(t.Len() == 25)
        var met := 0
        t.FreeEach(ha, fn(x: StOwn) {
            Assert(x.n % 2 == 1)
            met += 1
            x.Free(ha)
        })
        Assert(met == 25 && CoLive(&c) == 0)
        // FreeEmpty after every member is taken.
        {
            var e := HeapSet[StOwn].New(ha)
            defer e.FreeEmpty(ha)
            StFill(mut e, ha, 10)
            for k in 0..10 {
                probe := StOwn(p: raw.Null[u8](), n: k)
                e.Take(&probe).Must().Free(ha)
                StOwn(p: _, n: _) := probe
            }
        }
        Assert(CoLive(&c) == 0)
    }
}

// StUnit is a zero-size member: every StUnit is the same.
struct StUnit {
}

impl Hash for StUnit {
    Hash(&self, h: mut Hasher) {
        h.U64(1)
    }
}

impl Eq for StUnit {
    Eq(&self, other: &StUnit): bool {
        return true
    }
}

impl Ord for StUnit {
    Less(&self, other: &StUnit): bool {
        return false
    }
}

// StPair orders by a, then by b.
struct StPair {
    a: int
    b: str
}

impl Ord for StPair {
    Less(&self, other: &StPair): bool {
        if self.a != other.a {
            return self.a < other.a
        }
        return self.b.Less(&other.b)
    }
}

impl Eq for StPair {
    Eq(&self, other: &StPair): bool {
        return self.a == other.a && self.b == other.b
    }
}

impl Hash for StPair {
    Hash(&self, h: mut Hasher) {
        h.U64(Trunc[u64](self.a))
        self.b.Hash(h)
    }
}

// StBoth adds xs to a BTreeSet and a HeapSet through one generic body and
// returns how many of the Adds were new in each.
StBoth[T: Hash + Ord + Eq + Plain](ar: &Arena, a: &Alloc, xs: []T): OutOfMemory!(b: int, h: int) {
    var s := BTreeSet[T].New(ar)
    var hs := HeapSet[T].New(a)
    onerr hs.Free(a)
    var nb := 0
    var nh := 0
    for x in xs {
        if try s.Add(x) {
            nb += 1
        }
        if try hs.Add(a, x) {
            nh += 1
        }
    }
    Assert(s.Len() == nb && hs.Len() == nh)
    for x in xs {
        Assert(s.Has(&x) && hs.Has(&x))
    }
    var it := s.Iter()
    var prev := it.Next()
    for {
        x := it.Next() else {
            break
        }
        Assert(prev.Must().Less(x))
        prev = some(x)
    }
    hs.Free(a)
    return (b: nb, h: nh)
}

test "sets: zero-size and nested members" (sys: &System) {
    a := sys.heap.Alloc()
    // Zero-size members: one member at most, and the slot array is empty.
    units := [StUnit(), StUnit(), StUnit()]
    r := try StBoth(sys.arena, a, &units)
    Assert(r.b == 1 && r.h == 1)
    var u := BTreeSet[StUnit].New(sys.arena)
    Assert(try u.Add(StUnit()) && !try u.Add(StUnit()))
    Assert(u.First().IsSome() && u.Last().IsSome() && u.Remove(&StUnit()) && u.Len() == 0)
    var hu := HeapSet[StUnit].New(a)
    onerr hu.Free(a)
    Assert(try hu.Add(a, StUnit()) && hu.Take(&StUnit()).IsSome() && hu.Len() == 0)
    hu.FreeEmpty(a)
    // Struct members of two fields, compared by both.
    pairs := [StPair(a: 2, b: "x"), StPair(a: 1, b: "y"), StPair(a: 2, b: "a"), StPair(a: 1, b: "y")]
    p := try StBoth(sys.arena, a, &pairs)
    Assert(p.b == 3 && p.h == 3)
    // Reference members: sets of &int order and hash the referents. The
    // sets live in an arena of this block's, which vals outlives.
    vals := [5, 3, 9, 3, 1]
    refs := [&vals[0], &vals[1], &vals[2], &vals[3], &vals[4]]
    var la := try Arena.New(sys.heap)
    q := StBoth(&la, a, &refs) else {
        la.Free()
        fail OutOfMemory
    }
    Assert(q.b == 4 && q.h == 4)
    var rs := BTreeSet[&int].New(&la)
    for x in refs {
        _ = rs.Add(x) else {
            false
        }
    }
    Assert(**rs.First().Must() == 1 && **rs.Last().Must() == 9 && rs.Len() == 4)
    la.Free()
    // A set of the members of other sets' operations.
    var ev := BTreeSet[int].New(sys.arena)
    var tr := BTreeSet[int].New(sys.arena)
    for i in 0..30 {
        _ = try ev.Add(i * 2)
        _ = try tr.Add(i * 3)
    }
    var six := BTreeSet[int].New(sys.arena)
    var it := ev.Intersection(&tr)
    for {
        x := it.Next() else {
            break
        }
        _ = try six.Add(*x)
    }
    Assert(six.Len() == 10 && *six.First().Must() == 0 && *six.Last().Must() == 54)
    Assert(six.IsSubset(&ev) && six.IsSubset(&tr) && !ev.IsSubset(&six))
}

// StBuild makes a BTreeSet and a HeapSet in a with removals and
// re-insertions and returns a digest of the ordered walk, of the hash
// set's members (summed, so its order does not count) and of the four
// operations' sizes.
StBuild(a: &Arena): OutOfMemory!int {
    al := a.Alloc()
    var s := BTreeSet[int].New(a)
    var o := BTreeSet[int].New(a)
    var h := HeapSet[int].New(al)
    onerr h.Free(al)
    for i in 0..300 {
        _ = try s.Add(i * 7 % 301)
        _ = try o.Add(i * 5 % 301 + 100)
        _ = try h.Add(al, i * 11 % 301)
    }
    for i in 0..300 {
        if i % 4 == 1 {
            _ = s.Remove(&i)
            _ = h.Remove(&i)
        }
    }
    var d := 0
    var it := s.Iter()
    for {
        x := it.Next() else {
            break
        }
        d = d * 31 + *x
        d = d % 1000000007
    }
    var hs := 0
    var hi := h.Iter()
    for {
        x := hi.Next() else {
            break
        }
        hs += *x
    }
    var n := 0
    var u := s.Union(&o)
    for {
        _ = u.Next() else {
            break
        }
        n += 1
    }
    var x := s.SymmetricDifference(&o)
    for {
        _ = x.Next() else {
            break
        }
        n += 1000
    }
    h.Free(al)
    return d + hs * 7 + n * 13
}

const StBuiltAtCompileTime = StBuild(EvalArena()).Must()

test "sets: compile-time evaluation" (sys: &System) {
    Assert(StBuiltAtCompileTime == try StBuild(sys.arena))
}
