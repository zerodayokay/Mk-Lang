// Why: membership alone loses duplicate scans and partial deliveries.
// What: Counts prints matched units, shortages and overages by bin.
// How: index the immutable plan in the audit arena and own the incoming
// scan separately. Cancel units in two passes, keeping only imbalances.

Counts(sys: &System, a: &Alloc, arena: &Arena, plan: []int, scan: []int): Problem!void {
    var order := try Map[int, int].WithCapacity(arena, 8)
    var seen := try HeapMap[int, int].WithCapacity(a, 8)
    defer seen.Free(a)
    try order.Reserve(plan.Len())
    try seen.Reserve(a, scan.Len())
    for id in plan {
        var e := order.Entry(&id)
        if e.Found() {
            *e.Value().Must() += 1
        } else {
            _ = try e.Insert(id, 1)
        }
    }
    for id in scan {
        var e := seen.Entry(&id)
        if e.Found() {
            *e.Value().Must() += 1
        } else {
            _ = try e.Insert(a, id, 1)
        }
    }
    order.ShrinkToFit()
    seen.ShrinkToFit(a)
    Assert(order.Cap() >= order.Len() && seen.Cap() >= seen.Len())

    var changed := try Set[int].WithCapacity(arena, order.Len())
    try changed.Reserve(order.Len() + seen.Len())
    var matched := 0
    for (key: id, value: need) in order.IterMut() {
        if have := seen.GetMut(id) {
            take := if *need < *have { *need } else { *have }
            matched += take
            *need -= take
            *have -= take
        }
        if *need > 0 {
            _ = try changed.Add(*id)
        }
    }
    for (key: id, value: n) in seen.IterMut() {
        if *n > 0 {
            _ = try changed.Add(*id)
            *n = -*n
        }
    }
    changed.ShrinkToFit()
    Assert(changed.Cap() >= changed.Len())
    var missed := 0
    for (key: bin, value: n) in order.Iter() {
        Assert(*n == 0 || changed.Has(bin))
        missed += *n
    }
    var excess := 0
    for (key: bin, value: n) in seen.Iter() {
        Assert(*n == 0 || changed.Has(bin))
        excess -= *n
    }
    Assert(missed + matched == plan.Len() && excess + matched == scan.Len())
    try sys.Print("matched {matched} short {missed} extra {excess}\n", (matched, missed, excess))
    var bins := try List[int].WithCapacity(arena, changed.Len())
    for id in changed.Iter() {
        try bins.Push(*id)
    }
    ids := bins.Done()
    ids.Sort(fn(x: &int, y: &int): bool { return *x < *y })
    for id in ids {
        var delta := 0
        if n := order.GetHashed(order.KeyHash(&id), &id) {
            delta += *n
        }
        if n := seen.GetHashed(seen.KeyHash(&id), &id) {
            delta += *n
        }
        Assert(delta > 0 || seen.Has(&id))
        try sys.Print("bin {id} adjust {delta}\n", (id, delta))
    }
    seen.Clear()
    order.Clear()
    changed.Clear()
}
