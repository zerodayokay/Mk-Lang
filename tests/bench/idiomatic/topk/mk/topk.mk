// topk, Mk, idiomatic std. See ../README.md for the distributions.
// Why: a price report needs a sorted prefix of a table with ties.
// What: topk <levels> <k> <rounds> <seed> prints a positional checksum.
// How: copy each table, call Slice.TopK, then fold every selected row.
// Both the input generator and the checksum use wrapping u64 arithmetic.

struct Level {
    price: u64
    qty: u64
    orders: u64
}

Busier(x: &Level, y: &Level): bool {
    return x.qty > y.qty || (x.qty == y.qty && x.price < y.price)
}

Next(state: mut u64): u64 {
    *state = *state +% 0x9e3779b97f4a7c15
    var z := *state
    z = (z ^ (z >> 30)) *% 0xbf58476d1ce4e5b9
    z = (z ^ (z >> 27)) *% 0x94d049bb133111eb
    return z ^ (z >> 31)
}

export Main(sys: &System): OutOfMemory|ParseError|WriteError!void {
    n := Cast[int](try sys.args[1].ParseInt())
    k := Cast[int](try sys.args[2].ParseInt())
    rounds := Cast[int](try sys.args[3].ParseInt())
    var seed := Cast[u64](try sys.args[4].ParseInt())
    Assert(k > 0 && k <= n)
    var source := try sys.arena.Slice[Level](n)
    var work := try sys.arena.Slice[Level](n)
    var total: u64 = 0
    for pattern in 0..5 {
        for i in 0..n {
            qty := match pattern {
                0 { (Next(mut seed) >> 48) + 1 }
                1 { Cast[u64](i % 7 + 1) }
                2 { Cast[u64](n - i) }
                3 { Cast[u64](i + 1) }
                _ { u64(1) }
            }
            source[i] = Level(price: Cast[u64](i), qty, orders: 0)
        }
        for _ in 0..rounds {
            work.CopyFrom(source[..])
            count := work.TopK(k, Busier)
            Assert(count == k)
            for i in 0..count {
                Assert(i == 0 || Busier(&work[i - 1], &work[i]))
                row := work[i]
                total = total +% (row.price +% (row.qty << 32) +% row.orders) *% Cast[u64](i + 1)
            }
        }
    }
    try sys.Print("{total}\n", (total))
}
