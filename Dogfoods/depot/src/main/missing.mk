// Why: a handheld reader needs the next missed bin as well as a total.
// What: Missing prints missing and surplus bins in ascending order.
// How: the plan uses fixed bitmaps. The scan grows to the highest observed
// bin. Cross-check the two differences against the independent set merge.

import std.coll

Missing(
    sys: &System,
    a: &Alloc,
    arena: &Arena,
    plan: &coll.BTreeSet[int],
    scan: &coll.HeapSet[int],
    missing: int,
    extra: int,
): Problem!void {
    var planned := try coll.Bitset.New(arena, Bins)
    var scanned := try coll.Bitset.New(arena, Bins)
    var actual := coll.HeapBitset.New(a)
    defer actual.Free(a)
    var mask := coll.HeapBitset.New(a)
    defer mask.Free(a)
    try actual.Reserve(a, 64)
    try mask.Resize(a, Bins)
    for id in plan.Iter() {
        planned.Set(*id)
        try mask.Set(a, *id)
    }
    for id in scan.Iter() {
        scanned.Set(*id)
        try actual.Set(a, *id)
    }
    Assert(actual.Cap() >= actual.Len() && actual.Count() == scan.Len())
    planned.Difference(&scanned)
    Assert(planned.Count() == missing)
    if first := planned.NextSetBit(0) {
        try sys.Print("first missing {first}\n", (first))
    }
    for id in planned.IterOnes() {
        Assert(!actual.Has(id))
        try sys.Print("missing {id}\n", (id))
    }
    actual.Difference(&mask)
    Assert(actual.Count() == extra)
    if first := actual.NextSetBit(0) {
        try sys.Print("first new {first}\n", (first))
    }
    for id in actual.IterOnes() {
        try sys.Print("new {id}\n", (id))
    }
    // Put the unplanned locations on the next scan list. Each stop on
    // that list is consumed once when subtracting the original scan.
    try actual.Union(a, &mask)
    for id in scan.Iter() {
        Assert(actual.Has(*id))
        actual.Remove(*id)
    }
    actual.Intersect(&mask)
    Assert(actual.Count() == missing)
    for id in actual.IterOnes() {
        Assert(planned.Has(id))
    }
    mask.ClearAll()
}
