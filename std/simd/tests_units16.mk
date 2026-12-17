// Why: 16-bit slice primitives in std.simd must produce identical answers at
// compile time, on scalar/freestanding paths, and across 128/256/512-bit
// vector kernels for every length and alignment.
//
// What: unit and property tests for IndexUnit16, Equal16, Count16,
// PrefilterPair16, IndexSub16, and TwoWay16, plus compile-time const checks.
//
// How: exercises lengths spanning 0 through 263 (before, at, and past lane
// boundaries and dispatch thresholds) using stack buffers so tests stay
// dependency-free in Layer 0, plus repeated-prefix adversarial needles and Words16.

const ConstArrHit: [4]u16 = [u16(0x0041), u16(0xD83D), u16(0xDE00), u16(0xFFFF)]
const ConstArrShort: [3]u16 = [u16(1), u16(2), u16(3)]
const ConstArrNine: [9]u16 = [
    u16(10),
    u16(20),
    u16(30),
    u16(40),
    u16(50),
    u16(60),
    u16(70),
    u16(80),
    u16(90),
]
const ConstArrPairA: [2]u16 = [u16(10), u16(20)]
const ConstArrPairB: [2]u16 = [u16(10), u16(21)]
const ConstArrCnt: [9]u16 = [u16(1), u16(2), u16(1), u16(3), u16(1), u16(4), u16(1), u16(5), u16(1)]
const ConstArrPre: [5]u16 = [u16(1), u16(2), u16(3), u16(4), u16(5)]
const ConstArrHay: [6]u16 = [u16(1), u16(2), u16(1), u16(2), u16(3), u16(4)]
const ConstArrSub: [3]u16 = [u16(2), u16(3), u16(4)]

const ConstIndexHit: ?int = IndexUnit16(&ConstArrHit, u16(0xDE00))
const ConstIndexMiss: ?int = IndexUnit16(&ConstArrShort, u16(9))
const ConstEqualYes: bool = Equal16(&ConstArrNine, &ConstArrNine)
const ConstEqualNo: bool = Equal16(&ConstArrPairA, &ConstArrPairB)
const ConstCount: int = Count16(&ConstArrCnt, u16(1))
const ConstPrefilter: ?int = PrefilterPair16(&ConstArrPre, 3, 0, u16(2), 2, u16(4))
const ConstSub: ?int = IndexSub16(&ConstArrHay, &ConstArrSub)

AssertSomeEq(got: ?int, want: int) {
    match got {
        some(v) { Assert(v == want) }
        none { Assert(false) }
    }
}

AssertNone(got: ?int) {
    Assert(got.IsNone())
}

test "units16 compile-time const results" {
    AssertSomeEq(ConstIndexHit, 2)
    AssertNone(ConstIndexMiss)
    Assert(ConstEqualYes)
    Assert(!ConstEqualNo)
    Assert(ConstCount == 5)
    AssertSomeEq(ConstPrefilter, 1)
    AssertSomeEq(ConstSub, 3)
}

test "IndexUnit16 across lengths and alignments" {
    var raw_buf: [272]u16 = [u16(0); 272]
    for i in 0..272 {
        raw_buf[i] = Trunc[u16]((i * 17 + 3) % 60000)
    }
    lens := [0, 1, 7, 8, 9, 15, 16, 17, 31, 32, 33, 63, 64, 65, 127, 128, 129, 255, 256, 259]
    for n in lens {
        s := raw_buf[0..n]
        AssertNone(IndexUnit16(s, u16(0xFFFE)))
        AssertNone(IndexUnit16Words(s, u16(0xFFFE)))
        if Target.os != Os.Freestanding {
            AssertNone(IndexUnit16Vec8(s, u16(0xFFFE)))
        }

        if n > 0 {
            for pos in [0, n / 2, n - 1] {
                saved := raw_buf[pos]
                raw_buf[pos] = u16(0xFFFD)
                ro := raw_buf[0..n]
                AssertSomeEq(IndexUnit16(ro, u16(0xFFFD)), pos)
                AssertSomeEq(IndexUnit16Words(ro, u16(0xFFFD)), pos)
                if Target.os != Os.Freestanding {
                    AssertSomeEq(IndexUnit16Vec8(ro, u16(0xFFFD)), pos)
                }
                raw_buf[pos] = saved
            }
            if n > 3 {
                Assert(!IndexUnit16(raw_buf[1..n], raw_buf[n - 1]).IsNone())
            }
        }
    }
}

