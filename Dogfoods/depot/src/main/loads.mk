// Why: a truck can receive several weighed crates for the same stop.
// What: Loads prints its remaining payload along a first-seen route.
// How: count local consignments in an arena. A separate owning manifest
// accumulates weight, then hands the last entry back at each delivery.

import std.coll

Loads(sys: &System, a: &Alloc, arena: &Arena, stops: []int, weights: []int): Problem!void {
    if stops.Len() != weights.Len() {
        fail Invalid
    }
    var boxes := coll.IndexMap[int, int].New(arena)
    var freight := coll.HeapIndexMap[int, int].New(a)
    onerr freight.Free(a)
    var total := 0
    for i in 0..stops.Len() {
        key := stops[i]
        entry := boxes.Entry(&key)
        if entry.Found() {
            *boxes.GetMut(&key).Must() += 1
            *freight.GetMut(&key).Must() += weights[i]
        } else {
            try boxes.Set(key, 1)
            try freight.Set(a, key, weights[i])
        }
        total += weights[i]
    }
    // Turn quantities into cumulative stops and weights into balances.
    var loaded := 0
    for (value, ..) in boxes.IterMut() {
        loaded += *value
        *value = loaded
    }
    var left := total
    for (value, ..) in freight.IterMut() {
        left -= *value
        *value = left
    }
    Assert(loaded == stops.Len() && left == 0)
    try sys.Print("payload {total} stops {n}\n", (total, n: boxes.Len()))
    for (key, value) in boxes.Iter() {
        remaining := freight.Remove(key).Must()
        try sys.Print("at {id} boxes {n} remaining {remaining}\n", (id: *key, n: *value, remaining))
    }
    freight.FreeEmpty(a)
}
