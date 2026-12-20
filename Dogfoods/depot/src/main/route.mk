// Why: comparing the length of two pick routes helps a dispatcher choose
// a scanner route without changing the manifest.
// What: Route reports closed walks and the savings from one pass of local
// exchanges. A stop is a coordinate on the aisle. Zero is the dock.
// How: frame each walk with the dock, skip redundant end visits, improve
// independent adjacent pairs and turn absolute positions into leg lengths.

import std.coll

Distance(x: int, y: int): int {
    return if x >= y { x - y } else { y - x }
}

Length(xs: []int): int {
    var n := 0
    for i in 1..xs.Len() {
        n += Distance(xs[i], xs[i - 1])
    }
    return n
}

// The middle edge has the same length in both orders. A swap can only
// change the two outer edges. Keep the original order on a tie.
Improve(xs: mut []int) {
    if xs.Len() < 4 {
        return
    }
    (a, b, c) := xs.GetManyMut3(1, 2, 3).Must()
    if *a + Distance(*b, *c) > *b + Distance(*a, *c) {
        Swap(a, b)
    }
    var i := 2
    for i + 3 < xs.Len() {
        p := xs.GetManyMut[4]([i, i + 1, i + 2, i + 3]).Must()
        before := Distance(*p[0], *p[1]) + Distance(*p[2], *p[3])
        after := Distance(*p[0], *p[2]) + Distance(*p[1], *p[3])
        if before > after {
            tmp := *p[1]
            *p[1] = *p[2]
            *p[2] = tmp
        }
        i += 2
    }
}

// Convert the positions to lengths in place, preserving the previous
// position until its outgoing leg has been computed.
Legs(xs: mut []int) {
    var prev := 0
    for n in xs.IterMut() {
        current := *n
        *n = Distance(current, prev)
        prev = current
    }
}

Route(sys: &System, a: &Alloc, arena: &Arena, plan: []int, scan: []int): Problem!void {
    var old := coll.SmallList[int, 8].New(arena)
    var now := coll.HeapSmallList[int, 8].New(a)
    onerr now.Free(a)
    try old.Extend(plan)
    try now.Extend(a, scan)
    if old.Len() > 0 && *old.Get(0).Must() == 0 {
        _ = old.Remove(0)
    }
    if now.Len() > 0 && *now.Get(0).Must() == 0 {
        _ = now.Remove(0)
    }
    try old.Insert(0, 0)
    try now.Insert(a, 0, 0)
    try old.Push(0)
    try now.Push(a, 0)
    Assert(old.Len() <= old.Cap() && now.Len() <= now.Cap())
    before := Length(old.AsSlice())
    scanned := Length(now.AsSlice())
    Improve(old.AsMutSlice())
    Improve(now.AsMutSlice())
    Legs(old.AsMutSlice())
    Legs(now.AsMutSlice())
    var planned := 0
    for leg in old.Iter() {
        planned += *leg
    }
    var actual := 0
    for leg in now.Iter() {
        actual += *leg
    }
    Assert(planned <= before && actual <= scanned)
    try sys.Print(
        "plan {before} -> {planned} scan {scanned} -> {actual}\n",
        (before, planned, scanned, actual),
    )
    try sys.Print("spill {x} {y}\n", (x: old.IsSpilled(), y: now.IsSpilled()))
    // Estimate elapsed time. Travel is two ticks per step. Add one tick
    // per pick, three for loading at the dock and two for unloading.
    for n in old.IterMut() {
        *n = *n * 2 + 1
    }
    for n in now.IterMut() {
        *n = *n * 2 + 1
    }
    old.Set(0, 3)
    now.Set(0, 3)
    oi := old.Len() - 1
    ni := now.Len() - 1
    *old.GetMut(oi).Must() += 1
    *now.GetMut(ni).Must() += 1
    var cost := 0
    for n in old.Iter() {
        cost += *n
    }
    final := now.Replace(ni, 0)
    _ = now.Pop()
    var elapsed := final
    for n in now.Iter() {
        elapsed += *n
    }
    try sys.Print("ticks {cost} {elapsed}\n", (cost, elapsed))
    old.Clear()
    if scan.Len() == 0 {
        now.Clear()
        now.FreeEmpty(a)
    } else if now.IsSpilled() {
        now.FreeEach(a, fn(n: int) { elapsed -= n })
        Assert(elapsed == final)
    } else {
        now.Free(a)
    }
}
