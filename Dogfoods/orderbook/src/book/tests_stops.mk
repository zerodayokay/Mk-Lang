// Why: an amended stop loses its arrival priority. A cancelled stop
// must stay dead even after another order reuses its pool slot.
// What: a bounded stop replay on both sides of the book.
// How: rotate through client ids and trigger prices across pool sweeps.
// The last rotation gives the live arrivals in time order at each price.

import std.mem

test "waiting stops stay bounded and fire by price then arrival after pool reuse" (sys: &System) {
    for side in [Side.Buy, Side.Sell] {
        ar := try Arena.New(sys.heap)
        defer ar.Free()
        count := mem.Counting.New(sys.heap.Alloc())
        a := count.Alloc()
        slots := 97
        arrivals := slots + 4 * SweepEvery
        var book := try Engine.New(a, &ar, arrivals + 2, 0)
        onerr book.Free(a)
        sign := if side == Side.Buy { 1 } else { -1 }
        for i in 0..arrivals {
            id := ClientId(account: 1, serial: Cast[u32](i * 31 % slots))
            ts := i64(i)
            stop := i64(5200 + sign * (i % 9))
            cmd := if i < slots {
                Command.Add(ts, id, side, kind: Kind.Stop, qty: 1, price: 0, stop)
            } else {
                Command.Amend(ts, id, qty: 1, price: stop)
            }
            try book.Submit(a, cmd)
            Assert(book.Totals().stops <= 2 * slots + CompactSlack)
        }
        var live := slots
        for i in 0..slots {
            if i % 7 == 0 {
                id := ClientId(account: 1, serial: Cast[u32](i))
                try book.Submit(a, Command.Cancel(ts: i64(arrivals + i), id))
                live -= 1
                Assert(book.Totals().stops <= 2 * live + CompactSlack)
            }
        }
        // Trade one unit through all trigger prices. Exactly enough
        // liquidity remains to fill every live stop at the same price.
        price := i64(5200 + sign * 100)
        ts := i64(arrivals + slots)
        maker := ClientId(account: 2, serial: 0)
        taker := ClientId(account: 3, serial: 0)
        try book.Submit(
            a,
            Command.Add(
                ts,
                id: maker,
                side: side.Other(),
                kind: Kind.Limit,
                qty: i64(live + 1),
                price,
                stop: 0,
            ),
        )
        try book.Submit(
            a,
            Command.Add(ts: ts + 1, id: taker, side, kind: Kind.Market, qty: 1, price: 0, stop: 0),
        )
        Assert(book.Totals().stops == 0 && book.Totals().live == 0)
        Assert(book.Trades().Count() == live + 1)
        var fill := 1
        for tick in 0..9 {
            for i in arrivals - slots..arrivals {
                serial := i * 31 % slots
                if serial % 7 == 0 || i % 9 != tick {
                    continue
                }
                trade := book.Trades().All()[fill]
                Assert(trade.taker.serial == Cast[u32](serial) && trade.taker_seq == i)
                Assert(trade.maker.Eq(&maker) && trade.qty == 1 && trade.price == price)
                fill += 1
            }
        }
        Assert(fill == live + 1)
        book.Free(a)
        Assert(count.Live() == 0 && count.Bytes() == 0)
    }
}

test "stop trigger keeps queued stop live on OutOfMemory" (sys: &System) {
    ar := try Arena.New(sys.heap)
    defer ar.Free()
    count := mem.Counting.New(sys.heap.Alloc())
    a := count.Alloc()
    var book := try Engine.New(a, &ar, 4, 0)
    defer book.Free(a)
    stop_id := ClientId(account: 1, serial: 1)
    try book.Submit(
        a,
        Command.Add(
            ts: 1,
            id: stop_id,
            side: Side.Buy,
            kind: Kind.Stop,
            qty: 1,
            price: 0,
            stop: 100,
        ),
    )
    fail_once := mem.Failing.New(a, 0)
    fa := fail_once.Alloc()
    var fired := HeapList[mem.Handle[Order]].New(fa)
    defer fired.Free(fa)
    var failed := false
    book.buy_stops.Trigger(fa, &book.orders, 100, mut fired) else {
        failed = true
    }
    Assert(failed)
    Assert(book.buy_stops.queue.Len() == 1 && book.buy_stops.live == 1)
    Assert(fired.Len() == 0)
    try book.buy_stops.Trigger(fa, &book.orders, 100, mut fired)
    Assert(book.buy_stops.queue.Len() == 0 && book.buy_stops.live == 0)
    Assert(fired.Len() == 1)
}
