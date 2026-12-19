// Why: a replay's report needs summary figures over its fills.
// What: Summarize, Percentile, Vwap, Rank and Newest; Bar, AccountRow and
// Summary.
// How: computed in batches after the replay: price percentiles, VWAP by
// aggressor side, bars of a fixed number of trades, sizes, account volume.

import src.book

/// A bar: the fills of one run of `n` consecutive trades.
export struct Bar {
    export open: i64
    export high: i64
    export low: i64
    export close: i64
    export volume: i64
    export trades: int
}

/// What one account traded, as taker and as maker together.
export struct AccountRow {
    export account: u32
    export bought: i64
    export sold: i64
    export fills: int
}

/// The size classes of the fill-size histogram: up to 10, 50, 100, 500,
/// 1,000, 5,000 and above.
export const SizeClasses: int = 7

const SizeLimits: [6]i64 = [10, 50, 100, 500, 1_000, 5_000]

/// The batch results.
export struct Summary {
    export fills: int
    export p50: ?i64
    export p90: ?i64
    export p99: ?i64
    export vwap: ?i64
    export buy_vwap: ?i64
    export sell_vwap: ?i64
    export at_or_below_vwap: int
    export bars: List[Bar]
    export sizes: []int
    export accounts: List[AccountRow]
}

/// Computes the summary of `fills`, oldest first, with bars of `per_bar`
/// trades each (a short last bar is merged into the one before it). The
/// bars' volumes are summed by tasks under `io`, one per bar. Fails with
/// OutOfMemory when `a` cannot hold the working copies, which are
/// O(len(fills)). O(n log n).
export Summarize(a: &Arena, io: Io, fills: []book.Fill, per_bar: int): OutOfMemory!Summary from a {
    vwap := Vwap(fills)
    prices := try RankPrices(a, fills, vwap)
    (buy: buy_vwap, sell: sell_vwap) := try SideVwaps(a, fills)
    return Summary(
        fills: fills.Len(),
        p50: prices.p50,
        p90: prices.p90,
        p99: prices.p99,
        vwap,
        buy_vwap,
        sell_vwap,
        at_or_below_vwap: prices.below,
        bars: try Bars(a, io, fills, per_bar),
        sizes: try Sizes(a, fills),
        accounts: try Accounts(a, fills),
    )
}

/// The value at percentile `p` of `sorted`, nearest rank; none when empty.
export Percentile(sorted: []i64, p: int): ?i64 {
    if sorted.Len() == 0 {
        return none
    }
    rank := NearestRank(sorted.Len(), p)
    at := if rank == 0 { 0 } else { rank - 1 }
    v := sorted.Get(at) else return none
    return some(*v)
}

/// The volume-weighted average price of `fills`, rounded down.
export Vwap(fills: []book.Fill): ?i64 {
    var qty: i64 = 0
    var notional: i64 = 0
    for f in fills {
        qty += f.qty
        notional += f.qty * f.price
    }
    if qty == 0 {
        return none
    }
    return some(notional / qty)
}

/// The VWAP of the fills a buyer started and of those a seller started. A
/// copy of the fills is partitioned in place, buys first, then split.
SideVwaps(a: &Arena, fills: []book.Fill): OutOfMemory!(buy: ?i64, sell: ?i64) {
    var scratch := try a.Sub()
    defer scratch.Free()
    var xs := try scratch.Slice[book.Fill](fills.Len())
    xs.CopyFrom(fills)
    cut := xs.Partition(fn(f: &book.Fill): bool { return f.side == book.Side.Buy })
    (left, right) := xs.SplitAt(cut)
    return (buy: Vwap(left[..]), sell: Vwap(right[..]))
}

/// Bars of `per_bar` trades each, oldest first.
Bars(a: &Arena, io: Io, fills: []book.Fill, per_bar: int): OutOfMemory!List[Bar] from a {
    var bars := List[Bar].New(a)
    if fills.Len() == 0 || per_bar < 1 {
        return bars
    }
    n := 1 + (fills.Len() - 1) / per_bar
    try bars.Resize(n, Bar(..zero))
    // Give each task its own output slot and a read-only run of fills.
    // No intermediate quantities or running totals outlive the task.
    scope s := io.Scope() {
        var chunks := fills.Chunks(per_bar)
        for slot in bars.ChunksMut(1) {
            chunk := chunks.Next().Must() // n is the number of chunks
            s.go MakeBar(mut slot[0], chunk)
        }
    }
    if n >= 2 && bars[n - 1].trades * 2 < per_bar {
        merge := bars.GetPair(n - 2, n - 1) else return bars
        (a: prev, b: last) := merge
        prev.high = if last.high > prev.high { last.high } else { prev.high }
        prev.low = if last.low < prev.low { last.low } else { prev.low }
        prev.close = last.close
        prev.volume += last.volume
        prev.trades += last.trades
        _ = bars.Pop()
    }
    return bars
}