test "Equal16 across lengths and single-unit differences" {
    var buf_a: [272]u16 = [u16(0); 272]
    var buf_b: [272]u16 = [u16(0); 272]
    for i in 0..272 {
        u := Trunc[u16]((i * 131 + 11) & 0xFFFF)
        buf_a[i] = u
        buf_b[i] = u
    }
    lens := [0, 1, 7, 8, 9, 15, 16, 17, 31, 32, 33, 63, 64, 127, 128, 129, 256, 263]
    for n in lens {
        Assert(Equal16(buf_a[0..n], buf_b[0..n]))
        Assert(Equal16(buf_a[0..n], buf_a[0..n]))
        Assert(Equal16Words(buf_a[0..n], buf_b[0..n]))
        if n > 0 {
            for pos in [0, n / 2, n - 1] {
                saved := buf_b[pos]
                buf_b[pos] = saved ^ u16(1)
                Assert(!Equal16(buf_a[0..n], buf_b[0..n]))
                Assert(!Equal16Words(buf_a[0..n], buf_b[0..n]))
                buf_b[pos] = saved
            }
            Assert(!Equal16(buf_a[0..n], buf_b[0..n - 1]))
        }
    }
}

test "Count16 exact counts and zero/all cases" {
    var buf: [200]u16 = [u16(0); 200]
    for n in [0, 1, 7, 8, 15, 16, 31, 32, 64, 127, 128, 199] {
        var expected := 0
        for i in 0..n {
            val := if i % 5 == 0 || i == n - 1 { u16(0xD801) } else { Trunc[u16](i + 0x0100) }
            buf[i] = val
            if val == u16(0xD801) {
                expected += 1
            }
        }
        s := buf[0..n]
        Assert(Count16(s, u16(0xD801)) == expected)
        Assert(Count16Words(s, u16(0xD801)) == expected)
        Assert(Count16(s, u16(0xDFFF)) == 0)
    }
}

test "PrefilterPair16, IndexSub16, and TwoWay16" {
    pair := [u16(1), u16(2)]
    empty := pair[0..0]
    AssertNone(PrefilterPair16(empty, 2, 0, u16(1), 1, u16(2)))
    AssertNone(PrefilterPair16(&pair, 0, 0, u16(1), 0, u16(1)))
    AssertNone(PrefilterPair16(&pair, 2, -1, u16(1), 1, u16(2)))
    AssertNone(PrefilterPair16(&pair, 2, 0, u16(1), 2, u16(2)))

    var hay: [220]u16 = [u16(0x00AA); 220]
    hay[14] = u16(0x00EE)
    hay[195] = u16(0x00AA)
    hay[196] = u16(0x00BB)
    hay[197] = u16(0x00CC)
    hay[198] = u16(0x00DD)
    hay[199] = u16(0x00EE)
    needle := [u16(0x00AA), u16(0x00BB), u16(0x00CC), u16(0x00DD), u16(0x00EE)]
    miss := [u16(0x00AA), u16(0x00BB), u16(0x9999)]

    hs := hay[0..220]
    AssertSomeEq(PrefilterPair16(hs, 5, 0, u16(0x00AA), 4, u16(0x00EE)), 10)
    AssertSomeEq(IndexSub16(hs, &needle), 195)
    AssertSomeEq(TwoWay16(hs, &needle), 195)
    AssertSomeEq(IndexSub16(hs, empty), 0)
    AssertNone(IndexSub16(hs, &miss))

    var rep_hay: [263]u16 = [u16(0x0041); 263]
    rep_hay[262] = u16(0x0042)
    var rep_sub: [13]u16 = [u16(0x0041); 13]
    rep_sub[12] = u16(0x0042)
    AssertSomeEq(IndexSub16(rep_hay[0..263], rep_sub[0..13]), 250)
    AssertSomeEq(TwoWay16(rep_hay[0..263], rep_sub[0..13]), 250)
}
