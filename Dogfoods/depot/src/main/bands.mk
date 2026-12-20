// Why: an aisle walk costs a fixed visit plus work for each picked unit.
// What: Bands estimates a trip with a fast, slow and cold-storage section.
// How: the plan tree stores fees per stop. A separately owned tree tracks
// per-unit labor. Walk only the relevant keys to apply each surcharge.

import std.coll

Bands(sys: &System, a: &Alloc, arena: &Arena, jobs: []int, layout: []int): Problem!void {
    if layout.Len() != 3 || layout[0] > layout[1] || layout[1] > layout[2] {
        fail Invalid
    }
    lo := layout[0]
    mid := layout[1]
    hi := layout[2]
    var visits := coll.BTree[int, int].New(arena)
    var units := coll.HeapBTree[int, int].New(a)
    defer units.Free(a)
    for id in jobs {
        if units.Has(&id) {
            *units.GetMut(&id).Must() += 1
        } else {
            try visits.Set(id, 0)
            try units.Set(a, id, 1)
        }
    }
    Assert(visits.Len() == units.Len())
    if first := visits.First() {
        last := visits.Last().Must()
        Assert(*last.key == *units.Last().Must().key)
        try sys.Print(
            "stops {n} from {start} to {end}\n",
            (n: visits.Len(), start: *first.key, end: *last.key),
        )
    }
    var outside := 0
    for (key, value) in visits.IterMut() {
        *value = 1
        if *key < lo || *key > hi {
            outside += 1
        }
    }
    var picks := 0
    for (value, ..) in units.IterMut() {
        picks += *value
        *value *= 2
    }
    Assert(picks == jobs.Len())
    // Stops outside the service area are excluded from the estimate.
    // Each additional section charges for both the visit and the load.
    for (value, ..) in visits.RangeMut(&lo, &mid) {
        *value += 1
    }
    for (value, ..) in units.RangeMut(&lo, &mid) {
        *value /= 2
    }
    for (value, ..) in visits.RangeInclusiveMut(&mid, &hi) {
        *value += 2
    }
    for (value, ..) in units.RangeInclusiveMut(&mid, &hi) {
        *value *= 2
    }
    for (value, ..) in visits.RangeBoundsMut(
        coll.Bound.Excluded(key: &mid),
        coll.Bound.Included(key: &hi),
    ) {
        *value += 3
    }
    for (value, ..) in units.RangeBoundsMut(
        coll.Bound.Excluded(key: &mid),
        coll.Bound.Included(key: &hi),
    ) {
        *value *= 2
    }
    var travel := 0
    for (value, ..) in visits.RangeBounds(
        coll.Bound.Included(key: &lo),
        coll.Bound.Included(key: &hi),
    ) {
        travel += *value
    }
    var labor := 0
    for (value, ..) in units.Range(&lo, &mid) {
        labor += *value
    }
    for (value, ..) in units.RangeBounds(
        coll.Bound.Included(key: &mid),
        coll.Bound.Included(key: &hi),
    ) {
        labor += *value
    }
    try sys.Print("travel {travel} labor {labor} outside {outside}\n", (travel, labor, outside))
}
