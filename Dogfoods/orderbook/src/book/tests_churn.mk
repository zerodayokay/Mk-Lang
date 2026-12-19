// Why: amending an order leaves an old handle queued ahead of its replacement.
// What: a one-price replay checked against a client's open-order ledger.
// How: a client removes and reinserts each amendment in arrival order. Its
// slots recycle immediately while the engine sweeps only every 4096 commands.

import std.coll
import std.mem

struct ClientLedger {}

struct Pending {
    seq: int
    qty: i64
}

test "amendments bound the queue and preserve price-time priority across sweeps" (sys: &System) {
    for side in [Side.Buy, Side.Sell] {
        var arena := try Arena.New(sys.heap)
        defer arena.Free()
        count := mem.Counting.New(sys.heap.Alloc())
        a := count.Alloc()
        slots := 97
        arrivals := 4 * SweepEvery + 31
        var engine := try Engine.New(a, &arena, arrivals + 1, 0)
        onerr engine.Free(a)
        var ledger := mem.DomainPool[ClientLedger, Pending].New(&arena)
        var fifo := coll.IndexMap[ClientId, mem.DomainHandle[ClientLedger, Pending]].New(&arena)
        var volume: i64 = 0
        for i in 0..arrivals {
            id := ClientId(account: 7, serial: Cast[u32]((i * 31) % slots))
            qty := i64(i % 19 + 1)
            if old := fifo.Remove(&id) {
                volume -= ledger.Get(old).Must().qty
                Assert(ledger.Free(old))
                try engine.Submit(a, Command.Amend(ts: i64(i), id, qty, price: 10125))
                fresh := try ledger.Add(Pending(seq: i, qty))
                // A late confirmation for the old order must not touch the new one.
                Assert(ledger.GetMut(old).IsNone() && !ledger.Free(old))
                try fifo.Set(id, fresh)
            } else {
                try engine.Submit(
                    a,
                    Command.Add(
                        ts: i64(i),
                        id,
                        side,
                        kind: Kind.Limit,
                        qty,
                        price: 10125,
                        stop: 0,
                    ),
                )
                try fifo.Set(id, try ledger.Add(Pending(seq: i, qty)))
            }
            volume += qty
        }
        Assert(fifo.Len() == slots && ledger.Len() == slots)
        Assert(engine.Totals().swept == 4 * SweepEvery - slots)
        // One level with fewer than 100 live handles needs a small queue even
        // during compaction. Measure before the trade log starts to grow.
        Assert(count.Peak() < 32 * 1024)
        taker := ClientId(account: 8, serial: 0)
        try engine.Submit(
            a,
            Command.Add(
                ts: i64(arrivals),
                id: taker,
                side: side.Other(),
                kind: Kind.Market,
                qty: volume,
                price: 0,
                stop: 0,
            ),
        )
        Assert(engine.Trades().Count() == slots && engine.Totals().live == 0)
        var n := 0
        for (key, value) in fifo.Iter() {
            expected := ledger.Get(*value).Must()
            fill := engine.Trades().All()[n]
            Assert(fill.maker.Eq(key) && fill.maker_seq == expected.seq)
            Assert(fill.qty == expected.qty && fill.price == 10125)
            n += 1
        }
        Assert(n == slots)
        engine.Free(a)
        Assert(count.Live() == 0 && count.Bytes() == 0)
    }
}