// One nonempty chunk. Sum quantities in input order during the same pass
// that finds the high and low prices.
MakeBar(out: mut Bar, fills: []book.Fill) {
    open := fills[0].price
    var high := open
    var low := open
    var volume: i64 = 0
    for f in fills {
        volume += f.qty
        if f.price > high {
            high = f.price
        }
        if f.price < low {
            low = f.price
        }
    }
    *out = Bar(open, high, low, close: fills[fills.Len() - 1].price, volume, trades: fills.Len())
}

/// How many fills fall in each size class.
Sizes(a: &Arena, fills: []book.Fill): OutOfMemory![]int from a {
    var counts := try a.Slice[int](SizeClasses)
    counts.Fill(0)
    for f in fills {
        var class := 0
        for limit in SizeLimits {
            if f.qty <= limit {
                break
            }
            class += 1
        }
        if c := counts.GetMut(class) {
            *c += 1
        }
    }
    return counts[..]
}

/// Each account's traded volume, the largest total first, ties by account.
Accounts(a: &Arena, fills: []book.Fill): OutOfMemory!List[AccountRow] from a {
    var by := Map[u32, AccountRow].New(a)
    for f in fills {
        sides := if f.side == book.Side.Buy { (
            buyer: f.taker.account,
            seller: f.maker.account,
        ) } else { (buyer: f.maker.account, seller: f.taker.account) }
        (buyer, seller) := sides
        b := try by.Ensure(buyer, AccountRow(account: buyer, bought: 0, sold: 0, fills: 0))
        b.bought += f.qty
        b.fills += 1
        if s := by.GetMut(&seller) {
            s.sold += f.qty
            s.fills += 1
        } else {
            try by.Set(seller, AccountRow(account: seller, bought: 0, sold: f.qty, fills: 1))
        }
    }
    var rows := try List[AccountRow].WithCapacity(a, by.Len())
    for (key, value) in by.Iter() {
        _ = key
        try rows.Push(*value)
    }
    // One row per account makes the tie-break a total order. A self-trade
    // contributes to both sides, so their sum can exceed the i64 maximum.
    rows.Sort(fn(x: &AccountRow, y: &AccountRow): bool {
        left := Cast[u64](x.bought) + Cast[u64](x.sold)
        right := Cast[u64](y.bought) + Cast[u64](y.sold)
        return if left == right { x.account < y.account } else { left > right }
    })
    return rows
}

/// The rank, from 1, of `account` in `rows`, which Accounts made; none when
/// the account did not trade. O(n), with no allocation.
export Rank(rows: []AccountRow, account: u32): ?int {
    for i, r in rows {
        if r.account == account {
            return some(i + 1)
        }
    }
    return none
}

/// The bars newest first, for a tail view, in `a`.
export Newest(a: &Arena, bars: []Bar): OutOfMemory!mut []Bar from a {
    var out := try a.Slice[Bar](bars.Len())
    out.CopyFrom(bars)
    out.Reverse()
    return out
}

test "percentiles use the nearest rank" {
    xs: [5]i64 = [10, 20, 30, 40, 50]
    Assert(Percentile(xs[..], 50).Must() == 30)
    Assert(Percentile(xs[..], 99).Must() == 50)
    Assert(Percentile(xs[..0], 50).IsNone())
}

test "selection partitions a copy for the two side VWAPs" (sys: &System) {
    fills := [
        book.Fill(side: book.Side.Sell, price: 9, qty: 2, ..zero),
        book.Fill(side: book.Side.Buy, price: 10, qty: 2, ..zero),
        book.Fill(side: book.Side.Buy, price: 20, qty: 3, ..zero),
        book.Fill(side: book.Side.Sell, price: 7, qty: 1, ..zero),
        book.Fill(side: book.Side.Buy, price: 40, qty: 1, ..zero),
    ]
    (buy, sell) := try SideVwaps(sys.arena, fills[..])
    Assert(buy.Must() == 20 && sell.Must() == 8)
    Assert(fills[0].price == 9 && fills[4].price == 40)
    empty := try SideVwaps(sys.arena, fills[..0])
    Assert(empty.buy.IsNone() && empty.sell.IsNone())
    first := try SideVwaps(sys.arena, fills[..1])
    Assert(first.buy.IsNone() && first.sell.Must() == 9)
    middle := try SideVwaps(sys.arena, fills[1..3])
    Assert(middle.buy.Must() == 16 && middle.sell.IsNone())
}
