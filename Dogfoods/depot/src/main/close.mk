// Why: a scanner may send the same dispatch ticket more than once.
// What: CloseShift sends pallets, retires empty and underweight returns,
// and reconciles all released weight with the opening balance.
// How: retain public tickets in a separate domain. A stale ticket cannot
// name a replacement pallet. Every completion is consumed exactly once.

import std.mem

struct Ticket {}

Dispatch(
    live: mut mem.HeapPool[int],
    tickets: mut mem.DomainPool[Ticket, int],
    ticket: mem.DomainHandle[Ticket, int],
    id: mem.Handle[int],
): mem.Outcome[int, int] {
    pending := tickets.Get(ticket) else {
        return mem.Outcome[int, int].New(mem.Completion.Failure(reason: 1))
    }
    weight := *pending
    Assert(tickets.Free(ticket))
    Assert(tickets.Get(ticket).IsNone())
    if weight == 0 {
        Assert(live.Remove(id))
        return mem.Outcome[int, int].New(mem.Completion.Canceled)
    }
    value := live.Take(id).Must()
    Assert(weight == value)
    return mem.Outcome[int, int].New(mem.Completion.Success(value))
}

CloseShift(sys: &System, a: &Alloc, ar: &Arena, weights: []int, picks: []int): Problem!void {
    var live := mem.HeapPool[int].New(a)
    onerr live.Free(a)
    var tickets := mem.DomainPool[Ticket, int].New(ar)
    var refs := List[mem.DomainHandle[Ticket, int]].New(ar)
    var ids := List[mem.Handle[int]].New(ar)
    var gross := 0
    for w in weights {
        // Weigh a pallet only after its empty ticket is issued.
        ticket := try tickets.Add(0)
        id := try live.Add(a, 0)
        *tickets.GetMut(ticket).Must() = w
        old := live.Replace(id, w)
        Assert(old.ok && old.value == 0)
        try ids.Push(id)
        try refs.Push(ticket)
        gross += w
    }
    Assert(tickets.Len() == live.Len())
    var shipped := 0
    var duplicate := 0
    var canceled := 0
    for i in picks {
        if i >= refs.Len() {
            fail Invalid
        }
        result := Dispatch(mut live, mut tickets, refs[i], ids[i])
        match result.Take() {
            .Success(value) { shipped += value }
            .Failure(reason) { duplicate += reason }
            .Canceled { canceled += 1 }
        }
        Assert(live.Get(ids[i]).IsNone())
    }
    // Unclaimed empty pallets go back into storage. A single unit
    // cannot travel unwrapped, so send it to the packing station.
    empty := live.Sweep(fn(h: mem.Handle[int], n: &int): bool { return *n != 0 })
    var repack := 0
    singles := live.SweepWith(
        fn(h: mem.Handle[int], n: &int): bool { return *n > 1 },
        fn(n: int) { repack += n },
    )
    Assert(singles == repack)
    var held := 0
    for (value, ..) in live.Iter() {
        held += *value
    }
    Assert(held + repack + shipped == gross)
    try sys.Print(
        "sent {shipped} duplicate {duplicate} canceled {canceled}\n",
        (shipped, duplicate, canceled),
    )
    try sys.Print("empty {empty} repack {repack} held {held}\n", (empty, repack, held))
    if live.Len() == 0 {
        live.FreeEmpty(a)
    } else {
        live.FreeEach(a, fn(n: int) { held -= n })
        Assert(held == 0)
    }
}
