// Why: a closed price band must include its last tick even when there is no
// next tick to serve as an exclusive limit.
// What: checks Ladder.Rest, Ladder.Band and Trades.VolumeBand.
// How: rest two prices, trade at the highest representable tick and refuse
// each allocation needed to open a price level.

import std.mem

const LastTick: i64 = 9_223_372_036_854_775_807

test "price bands include both ends at the last tick" (sys: &System) {
    a := sys.heap.Alloc()
    for side in [Side.Buy, Side.Sell] {
        var e := try Engine.New(a, sys.arena, 3, 0)
        defer e.Free(a)
        for i in 0..2 {
            id := ClientId(account: 1, serial: Cast[u32](i))
            price := LastTick - i64(i)
            try e.Submit(a, Command.Add(ts: 0, id, side, kind: Kind.Limit, qty: 2, price, stop: 0))
        }
        (bids, asks) := try e.Band(sys.arena, LastTick - 1, LastTick)
        all := try e.Band(sys.arena, -9223372036854775808, LastTick)
        Assert(all.bids.Len() == bids.Len() && all.asks.Len() == asks.Len())
        inverted := try e.Band(sys.arena, LastTick, LastTick - 1)
        Assert(inverted.bids.Len() == 0 && inverted.asks.Len() == 0)
        if side == Side.Buy {
            Assert(bids.Len() == 2 && asks.Len() == 0)
            Assert(bids[0].price == LastTick && bids[1].price == LastTick - 1)
        } else {
            Assert(asks.Len() == 2 && bids.Len() == 0)
            Assert(asks[0].price == LastTick - 1 && asks[1].price == LastTick)
        }
        for i in 0..2 {
            id := ClientId(account: 1, serial: Cast[u32](i))
            try e.Submit(a, Command.Cancel(ts: 1, id))
        }
        empty := try e.Band(sys.arena, LastTick - 1, LastTick)
        Assert(empty.bids.Len() == 0 && empty.asks.Len() == 0)
        Assert(e.orders.done.Len() == 2)
        var seen: [2]bool = Zero()
        for id in e.orders.done.Iter() {
            Assert(id.account == 1 && !e.orders.Has(id))
            seen[Cast[int](id.serial)] = true
        }
        Assert(seen[0] && seen[1])
    }
}

test "price bands include a single trade at the last tick" (sys: &System) {
    a := sys.heap.Alloc()
    var trades := Trades.New(a, sys.arena)
    defer trades.Free(a)
    try trades.Record(a, Fill(price: LastTick, qty: 1, ..zero))
    rows := try trades.VolumeBand(sys.arena, LastTick, LastTick)
    Assert(rows.Len() == 1 && rows[0].price == LastTick && rows[0].qty == 1)
}

test "price bands omit a level whose first order failed, then include the retry" (sys: &System) {
    var orders := try Orders.New(sys.arena, 1)
    h := try orders.Add(Order(price: 17, qty: 3, left: 3, ..zero))
    for at in 0..2 {
        c := mem.Counting.New(sys.heap.Alloc())
        f := mem.Failing.New(c.Alloc(), at)
        a := f.Alloc()
        var side := Ladder.New(a, Side.Sell)
        onerr side.Free(a)
        side.Rest(a, 17, 3, h) else {
            Assert(side.LevelCount() == 0 && side.Best().IsNone())
            Assert((try side.Band(sys.arena, 17, 17)).Len() == 0)
            try side.Rest(a, 17, 3, h)
        }
        Assert(f.Failed() == 1 && side.LevelCount() == 1 && side.Best().Must() == 17)
        Assert(side.Quantity() == 3)
        side.Free(a)
        Assert(c.Live() == 0 && c.Bytes() == 0)
    }
}
