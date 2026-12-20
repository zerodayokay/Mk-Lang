// Why: a truck has a fixed capacity. Refill the emptiest bins first.
// What: Restock selects up to the requested number of bins below a
// threshold and computes the total number of units to fetch.
// How: store indices into the original scan. Discard full bins in place
// before ordering the candidates by quantity and then by bin number.

Restock(sys: &System, a: &Alloc, arena: &Arena, levels: []int, limits: []int): Problem!void {
    if limits.Len() != 2 {
        fail Invalid
    }
    target := limits[0]
    capacity := limits[1]
    var ids := HeapList[int].New(a)
    defer ids.Free(a)
    try ids.Reserve(a, levels.Len())
    try ids.Resize(a, levels.Len(), 0)
    for i in 0..levels.Len() {
        ids[i] = i
    }
    var i := 0
    for i < ids.Len() {
        if levels[ids[i]] >= target {
            _ = ids.SwapRemove(i)
        } else {
            i += 1
        }
    }
    k := if capacity < ids.Len() { capacity } else { ids.Len() }
    _ = ids.TopK(k, fn(x: &int, y: &int): bool {
        if levels[*x] == levels[*y] {
            return *x < *y
        }
        return levels[*x] < levels[*y]
    })
    ids.Truncate(k)
    ids.ShrinkToFit(a)
    Assert(ids.Len() <= ids.Cap())
    var receipt := Text.New(arena)
    var total := 0
    for j in 0..ids.Len() {
        id := ids[j]
        n := target - levels[id]
        total += n
        var w := receipt.Writer()
        try Print(mut w, "bin {id} add {n}\n", (id, n))
        try w.Flush()
    }
    try sys.Print("{lines}total {total}\n", (lines: receipt.Str(), total))
}
