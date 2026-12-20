// Why: the accumulator has to include each position once, including the
// unmatched even term in an odd-length sequence.
// What: independent iteration for short series and every pair of bytes.
// How: compare the scalar halves with a running sum and check the old byte,
// new byte and all neighbors for every addition on the smallest word size.

import std.atomic

test "wordlab partitions a series including its unmatched last term" {
    var expected: u64 = 0
    for i in 0..257 {
        w := Work(first: 7, step: ~u64(3), count: Cast[u64](i))
        a := Half(w, 0)
        b := Half(w, 1)
        Assert(a.sum +% b.sum == expected)
        Assert(a.terms + b.terms == w.count)
        expected +%= w.first +% (w.step *% w.count)
    }
}

test "wordlab byte operations preserve their neighbors at every carry" {
    var storage := Zero[Local]()
    data := atomic.SharedBytes.FromMut(mut storage.data)
    data.Fill8(0, 23, Registers)
    for i in 0..256 {
        for j in 0..256 {
            data.Store8(3, Cast[u8](i), atomic.Relaxed)
            got := Apply(&data, 8, 3, Step(op: Op.Add, arg: Cast[u64](j), replacement: 0))
            Assert(got.before == Cast[u64](i))
            for k in 0..Registers {
                want := if k == 3 { (i + j) % 256 } else { 23 }
                Assert(int(data.Load8(k, atomic.Relaxed)) == want)
            }
        }
    }
}
