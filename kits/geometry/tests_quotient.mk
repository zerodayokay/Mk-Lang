// Why: a quotient that is one unit in the last place off joins no two copies of
// a point.
// What: Quotient at ties, one step beside them, where f64 loses bits and at both
// ends of its range.
// How: fractions whose nearest f64 is known by hand. TestGeometryPoints compares
// random ones with exact fractions.

import std.big
import std.math

// n / d * 2^exp of small numbers.
Near(a: &Arena, n: i64, d: i64, exp: int): OutOfMemory!f64 {
    top := try big.FromI64(a, n)
    below := try big.FromI64(a, d)
    return try Quotient(a, &top, &below, exp)
}

test "Geometry a quotient is the nearest f64" (sys: &System) {
    a := sys.arena
    Assert((try Near(a, 1, 3, 0)) == 1.0 / 3.0)
    Assert((try Near(a, -2, 3, 0)) == -2.0 / 3.0 && (try Near(a, 2, -3, 0)) == -2.0 / 3.0)
    Assert((try Near(a, -7, -2, 0)) == 3.5)
    Assert((try Near(a, 5, 1, 40)) == math.LdExp(5.0, 40))
    Assert((try Near(a, 1, 10, 0)) == 0.1 && (try Near(a, 3, 10, 0)) == 0.3)
}

test "Geometry a quotient halfway between two f64 goes to the even one" (sys: &System) {
    a := sys.arena
    one := i64(1) << 53
    for (n, want) in [
        (n: one + 1, want: one),
        (n: one + 3, want: one + 4),
        (n: -one - 1, want: -one),
        (n: -one - 3, want: -one - 4),
    ] {
        Assert((try Near(a, n, 1, 0)) == Cast[f64](want))
        Assert((try Near(a, 3 * n, 3, 0)) == Cast[f64](want))
    }
    // A third of a unit in a place far below the tie decides it.
    tie := try (try big.FromI64(a, one + 1)).Shl(a, 200)
    more := try (try tie.Mul(a, &try big.FromI64(a, 3))).Add(a, &try big.FromI64(a, 1))
    less := try (try tie.Mul(a, &try big.FromI64(a, 3))).Sub(a, &try big.FromI64(a, 1))
    three := try big.FromI64(a, 3)
    Assert((try Quotient(a, &more, &three, -200)) == Cast[f64](one + 2))
    Assert((try Quotient(a, &less, &three, -200)) == Cast[f64](one))
}

test "Geometry a quotient below the normal range is rounded once" (sys: &System) {
    a := sys.arena
    tiny := f64.FromBits(1)
    Assert((try Near(a, 1, 1, -1074)) == tiny && (try Near(a, 3, 1, -1075)) == f64.FromBits(2))
    // Halves of the least f64 are ties, and anything above one is not.
    Assert((try Near(a, 1, 1, -1075)) == 0.0 && (try Near(a, 5, 9, -1074)) == tiny)
    Assert((try Near(a, 4, 9, -1074)) == 0.0 && (try Near(a, 1, 1, -5000)) == 0.0)
    // With 53 bits first and the end of the range next, this would go up to 2.
    n := (i64(3) << 52) - 1
    Assert((try Near(a, n, 1, -1074 - 53)) == tiny)
    // The largest subnormal and the least normal number.
    edge := (i64(1) << 52) - 1
    Assert((try Near(a, edge, 1, -1074)).Bits() == Cast[u64](edge))
    Assert((try Near(a, 2 * edge + 1, 1, -1075)).Bits() == Cast[u64](edge + 1))
}

test "Geometry a quotient has one zero and an infinity at each end" (sys: &System) {
    a := sys.arena
    for (n, exp) in [(n: 0, exp: 0), (n: 0, exp: 5000), (n: -1, exp: -1075), (n: -1, exp: -9000)] {
        Assert((try Near(a, i64(n), 7, exp)).Bits() == 0)
    }
    most := (i64(1) << 53) - 1
    huge := f64.FromBits(0x7FEF_FFFF_FFFF_FFFF)
    Assert((try Near(a, most, 1, 971)) == huge && (try Near(a, -most, 1, 971)) == -huge)
    // Halfway to the next power of two is a tie, which goes there.
    Assert((try Near(a, 2 * most + 1, 1, 970)) == math.Inf)
    Assert((try Near(a, 6 * most + 2, 3, 970)) == huge)
    Assert((try Near(a, 1, 1, 1024)) == math.Inf && (try Near(a, -1, 1, 1024)) == -math.Inf)
}
