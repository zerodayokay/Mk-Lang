// Why: weight can move only among distinct live pallets.
// What: Balance distributes a selected group as evenly as possible.
// How: borrow the selected slots together. Round down the base amount and
// leave the remainder on the earliest picks. An arena copy supplies a
// second accounting pass over the owning pool.

import std.mem

Portion(total: int, n: int, i: int): int {
    return total / n + (if i < total % n { 1 } else { 0 })
}

Balance(sys: &System, a: &Alloc, ar: &Arena, weights: []int, picks: []int): Problem!void {
    if picks.Len() < 2 || picks.Len() > 4 {
        fail Invalid
    }
    var local := mem.Pool[int].New(ar)
    var live := mem.HeapPool[int].New(a)
    defer live.Free(a)
    var src := List[mem.Handle[int]].New(ar)
    var dst := List[mem.Handle[int]].New(ar)
    var initial := 0
    for w in weights {
        try src.Push(try local.Add(w))
        id := try live.Add(a, 0)
        *live.GetMut(id).Must() = w
        try dst.Push(id)
        initial += w
    }
    Assert(local.Len() == live.Len())
    var total := 0
    for k in picks {
        if k >= weights.Len() {
            fail Invalid
        }
        total += weights[k]
    }
    i := picks[0]
    j := picks[1]
    if picks.Len() == 2 {
        p := live.GetPair(dst[i], dst[j]) else fail Invalid
        *p.a = Portion(total, 2, 0)
        *p.b = total / 2
        pair := local.GetPair(src[i], src[j]).Must()
        *pair.a = total - total / 2
        *pair.b = total / 2
    } else if picks.Len() == 3 {
        k := picks[2]
        p := live.GetManyMut3(dst[i], dst[j], dst[k]) else fail Invalid
        *p.a = Portion(total, 3, 0)
        *p.b = Portion(total, 3, 1)
        *p.c = total / 3
        q := local.GetManyMut3(src[i], src[j], src[k]).Must()
        *q.a = (total + 2) / 3
        *q.b = (total + 1) / 3
        *q.c = total / 3
    } else {
        k := picks[2]
        m := picks[3]
        p := live.GetManyMut[4]([dst[i], dst[j], dst[k], dst[m]]) else fail Invalid
        q := local.GetManyMut[4]([src[i], src[j], src[k], src[m]]).Must()
        for x in 0..4 {
            *p[x] = Portion(total, 4, x)
            *q[x] = (total + 3 - x) / 4
        }
    }
    for id in picks {
        value := *live.Get(dst[id]).Must()
        Assert(value == *local.Get(src[id]).Must())
        try sys.Print("pallet {id} weight {value}\n", (id, value))
    }
    var check := 0
    for (value, ..) in local.Iter() {
        check += *value
    }
    Assert(initial == check)
    // Convert weights to differences from the original plan, then retire
    // each slot. Record the total mass moved, counting the receiving side.
    for n in 0..weights.Len() {
        *live.GetMut(dst[n]).Must() -= weights[n]
    }
    var balance := 0
    for (value, ..) in live.IterMut() {
        balance += *value
        if *value < 0 {
            *value = 0
        }
    }
    Assert(balance == 0)
    var moved := 0
    for n in 0..dst.Len() {
        ok := live.FreeWith(dst[n], fn(value: int) { moved += value })
        Assert(ok && live.Get(dst[n]).IsNone())
    }
    try sys.Print("transferred {moved}\n", (moved))
}
