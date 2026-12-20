// Why: quantities and physical shelf coverage answer different questions.
// What: Coverage lists the bins to revisit and the occupied span.
// How: merge two sorted sets for the report. A scanner can deliver bins in
// any order, so also reconcile hash sets and compare each result as it
// passes through a bitmap. The bitmap bounds memory independently of repeats.

import std.coll

// Match two orders of the same set operation. Every member of the
// unordered result must remove exactly one bit in the sorted result.
Reconcile(
    sorted: coll.BTreeSetOpIter[int],
    unordered: coll.HeapSetOpIter[int],
    bits: mut coll.Bitset,
): int {
    bits.ClearAll()
    var n := 0
    var last := -1
    for v in sorted {
        Assert(*v > last)
        bits.Set(*v)
        n += 1
        last = *v
    }
    for v in unordered {
        Assert(bits.Has(*v))
        bits.Remove(*v)
    }
    Assert(bits.Count() == 0)
    return n
}

Coverage(sys: &System, a: &Alloc, arena: &Arena, plan: []int, scan: []int): Problem!void {
    var expected := coll.BTreeSet[int].New(arena)
    var found := coll.BTreeSet[int].New(arena)
    var want := coll.HeapSet[int].New(a)
    onerr want.Free(a)
    var have := coll.HeapSet[int].New(a)
    onerr have.Free(a)
    for bin in plan {
        added := try expected.Add(bin)
        Assert(added == (try want.Add(a, bin)))
    }
    for bin in scan {
        added := try found.Add(bin)
        Assert(added == (try have.Add(a, bin)))
    }
    Assert(expected.Len() == want.Len() && found.Len() == have.Len())
    Assert(expected.IsSubset(&found) == want.IsSubset(&have))
    Assert(expected.IsDisjoint(&found) == want.IsDisjoint(&have))
    var bits := try coll.Bitset.New(arena, Bins)
    total := Reconcile(expected.Union(&found), want.Union(&have), mut bits)
    both := Reconcile(expected.Intersection(&found), want.Intersection(&have), mut bits)
    absent := Reconcile(expected.Difference(&found), want.Difference(&have), mut bits)
    delta := Reconcile(
        expected.SymmetricDifference(&found),
        want.SymmetricDifference(&have),
        mut bits,
    )
    Assert(delta + both == total)
    try sys.Print(
        "unique {total} common {both} missing {absent} new {extra}\n",
        (total, both, absent, extra: delta - absent),
    )
    if first := found.First() {
        last := found.Last().Must()
        var stops := 0
        for id in expected.Range(first, last) {
            Assert(*first <= *id && *id < *last)
            stops += 1
        }
        if expected.Has(last) {
            stops += 1
        }
        try sys.Print("scan {lo}..{hi} planned inside {stops}\n", (lo: *first, hi: *last, stops))
    }
    try Missing(sys, a, arena, &expected, &have, absent, delta - absent)

    // Consume shared bins once, even for repeated scans. Unfilled stops
    // must agree with the independently computed number of missing bins.
    for id in scan {
        if !found.Remove(&id) {
            continue
        }
        Assert(have.Remove(&id))
        if want.Has(&id) {
            Assert(want.Take(&id).Must() == expected.Take(&id).Must())
        }
    }
    Assert(found.Len() == 0 && have.Len() == 0)
    have.FreeEmpty(a)
    var left := 0
    want.FreeEach(a, fn(id: int) {
        Assert(expected.Has(&id))
        left += 1
    })
    Assert(left == absent && expected.Len() == absent)
}
