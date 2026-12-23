// Why: a point of intersection is a fraction of whole numbers, and rounding its
// parts before dividing them gives a coordinate that is not the nearest one.
// What: Quotient, the f64 nearest to such a fraction times a power of two.
// How: divide to 63 or 64 bits, cut these where the last place of the result is
// and round once. Below the normal range that place is 2^-1074 for every
// result, so nothing is rounded twice there either.

import std.big
import std.math

// The least exponent of a bit of an f64, and that of the largest power of two.
const LeastExp: int = -1074
const MostExp: int = 1023

// Bits of an integer quotient. It has one less when the leading bits of the
// divisor exceed those of the dividend.
const QuotientBits: int = 64

/// n / d * 2^exp rounded to the nearest f64, ties to even. An infinity beyond
/// the range of f64. A result that is zero or rounds to zero is positive zero,
/// so that equal results have equal bits. Panics when d is zero. Fails with
/// OutOfMemory when `a` cannot give the scratch words, which it has back on
/// return. O(n) for the quotient of n words, and one division by d.
export Quotient(
    a: &Arena,
    n: &big.Int,
    d: &big.Int,
    exp: int,
): OutOfMemory!f64 {
    if d.Sign() == 0 {
        Panic("geometry.Quotient: division by zero")
    }
    if n.Sign() == 0 {
        return 0.0
    }
    var scratch := try a.Sub()
    defer scratch.Free()
    // |n| / |d| * 2^shift lies between 2^62 and 2^64.
    shift := QuotientBits - 1 - (n.BitLen() - d.BitLen())
    long := try n.Shl(&scratch, math.Max(shift, 0))
    wide := try d.Shl(&scratch, math.Max(-shift, 0))
    (q, r) := try long.DivMod(&scratch, &wide)
    size := RoundScaled(q.Words()[0], r.Sign() != 0, exp - shift)
    is_negative := n.Sign() != d.Sign() && size > 0.0
    return if is_negative { -size } else { size }
}

// (bits + rest) * 2^exp rounded once, where the rest lies between 0 and 1 and is
// above 0 if `has_rest`. The top bit or the one below it is set.
RoundScaled(bits: u64, has_rest: bool, exp: int): f64 {
    length := QuotientBits - math.LeadingZeros64(bits)
    top := exp + length - 1
    if top > MostExp {
        return math.Inf
    }
    // The exponent of the last place of the result.
    last := math.Max(top - FractionBits, LeastExp)
    drop := last - exp
    if drop > QuotientBits {
        return 0.0 // less than half of the last place
    }
    kept := if drop == QuotientBits { 0 } else { bits >> drop }
    lost := if drop == QuotientBits { bits } else { bits - (kept << drop) }
    half := u64(1) << (drop - 1)
    is_up := lost > half || lost == half && (has_rest || kept & 1 == 1)
    // At most 2^53, so the cast is exact and the scaling is too, or overflows.
    return math.LdExp(Cast[f64](if is_up { kept + 1 } else { kept }), last)
}
