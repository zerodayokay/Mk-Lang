// Why: the place primitives and slice views hand out disjoint exclusive
// views the loan rules cannot prove disjoint, so the library must be right.
// What: test blocks for Swap, Replace, Slice.SplitAt, GetPair, Chunks,
// ChunksMut and the float bit casts (f64.Bits, FromBits and f32's).
// How: edges (empty, one element, the last piece shorter, equal and
// out-of-range indices), linear values moved without a copy, and bit casts at
// every class of binary64 and binary32 value, NaN payloads and signed zeros
// included. Helper names start with Tv: every file of std/core is one module.

import std.raw

linear struct TvTok {
    n: int
}

TvClose(t: TvTok): int {
    TvTok(n) := t
    return n
}

test "Swap exchanges two plain places and two linear ones" (sys: &System) {
    var a := 1
    var b := 2
    Swap(mut a, mut b)
    Assert(a == 2 && b == 1)
    var s := TvTok(n: 3)
    var t := TvTok(n: 4)
    Swap(mut s, mut t)
    x := TvClose(s)
    y := TvClose(t)
    Assert(x == 4 && y == 3)
    var xs := [10, 20, 30]
    if (a: pa, b: pb) := xs.GetPair(0, 2) {
        Swap(pa, pb)
    }
    Assert(xs[0] == 30 && xs[2] == 10)
}

test "Replace returns the old value and leaves the new one" (sys: &System) {
    var a := 5
    Assert(Replace(mut a, 6) == 5 && a == 6)
    var t := TvTok(n: 1)
    old := Replace(mut t, TvTok(n: 2))
    x := TvClose(old)
    y := TvClose(t)
    Assert(x == 1 && y == 2)
}

test "SplitAt at every index of a slice, the empty one included" (sys: &System) {
    var xs := [0, 1, 2, 3, 4, 5, 6]
    for i in 0..8 {
        (left, right) := xs.SplitAt(i)
        Assert(left.Len() == i && right.Len() == 7 - i)
        for j in 0..left.Len() {
            Assert(left[j] == j)
        }
        for j in 0..right.Len() {
            Assert(right[j] == i + j)
        }
    }
    var e: [0]int = []
    (left: l, right: r) := e.SplitAt(0)
    Assert(l.Len() == 0 && r.Len() == 0)
}

test "SplitAt halves are written independently" (sys: &System) {
    var xs := [1, 1, 1, 1]
    (left, right) := xs.SplitAt(1)
    left[0] = 7
    right[2] = 9
    Assert(xs[0] == 7 && xs[1] == 1 && xs[3] == 9)
}

test "SplitAt past the end panics [exit 101: Slice.SplitAt: index out of range]" (sys: &System) {
    var xs := [1, 2]
    _ = xs.SplitAt(3)
}

test "SplitAt below 0 panics [exit 101: Slice.SplitAt: index out of range]" (sys: &System) {
    var xs := [1, 2]
    _ = xs.SplitAt(-1)
}

test "GetPair is none on equal and out-of-range indices, never a panic" (sys: &System) {
    var xs := [1, 2, 3]
    Assert(xs.GetPair(1, 1).IsNone())
    Assert(xs.GetPair(-1, 0).IsNone())
    Assert(xs.GetPair(0, 3).IsNone())
    Assert(xs.GetPair(3, 0).IsNone())
    Assert(xs.GetPair(0x7FFFFFFFFFFFFFFF, 0).IsNone())
    Assert(xs.GetPair(-0x7FFFFFFFFFFFFFFF - 1, 1).IsNone())
    var e: [0]int = []
    Assert(e.GetPair(0, 1).IsNone())
    for i in 0..3 {
        for j in 0..3 {
            if i != j {
                p := xs.GetPair(i, j).Must()
                Assert(*p.a == i + 1 && *p.b == j + 1)
            }
        }
    }
}

test "GetPair on a List gives both elements mut" (sys: &System) {
    var xs := List[int].New(sys.arena)
    for i in 0..10 {
        try xs.Push(i)
    }
    p := xs.GetPair(9, 0).Must()
    *p.a += 100
    *p.b += 200
    Assert(xs[9] == 109 && xs[0] == 200)
}

test "GetManyMut3 lends the requested array elements in order" {
    for i in 0..5 {
        for j in 0..5 {
            for k in 0..5 {
                var xs := [0, 1, 2, 3, 4]
                if i == j || j == k || i == k {
                    Assert(xs.GetManyMut3(i, j, k).IsNone())
                    continue
                }
                // The three indices are distinct and within the array.
                p := xs.GetManyMut3(i, j, k).Must()
                *p.a += 10
                *p.b += 20
                *p.c += 30
                for n in 0..5 {
                    delta := if n == i { 10 } else if n == j { 20 } else if n == k { 30 } else { 0 }
                    Assert(xs[n] == n + delta)
                }
            }
        }
    }
}

