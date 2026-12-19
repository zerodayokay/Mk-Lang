// Why: a prefix of prices must agree with sorting every traded price,
// even when a tie straddles the last place.
// What: compare Busiest with a stable sort and bound its arena traffic.
// How: the tree supplies the reference in ascending price order. Only the
// result arena uses the counting and refusing allocators.

import std.mem

test "selection matches the busiest prices from a full stable sort" (sys: &System) {
    for size in [0, 1, 6, 7, 31, 64, 257, 4_097] {
        for shape in 0..5 {
            var a := try Arena.New(sys.heap)
            defer a.Free()
            var trades := Trades.New(sys.heap.Alloc(), &a)
            defer trades.Free(sys.heap.Alloc())
            for i in 0..size {
                qty := match shape {
                    0 { 1 }
                    1 { i + 1 }
                    2 { size - i }
                    3 { i % 7 + 1 }
                    _ { (i * 61 + i * i) % 257 + 1 }
                }
                try trades.volume.Set(i64(10_000 + i), i64(qty))
            }
            var all := List[Depth].New(&a)
            for (key, value) in trades.volume.Iter() {
                try all.Push(Depth(price: *key, qty: *value, orders: 0))
            }
            try all.SortStable(a.Alloc(), fn(x: &Depth, y: &Depth): bool { return x.qty > y.qty })
            for k in [
                -1,
                0,
                1,
                3,
                4,
                11,
                32,
                size / 2,
                size - 1,
                size,
                size + 1,
                9223372036854775807,
            ] {
                got := try trades.Busiest(&a, k)
                want := if k < 0 { 0 } else if k < size { k } else { size }
                Assert(got.Len() == want)
                for i, d in got {
                    Assert(d.price == all[i].price && d.qty == all[i].qty && d.orders == 0)
                }
            }
        }
    }
}

test "selection bounds the price report arena and retries a refused result" (sys: &System) {
    var trades := Trades.New(sys.heap.Alloc(), sys.arena)
    defer trades.Free(sys.heap.Alloc())
    for i in 0..4_097 {
        try trades.volume.Set(i64(i), i64(i % 7 + 1))
    }
    count := mem.Counting.New(sys.heap.Alloc())
    var a := try Arena.NewIn(count.Alloc())
    onerr a.Free()
    initial := count.Totals()
    got := try trades.Busiest(&a, 3)
    Assert(got.Len() == 3 && got[0].price == 6 && got[2].price == 20)
    final := count.Totals()
    try sys.Print(
        "price report: {n} extra arena chunks, {peak} peak bytes\n",
        (n: final.alloc_requests - initial.alloc_requests, peak: count.Peak()),
    )
    Assert(final.alloc_requests == initial.alloc_requests && got.Cap() <= 6)
    Assert(final.grow_requests == initial.grow_requests && final.granted_bytes == initial.granted_bytes)
    a.Free()
    Assert(count.Live() == 0 && count.Bytes() == 0)

    source := count.Alloc()
    for persistent in [false, true] {
        failed := if persistent { mem.Failing.NewFrom(
            source,
            1,
        ) } else { mem.Failing.New(source, 1) }
        var small := try Arena.NewIn(failed.Alloc())
        onerr small.Free()
        Assert(PriceReportRefused(&trades, &small))
        Assert(failed.Failed() == 1 && trades.Prices() == 4_097)
        if persistent {
            Assert(PriceReportRefused(&trades, &small))
            Assert(failed.Failed() == 2)
        } else {
            retry := try trades.Busiest(&small, 1_000)
            Assert(retry.Len() == 1_000 && retry[0].price == 6)
        }
        small.Free()
        Assert(count.Live() == 0 && count.Bytes() == 0)
    }
}

PriceReportRefused(t: &Trades, a: &Arena): bool {
    _ = t.Busiest(a, 1_000) else return true
    return false
}
