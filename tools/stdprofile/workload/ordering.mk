// Why: sorting more data or permitting more pending results costs work
// regardless of the exact interleaving observed in a timed run.
// What: order book selection and an ordered queue with a late head.
// How: count calls to the tie-breaking predicate. Issue a full window
// of tickets, complete them in reverse, then deliver through the ring.

import std.coll
import std.mem

struct Price {
    price: int
    qty: int
    calls: &Cell[int]
}

Busier(x: &Price, y: &Price): bool {
    x.calls.Store(x.calls.Load() + 1)
    return x.qty > y.qty || (x.qty == y.qty && x.price < y.price)
}

Prices(w: mut Writer, c: &mem.Counting): WriteError|OutOfMemory!void {
    calls := Cell[int].New(0)
    var ar := try Arena.NewIn(c.Alloc())
    defer ar.Free()
    var rows := try List[Price].WithCapacity(&ar, 4097)
    for price in 0..4097 {
        try rows.Push(Price(price, qty: (price * 37) % 101, calls: &calls))
    }
    begin := Start.Now(c)
    kept := rows.TopK(17, Busier)
    var sum := 0
    for i in 0..kept {
        sum += (i + 1) * (rows[i].price + rows[i].qty * 4097)
    }
    try Print(w, "prices items={n} checksum={sum} kept={kept} comparisons={cmp}", (
        n: rows.Len(), sum, kept, cmp: calls.Load(),
    ))
    try Retained(w, c, begin)
}

Ordered(w: mut Writer): WriteError!void {
    var tickets := coll.FixedRing[int, 32].New([0; 32])
    var ready: [32]bool = Zero()
    var pending := 0
    var peak := 0
    var sum := 0
    var delivered := 0
    for batch in 0..128 {
        for slot in 0..32 {
            Assert(tickets.TryPush(batch * 32 + slot).IsNone())
        }
        for step in 0..32 {
            ready[31 - step] = true
            pending += 1
            if pending > peak { peak = pending }
            for head := tickets.Get(0) {
                slot := *head % 32
                if !ready[slot] { break }
                ready[slot] = false
                pending -= 1
                id := tickets.PopFront().Must()
                delivered += 1
                sum += delivered * id
            }
        }
    }
    Assert(tickets.Len() == 0 && pending == 0)
    try Print(
        w,
        "ordered items={delivered} checksum={sum} pending_peak={peak}\n",
        (delivered, sum, peak),
    )
}

// Measure both allocation strategies from an empty list. The same items
// and checksum make a missing append visible on either path.
AppendRows(w: mut Writer, c: &mem.Counting, reserve: bool): WriteError|OutOfMemory!void {
    begin := Start.Now(c)
    a := c.Alloc()
    var rows := HeapList[int].New(a)
    defer rows.Free(a)
    if reserve { try rows.Reserve(a, 2049) }
    var growth := 0
    for i in 0..2049 {
        capacity := rows.Cap()
        try rows.Push(a, i)
        if rows.Cap() > capacity { growth += 1 }
    }
    var sum := 0
    for i in 0..rows.Len() {
        sum += rows[i]
    }
    name := if reserve { "reserved" } else { "append" }
    try Print(w, "{name} items={n} checksum={sum} growth={growth} capacity={capacity}", (
        name, n: rows.Len(), sum, growth, capacity: rows.Cap(),
    ))
    try Retained(w, c, begin)
}
