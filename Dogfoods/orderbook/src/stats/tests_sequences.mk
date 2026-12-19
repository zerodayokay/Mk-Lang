// Why: price summaries, bars and account ranks must agree with the replay
// even at a density cutoff, a tied rank or a short final bar.
// What: tests for RankPrices, Bars, Accounts and Rank.
// How: count fills on either side of each reported percentile, compare
// whole bars against the input and exercise arena refusal and retry.

import src.book
import std.mem

// A nearest-rank price owns the rank exactly when fewer fills are strictly
// below that price and at least that many are at or below it.
CheckRank(fills: []book.Fill, p: int, price: ?i64) {
    if fills.Len() == 0 {
        Assert(price.IsNone())
        return
    }
    tick := price.Must()
    var less := 0
    var through := 0
    for f in fills {
        if f.price < tick {
            less += 1
        }
        if f.price <= tick {
            through += 1
        }
    }
    rank := (fills.Len() * p + 99) / 100
    Assert(less < rank && rank <= through)
}

test "replay sequences find exact ranks on both sides of the density cutoff" (sys: &System) {
    var xs := try sys.arena.Slice[book.Fill](1024)
    max: i64 = 9_223_372_036_854_775_807
    min := -max - 1
    for n in [0, 1, 11, 63, 64, 65, 99, 100, 101, 1024] {
        for gap in [i64(0), 1, 15, 16, 255, 256, max] {
            for i in 0..n {
                xs[i] = book.Fill(
                    price: if i % 5 < 3 { max - gap } else { max },
                    ts: i64(i),
                    ..zero
                )
            }
            for v in [min, max - gap, max - 1, max] {
                got := try RankPrices(sys.arena, xs[..n], some(v))
                CheckRank(xs[..n], 50, got.p50)
                CheckRank(xs[..n], 90, got.p90)
                CheckRank(xs[..n], 99, got.p99)
                var below := 0
                for i in 0..n {
                    Assert(xs[i].ts == i64(i))
                    if xs[i].price <= v {
                        below += 1
                    }
                }
                Assert(got.below == below)
            }
        }
    }
    xs[0].price = min
    signed := try RankPrices(sys.arena, xs[..], some(min))
    Assert(signed.below == 1)
    CheckRank(xs[..], 50, signed.p50)
    Assert(NearestRank(9_223_372_036_854_775_807, 100) == 9_223_372_036_854_775_807)
}

test "replay sequences bound scratch and keep fills intact on refusal and retry" (sys: &System) {
    var xs := try sys.arena.Slice[book.Fill](8192)
    for i in 0..xs.Len() {
        xs[i] = book.Fill(price: 100 + i64(i % 44), qty: 1, ..zero)
    }
    // A dense distribution and its bars fit in the first arena chunk.
    // Even one extra word per fill would need another allocation.
    count := mem.Counting.New(sys.heap.Alloc())
    limit := mem.Failing.NewFrom(count.Alloc(), 1)
    var small := try Arena.NewIn(limit.Alloc())
    onerr small.Free()
    ranks := try RankPrices(&small, xs[..], none)
    Assert(ranks.below == 0)
    CheckRank(xs[..], 99, ranks.p99)
    bars := try Bars(&small, sys.io, xs[..], 512)
    Assert(bars.Len() == 16 && bars[15].volume == 512)
    Assert(limit.Requests() == 1)
    small.Free()
    Assert(count.Live() == 0 && count.Bytes() == 0)
    // A larger histogram and a sparse price copy each need a second chunk.
    for span in [2048, 2049] {
        for i in 0..xs.Len() {
            xs[i].price = i64(i % span)
        }
        once := mem.Failing.New(count.Alloc(), 1)
        var a := try Arena.NewIn(once.Alloc())
        onerr a.Free()
        var refused := false
        _ = RankPrices(&a, xs[..], some(0)) else {
            refused = true
        }
        Assert(refused && once.Failed() == 1)
        retry := try RankPrices(&a, xs[..], some(0))
        CheckRank(xs[..], 90, retry.p90)
        for i, f in xs {
            Assert(f.price == i64(i % span) && f.qty == 1)
        }
        a.Free()
        Assert(count.Live() == 0 && count.Bytes() == 0)
    }
}

test "replay sequences merge only a last bar shorter than half a bar" (sys: &System) {
    prices: [11]i64 = [5, 9, 1, 4, 8, 7, 3, 6, 4, 5, 12]
    var xs := try sys.arena.Slice[book.Fill](prices.Len())
    for i, p in prices {
        xs[i] = book.Fill(price: p, qty: i64(i + 1), ..zero)
    }
    for n in 0..12 {
        for width in [1, 2, 3, 4, 5, 6, 12] {
            bars := try Bars(sys.arena, sys.io, xs[..n], width)
            var pos := 0
            for bar in bars {
                Assert(pos < n)
                left := n - pos
                k := if left < width + (width + 1) / 2 { left } else { width }
                Assert(bar.trades == k && bar.open == prices[pos] && bar.close == prices[pos + k - 1])
                var low := prices[pos]
                var high := low
                var volume: i64 = 0
                for i in pos..(pos + k) {
                    volume += i64(i + 1)
                    if prices[i] < low {
                        low = prices[i]
                    }
                    if prices[i] > high {
                        high = prices[i]
                    }
                }
                Assert(bar.volume == volume && bar.low == low && bar.high == high)
                pos += k
            }
            Assert(pos == n)
        }
    }
    empty := try Bars(sys.arena, sys.io, xs[..], 0)
    Assert(empty.Len() == 0)
}

test "replay sequences rank accounts by total volume then account number" (sys: &System) {
    x := book.ClientId(account: 7, serial: 1)
    y := book.ClientId(account: 4, serial: 1)
    z := book.ClientId(account: 12, serial: 1)
    fills := [
        book.Fill(taker: x, maker: y, side: book.Side.Sell, qty: 3, ..zero),
        book.Fill(taker: x, maker: y, side: book.Side.Buy, qty: 4, ..zero),
        book.Fill(taker: z, maker: z, side: book.Side.Buy, qty: 1 << 62, ..zero),
    ]
    rows := try Accounts(sys.arena, fills[..])
    Assert(rows.Len() == 3 && rows.Cap() == 3)
    Assert(rows[0].account == 12 && rows[0].fills == 2)
    Assert(rows[1].account == 4 && rows[1].bought == 3 && rows[1].sold == 4)
    Assert(rows[2].account == 7 && rows[2].bought == 4 && rows[2].sold == 3)
    Assert(Rank(rows[..], 12).Must() == 1 && Rank(rows[..], 7).Must() == 3)
    Assert(Rank(rows[..], 8).IsNone() && Rank(rows[..0], 7).IsNone())
}