test "GetManyMut3 rejects any out-of-range index without panicking" {
    var xs := [0, 1, 2, 3, 4]
    for bad in [-1, 5, -0x7FFFFFFFFFFFFFFF - 1, 0x7FFFFFFFFFFFFFFF] {
        Assert(xs.GetManyMut3(bad, 0, 1).IsNone())
        Assert(xs.GetManyMut3(0, bad, 1).IsNone())
        Assert(xs.GetManyMut3(0, 1, bad).IsNone())
    }
    var empty: [0]int = []
    var short := [0, 1]
    Assert(empty.GetManyMut3(0, 1, 2).IsNone())
    Assert(short.GetManyMut3(0, 1, 2).IsNone())
}

TvTripleSlice(): int {
    var xs := [1, 2, 3, 4]
    s := mut xs[1..]
    // All three indices are in the subslice.
    (a, b, c) := s.GetManyMut3(2, 0, 1).Must()
    *a = 7
    *b = 8
    *c = 9
    return xs[0] * 1000 + xs[1] * 100 + xs[2] * 10 + xs[3]
}

const TvTripleAtCompileTime = TvTripleSlice()

test "GetManyMut3 borrows a mutable subslice at compile time and at run time" {
    Assert(TvTripleAtCompileTime == 1897)
    Assert(TvTripleSlice() == TvTripleAtCompileTime)
}

test "GetManyMut3 on a List lends its nested elements" (sys: &System) {
    var xs := List[[2]int].New(sys.arena)
    try {
        xs.Push([1, 2])
        xs.Push([3, 4])
        xs.Push([5, 6])
    }
    // The list holds exactly these three elements.
    p := xs.GetManyMut3(1, 2, 0).Must()
    (*p.a)[0] = 7
    (*p.b)[1] = 8
    (*p.c)[0] = 9
    Assert(xs[0][0] == 9 && xs[0][1] == 2)
    Assert(xs[1][0] == 7 && xs[1][1] == 4)
    Assert(xs[2][0] == 5 && xs[2][1] == 8)
}

test "GetManyMut pointer and mutable reference representations agree" {
    Assert(SizeOf[*u8]() == SizeOf[mut u8]())
    Assert(AlignOf[*u8]() == AlignOf[mut u8]())
    Assert(SizeOf[*[8]u64]() == SizeOf[mut [8]u64]())
    Assert(AlignOf[*[8]u64]() == AlignOf[mut [8]u64]())
}

TvManySlice(): [5]int {
    var xs := [1, 2, 3, 4, 5]
    s := mut xs[1..]
    // The indices cover the subslice in a different order.
    refs := s.GetManyMut([3, 0, 2, 1]).Must()
    for i in 0..4 {
        *refs[i] += (i + 1) * 10
    }
    // Index 0 is valid in xs after the subslice loan ends.
    single := xs.GetManyMut[1]([0]).Must()
    *single[0] = 6
    return xs
}

const TvManyAtCompileTime = TvManySlice()

test "GetManyMut writes a mutable subslice in input order at compile time and at run time" {
    xs := TvManySlice()
    for i in 0..5 {
        want := [6, 22, 43, 34, 15]
        Assert(xs[i] == want[i] && TvManyAtCompileTime[i] == want[i])
    }
}

test "GetManyMut rejects duplicates and out-of-range indices and accepts an empty request" {
    var xs := [0, 1, 2, 3]
    for i in 0..4 {
        for j in i + 1..4 {
            var idx := [0, 1, 2, 3]
            idx[j] = idx[i]
            Assert(xs.GetManyMut(idx).IsNone())
        }
    }
    for bad in [-1, 4, -0x7FFFFFFFFFFFFFFF - 1, 0x7FFFFFFFFFFFFFFF] {
        for i in 0..4 {
            var idx := [0, 1, 2, 3]
            idx[i] = bad
            Assert(xs.GetManyMut(idx).IsNone())
        }
    }
    var empty: [0]int = []
    idx: [0]int = []
    Assert(xs.GetManyMut(idx).IsSome())
    Assert(empty.GetManyMut[0]([]).IsSome())
    Assert(empty.GetManyMut([0]).IsNone())
    var short := [0, 1]
    Assert(short.GetManyMut([0, 2, 1]).IsNone())
}

test "GetManyMut lends nested elements from List and HeapList" (sys: &System) {
    var xs := List[[2]int].New(sys.arena)
    try xs.Push([1, 2])
    try xs.Push([3, 4])
    // Both lists have two initialized elements.
    [x1, x0] := xs.GetManyMut([1, 0]).Must()
    (*x1)[0] = 7
    (*x0)[1] = 8
    Assert(xs[0][1] == 8 && xs[1][0] == 7)

    a := sys.heap.Alloc()
    var ys := HeapList[[2]int].New(a)
    defer ys.Free(a)
    try ys.Push(a, [5, 6])
    try ys.Push(a, [7, 8])
    refs := ys.GetManyMut([1, 0]).Must()
    (*refs[0])[1] = 9
    (*refs[1])[0] = 10
    Assert(ys[0][0] == 10 && ys[1][1] == 9)
}

