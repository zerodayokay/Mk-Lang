// Why: pickers must see unfilled requests in the order customers made them.
// What: Fill pairs requests with arrivals and reports partial and excess lots.
// How: keep each key's original position while counting repeats. Remove
// exactly filled keys from both queues before enumerating the survivors.

import std.coll

Fill(sys: &System, a: &Alloc, arena: &Arena, plan: []int, scan: []int): Problem!void {
    var pending := coll.IndexMap[int, int].New(arena)
    // Labels are small bounded integers. The keyed index demonstrates
    // that the receipt order is independent of the chosen hash key.
    var stock := coll.HeapIndexMap[int, int].NewKeyed(a, HashKey.Of(13, 71))
    onerr stock.Free(a)
    try pending.Reserve(plan.Len())
    try stock.Reserve(a, scan.Len())
    for bin in plan {
        *(try pending.Ensure(bin, 0)) += 1
    }
    for bin in scan {
        var e := stock.Entry(&bin)
        if e.Found() {
            *e.Value().Must() += 1
        } else {
            _ = try e.Insert(a, bin, 1)
        }
    }
    Assert(pending.Len() <= pending.Cap() && stock.Len() <= stock.Cap())
    var shipped := coll.HeapIndexMap[int, int].New(a)
    defer shipped.Free(a)
    for id in plan {
        if !pending.Has(&id) || !stock.Has(&id) {
            continue
        }
        need := *pending.Get(&id).Must()
        have := *stock.Get(&id).Must()
        amount := if need < have { need } else { have }
        *(try shipped.Ensure(a, id, 0)) += amount
        if need == amount {
            Assert(pending.Remove(&id).Must() == need)
        } else {
            prev := try pending.Replace(id, need - amount)
            Assert(prev.Must() == need)
        }
        if have == amount {
            Assert(stock.Remove(&id).Must() == have)
        } else {
            prev := try stock.Replace(a, id, have - amount)
            Assert(prev.Must() == have)
        }
    }
    var sent := 0
    for (key, value) in shipped.Iter() {
        sent += *value
        try sys.Print("ship {id} x{n}\n", (id: *key, n: *value))
    }
    var remaining := 0
    for (key, value) in pending.Iter() {
        remaining += *value
        try sys.Print("wait {id} x{n}\n", (id: *key, n: *value))
    }
    Assert(remaining + sent == plan.Len())
    var over := 0
    try sys.Print(
        "fulfilled {sent} waiting {remaining} excess {extra}\n",
        (sent, remaining, extra: scan.Len() - sent),
    )
    stock.FreeEach(a, fn(id: int, count: int) {
        Assert(!pending.Has(&id))
        over += count
    })
    Assert(sent + over == scan.Len())
}
