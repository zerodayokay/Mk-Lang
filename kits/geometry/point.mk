// Why: where an edge meets a plane is no f64 in general, and two rounded copies
// of one such place differ, which opens a crack.
// What: Point, a place in space as a fraction of whole numbers, and its order
// along an axis.
// How: three numerators and one denominator above zero with one power of two as
// their unit, all taken from f64 coordinates without rounding. The nearest f64
// place is kept beside them. Rounding keeps the order, so it decides wherever
// two rounded coordinates differ.

import std.big
import std.math

/// An exact place in space. Its coordinates are fractions with one denominator,
/// so a place where lines and planes meet has no error at all. Only the calls
/// of this package make one. It is a view of words in the arena that it was
/// made in.
export plain view struct Point {
    // The magnitudes of x, y, z and w in turn, each without a zero top word. A
    // coordinate is x / w * 2^exp. They have no factor of two in common, and w
    // is above zero.
    words: []u64
    ends: [4]int
    negative: [3]bool
    exp: int
    near: Vec3
}

// The place of w among the numbers of a Point.
const Below: int = 3

/// The exact place of `p`, or none when a coordinate is not finite. O(1) words
/// unless the coordinates differ in size by hundreds of powers of two. The
/// result is in `a`, and scratch memory there is given back.
export Point.At(a: &Arena, p: Vec3): OutOfMemory!?Point from a {
    if !p.IsFinite() {
        return none
    }
    var scratch := try a.Sub()
    defer scratch.Free()
    parts := [Unpack(p.x), Unpack(p.y), Unpack(p.z)]
    // The lowest exponent of a coordinate that is not zero.
    var low: ?int = none
    for part in parts {
        if part.bits != 0 {
            low = some(math.Min(low else { part.exp }, part.exp))
        }
    }
    exp := low else { 0 }
    x := try parts[0].Whole(&scratch, exp)
    y := try parts[1].Whole(&scratch, exp)
    z := try parts[2].Whole(&scratch, exp)
    one := try big.FromI64(&scratch, 1)
    // Adding zero turns a negative zero into the positive one.
    near := p.Add(Splat(0.0))
    return some(try KeepPoint(a, [&x, &y, &z, &one], exp + LeastExp, near))
}

// The number in units of 2^exp, which is at most the unit of a nonzero one.
Exact.Whole(self, a: &Arena, exp: int): OutOfMemory!big.Int from a {
    if self.bits == 0 {
        return try big.FromI64(a, 0)
    }
    size := try big.FromI64(a, Cast[i64](self.bits))
    whole := try size.Shl(a, self.exp - exp)
    return if self.negative { try whole.Neg(a) } else { whole }
}

/// The f64 place nearest to the point: each coordinate rounded to the nearest,
/// ties to even, with positive zeros. Equal points give equal bits, whichever way
/// they were made. A coordinate beyond the range of f64 is infinite. O(1),
/// allocates nothing.
export nosuspend noalloc Point.Near(&self): Vec3 {
    return self.near
}

// The numerator of a coordinate, or the denominator.
Point.Part(&self, i: int): big.Int from self.words {
    begin := if i == 0 { 0 } else { self.ends[i - 1] }
    return big.FromWords(self.words[begin..self.ends[i]], i < Below && self.negative[i])
}

// Rounds x / w, y / w and z / w and keeps all four in `a`. w is not zero.
RoundPoint(
    a: &Arena,
    scratch: &Arena,
    parts: [4]&big.Int,
    exp: int,
): OutOfMemory!Point from a {
    near := V3(
        try Quotient(scratch, parts[0], parts[Below], exp),
        try Quotient(scratch, parts[1], parts[Below], exp),
        try Quotient(scratch, parts[2], parts[Below], exp),
    )
    return try KeepPoint(a, parts, exp, near)
}

KeepPoint(
    a: &Arena,
    parts: [4]&big.Int,
    exp: int,
    near: Vec3,
): OutOfMemory!Point from a {
    kept := try KeepWhole(a, parts)
    is_flipped := parts[Below].Sign() < 0
    var negative: [3]bool = [false; 3]
    for i in 0..3 {
        sign := parts[i].Sign()
        negative[i] = sign != 0 && (sign < 0) != is_flipped
    }
    return Point(words: kept.words, ends: kept.ends, negative, exp, near)
}

// Magnitudes behind each other. A power of two that divided them all is gone,
// which changes no ratio between them.
plain view struct Kept {
    words: []u64
    ends: [4]int
}

KeepWhole(a: &Arena, parts: [4]&big.Int): OutOfMemory!Kept from a {
    // The powers of two in all of them.
    var least: ?int = none
    var count := 0
    for part in parts {
        count += part.Words().Len()
        if zeros := TrailingZeros(part) {
            least = some(math.Min(least else { zeros }, zeros))
        }
    }
    shift := least else { 0 }
    [skip, bits] := [shift / 64, shift % 64]
    out := try a.Slice[u64](count)
    var ends: [4]int = [0; 4]
    var next := 0
    for i in 0..4 {
        words := parts[i].Words()
        for k in skip..words.Len() {
            above := if k + 1 < words.Len() && bits > 0 { words[k + 1] << (64 - bits) } else { 0 }
            word := words[k] >> bits | above
            if word != 0 || k + 1 < words.Len() {
                out[next] = word
                next += 1
            }
        }
        ends[i] = next
    }
    return Kept(words: out[..next], ends)
}

// How often two divides a number, or none for zero.
TrailingZeros(n: &big.Int): ?int {
    for i, word in n.Words() {
        if word != 0 {
            return some(64 * i + math.TrailingZeros64(word))
        }
    }
    return none
}

/// Whether this point lies further along an axis than `o`: Positive if so,
/// Negative if `o` does and Zero when their coordinates are equal. O(1) where
/// the nearest f64 differ, else two products. Scratch memory in `a` is given
/// back.
export Point.Compare(&self, a: &Arena, o: &Point, axis: Axis): OutOfMemory!Sign {
    [x, y] := [axis.Along(self.near), axis.Along(o.near)]
    if x != y {
        return if x > y { Sign.Positive } else { Sign.Negative }
    }
    return try CompareExact(a, self, o, axis.Index())
}

// The same without the estimate.
CompareExact(a: &Arena, p: &Point, q: &Point, axis: int): OutOfMemory!Sign {
    var scratch := try a.Sub()
    defer scratch.Free()
    unit := math.Min(p.exp, q.exp)
    x := try (try p.Part(axis).Mul(&scratch, &q.Part(Below))).Shl(&scratch, p.exp - unit)
    y := try (try q.Part(axis).Mul(&scratch, &p.Part(Below))).Shl(&scratch, q.exp - unit)
    return SignOf(x.Cmp(&y))
}

/// Whether both are one place, however each was made. O(1) where the nearest f64
/// differ. Scratch memory in `a` is given back.
export Point.IsAt(&self, a: &Arena, o: &Point): OutOfMemory!bool {
    [p, q] := [self.near, o.near]
    if p.x != q.x || p.y != q.y || p.z != q.z {
        return false
    }
    for axis in 0..3 {
        if (try CompareExact(a, self, o, axis)) != Sign.Zero {
            return false
        }
    }
    return true
}

SignOf(n: int): Sign {
    return if n > 0 { Sign.Positive } else if n < 0 { Sign.Negative } else { Sign.Zero }
}