test "Chunks covers every element once, the last piece shorter" (sys: &System) {
    var xs := List[int].New(sys.arena)
    for len in 0..20 {
        for n in 1..8 {
            var seen := 0
            var pieces := 0
            for c in xs.Chunks(n) {
                Assert(c.Len() >= 1 && c.Len() <= n)
                for j in 0..c.Len() {
                    Assert(c[j] == seen)
                    seen += 1
                }
                pieces += 1
            }
            Assert(seen == len && pieces == (len + n - 1) / n)
        }
        try xs.Push(len)
    }
}

test "ChunksMut hands out every element once, and pieces stay live together" (sys: &System) {
    var xs := List[int].New(sys.arena)
    for _ in 0..23 {
        try xs.Push(0)
    }
    var k := 0
    for c in xs.ChunksMut(5) {
        for j in 0..c.Len() {
            c[j] += k
        }
        k += 1
    }
    for i in 0..23 {
        Assert(xs[i] == i / 5)
    }
    var it := xs.ChunksMut(20)
    a := it.Next().Must()
    b := it.Next().Must()
    Assert(it.Next().IsNone() && a.Len() == 20 && b.Len() == 3)
    a[0] = -1
    b[0] = -2
    Assert(xs[0] == -1 && xs[20] == -2)
}

test "Chunks of 0 panics [exit 101: Slice.Chunks: the piece length must be above 0]" (sys: &System) {
    xs := [1, 2]
    var it := xs.Chunks(0)
    _ = it.Next()
}

test "ChunksMut of -1 panics [exit 101: Slice.ChunksMut: the piece length must be above 0]" (sys: &System) {
    var xs := [1, 2]
    var it := xs.ChunksMut(-1)
    _ = it.Next()
}

// TvF64 are binary64 encodings of every class: zeros of both signs, the
// smallest and largest subnormals, the smallest normal, one, the largest
// finite, infinities, a quiet NaN, a signalling NaN with payload 1, a
// negative NaN with a full payload.
const TvF64: [14]u64 = [
    0x0,
    0x8000000000000000,
    0x1,
    0x000FFFFFFFFFFFFF,
    0x0010000000000000,
    0x3FF0000000000000,
    0x7FEFFFFFFFFFFFFF,
    0x7FF0000000000000,
    0xFFF0000000000000,
    0x7FF8000000000000,
    0x7FF0000000000001,
    0xFFFFFFFFFFFFFFFF,
    0x7FF4000000000000,
    0xBFF0000000000001,
]

const TvF32: [12]u32 = [
    0x0,
    0x80000000,
    0x1,
    0x007FFFFF,
    0x00800000,
    0x3F800000,
    0x7F7FFFFF,
    0x7F800000,
    0xFF800000,
    0x7FC00000,
    0x7F800001,
    0xFFFFFFFF,
]

// TvRoundTrips counts the encodings that come back unchanged; a const, so
// the evaluator computes it.
TvRoundTrips(): int {
    var n := 0
    for b in TvF64 {
        if f64.FromBits(b).Bits() == b {
            n += 1
        }
    }
    for b in TvF32 {
        if f32.FromBits(b).Bits() == b {
            n += 1
        }
    }
    return n
}

const TvEvalRoundTrips = TvRoundTrips()

test "Bits and FromBits round-trip every class, NaN payloads included, at run time and at compile time" (sys: &System) {
    Assert(TvRoundTrips() == 26)
    Assert(TvEvalRoundTrips == 26)
    one := 1.0
    Assert(one.Bits() == 0x3FF0000000000000)
    Assert((-0.0).Bits() == 0x8000000000000000)
    Assert(f64.FromBits(0x4000000000000000) == 2.0)
    h: f32 = 1.5
    Assert(h.Bits() == 0x3FC00000)
    m: f32 = -2.0
    Assert(f32.FromBits(0xC0000000) == m)
    n := f64.FromBits(0x7FF0000000000001)
    Assert(n != n)
}

test "Bits agrees with the raw intrinsic over a walk of the encodings" (sys: &System) {
    var b: u64 = 0x9E3779B97F4A7C15
    for _ in 0..10_000 {
        b = b *% 6364136223846793005 +% 1442695040888963407
        x := f64.FromBits(b)
        Assert(x.Bits() == b && raw.F64Bits(x) == b)
        c := Trunc[u32](b >> 32)
        Assert(f32.FromBits(c).Bits() == c)
    }
}
