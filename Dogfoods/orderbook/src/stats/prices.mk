// Why: a replay needs three price ranks and the number of fills at or
// below VWAP. Many fills can trade at the same few ticks.
// What: PriceRanks, RankPrices and CountPrices.
// How: search cumulative counts when the tick range is dense. For short
// or sparse replays, sort a copy of the prices and search it directly.

import src.book

struct PriceRanks {
    p50: ?i64
    p90: ?i64
    p99: ?i64
    below: int
}

// Skip the range pass on short runs. Even for widely separated prices
// the working storage is bounded by one word per fill.
RankPrices(a: &Arena, fills: []book.Fill, vwap: ?i64): OutOfMemory!PriceRanks {
    n := fills.Len()
    if n >= 64 {
        var lo := fills[0].price
        var hi := lo
        for f in fills[1..] {
            if f.price < lo {
                lo = f.price
            }
            if f.price > hi {
                hi = f.price
            }
        }
        // The book accepts positive ticks. Fall back before subtracting
        // signed extremes, and require at least four fills per slot.
        if lo >= 0 && hi - lo < i64(n / 4) {
            return try CountPrices(a, fills, lo, hi, vwap)
        }
    }
    var sorted := try a.Slice[i64](n)
    for i, f in fills {
        sorted[i] = f.price
    }
    sorted.Sort(fn(x: &i64, y: &i64): bool { return *x < *y })
    var below := 0
    if v := vwap {
        below = sorted.Search(&v, fn(x: &i64, k: &i64): bool { return *x <= *k })
    }
    return PriceRanks(
        p50: Percentile(sorted[..], 50),
        p90: Percentile(sorted[..], 90),
        p99: Percentile(sorted[..], 99),
        below,
    )
}

// One count per tick, including gaps. After the scan, counts[i] is the
// number of fills at or below lo + i. A percentile is the first tick whose
// count reaches the required rank, even if the next few ticks are empty.
CountPrices(a: &Arena, fills: []book.Fill, lo: i64, hi: i64, vwap: ?i64): OutOfMemory!PriceRanks {
    var counts := try a.Slice[int](int(hi - lo) + 1)
    for f in fills {
        counts[int(f.price - lo)] += 1
    }
    var total := 0
    for count in mut counts {
        total += *count
        *count = total
    }
    var below := 0
    if v := vwap {
        if v >= hi {
            below = total
        } else if v >= lo {
            below = counts[int(v - lo)]
        }
    }
    return PriceRanks(
        p50: some(TickAt(counts[..], lo, NearestRank(total, 50))),
        p90: some(TickAt(counts[..], lo, NearestRank(total, 90))),
        p99: some(TickAt(counts[..], lo, NearestRank(total, 99))),
        below,
    )
}

TickAt(counts: []int, lo: i64, rank: int): i64 {
    i := counts.Search(&rank, fn(x: &int, k: &int): bool { return *x < *k })
    return lo + i64(i)
}

// ceil(n * p / 100), splitting n first so the product fits for p in 0..100.
NearestRank(n: int, p: int): int {
    return n / 100 * p + (n % 100 * p + 99) / 100
}
