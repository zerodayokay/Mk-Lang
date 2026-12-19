// Why: prices and amounts need checked decimal arithmetic at a known scale.
// What: Decimal, New, Rounding, Rescale, Add, Sub, Mul, Cmp and key operations.
// How: keep the coefficient in an i64. Split the finer operand before
// aligning the scales so cancellation can bring a large product into range.

import std.math

/// A signed coefficient times 10 to the power -scale. The scale is 0 through
/// 18 and survives formatting. Equality, ordering and hashing use the value.
/// Plain, Send and Share. Zero is 0 at scale 0.
export struct Decimal {
    coefficient: i64
    scale: int
}

/// A requested or computed scale falls outside 0 through 18.
export error InvalidScale(scale: int)

/// The coefficient at the required scale does not fit an i64.
export error Overflow

/// Exact rescaling would discard a nonzero digit.
export error Inexact

/// Selects what to do when reducing the scale. Exact rejects any loss,
/// TowardZero drops the extra digits, and the two nearest modes break ties
/// toward an even coefficient or away from zero.
export enum Rounding {
    Exact
    TowardZero
    HalfEven
    HalfAway
}

const MaxScale: int = 18

/// Makes coefficient times 10 to the power -scale. Fails with InvalidScale
/// outside 0 through 18. O(1), allocates nothing.
export New(coefficient: i64, scale: int): InvalidScale!Decimal {
    if scale < 0 || scale > MaxScale {
        fail InvalidScale(scale)
    }
    return Decimal(coefficient, scale)
}

/// The signed integer at this scale. O(1), allocates nothing.
export Decimal.Coefficient(self): i64 {
    return self.coefficient
}

/// The number of fractional places, including trailing zeros. O(1), allocates nothing.
export Decimal.Scale(self): int {
    return self.scale
}

// A difference of valid scales is at most 18, so every factor fits an i64.
Pow10(n: int): i64 {
    var factor: i64 = 1
    for _ in 0..n {
        factor *= 10
    }
    return factor
}

Product(x: i64, y: i64): Overflow!i64 {
    r := math.MulOverflow(x, y)
    if r.overflow {
        fail Overflow
    }
    return r.value
}

/// Returns the value at scale using mode when digits are discarded.
/// Fails with InvalidScale outside 0 through 18, Overflow on growth past
/// i64, or Inexact on loss in Exact mode. O(1), allocates nothing.
export Decimal.Rescale(self, scale: int, mode: Rounding): InvalidScale|Overflow|Inexact!Decimal {
    if scale < 0 || scale > MaxScale {
        fail InvalidScale(scale)
    }
    if scale == self.scale {
        return self
    }
    if scale > self.scale {
        return Decimal(coefficient: try Product(self.coefficient, Pow10(scale - self.scale)), scale)
    }
    factor := Pow10(self.scale - scale)
    var coefficient := self.coefficient / factor
    rem := self.coefficient % factor
    if rem != 0 {
        if mode == Rounding.Exact {
            fail Inexact
        }
        // Only the remainder is negated. Its magnitude is less than 10^18.
        magnitude := if rem < 0 { -rem } else { rem }
        tie_up := mode == Rounding.HalfAway || coefficient % 2 != 0
        if mode != Rounding.TowardZero && (magnitude > factor / 2 || magnitude == factor / 2 && tie_up) {
            coefficient += if rem < 0 { -1 } else { 1 }
        }
    }
    return Decimal(coefficient, scale)
}

/// Adds at the greater scale. Fails with Overflow if the result at that
/// scale does not fit. O(1), allocates nothing.
export Decimal.Add(self, other: Decimal): Overflow!Decimal {
    return try Combine(self, other, false)
}

/// Subtracts other at the greater scale. Fails with Overflow if the result
/// at that scale does not fit. O(1), allocates nothing.
export Decimal.Sub(self, other: Decimal): Overflow!Decimal {
    return try Combine(self, other, true)
}

/// Multiplies exactly at the sum of the scales. Fails with InvalidScale
/// above 18, then Overflow if the coefficient does not fit. O(1), allocates nothing.
export Decimal.Mul(self, other: Decimal): InvalidScale|Overflow!Decimal {
    scale := self.scale + other.scale
    if scale > MaxScale {
        fail InvalidScale(scale)
    }
    return Decimal(coefficient: try Product(self.coefficient, other.coefficient), scale)
}

Sum(x: i64, y: i64, subtract: bool): Overflow!i64 {
    r := if subtract { math.SubOverflow(x, y) } else { math.AddOverflow(x, y) }
    if r.overflow {
        fail Overflow
    }
    return r.value
}

// For different scales, first combine the whole parts in units of the
// coarser operand. Only the finer operand contributes a remainder.
Combine(x: Decimal, y: Decimal, subtract: bool): Overflow!Decimal {
    if x.scale == y.scale {
        return Decimal(coefficient: try Sum(x.coefficient, y.coefficient, subtract), scale: x.scale)
    }
    if x.scale > y.scale {
        factor := Pow10(x.scale - y.scale)
        whole := try Sum(x.coefficient / factor, y.coefficient, subtract)
        return try Join(whole, x.coefficient % factor, factor, x.scale)
    }
    factor := Pow10(y.scale - x.scale)
    whole := try Sum(x.coefficient, y.coefficient / factor, subtract)
    rem := y.coefficient % factor
    return try Join(whole, if subtract { -rem } else { rem }, factor, y.scale)
}

// Make whole and the remainder agree in sign before multiplying. Then
// overflow of the product proves overflow of the final coefficient too.
Join(whole: i64, rem: i64, factor: i64, scale: int): Overflow!Decimal {
    var q := whole
    var r := rem
    if q > 0 && r < 0 {
        q -= 1
        r += factor
    } else if q < 0 && r > 0 {
        q += 1
        r -= factor
    }
    coefficient := try Sum(try Product(q, factor), r, false)
    return Decimal(coefficient, scale)
}

// Compare x / factor to y without scaling y up. A truncated quotient
// equal to y leaves just the sign of the remainder to decide the order.
CompareParts(x: i64, factor: i64, y: i64): int {
    whole := x / factor
    if whole != y {
        return if whole < y { -1 } else { 1 }
    }
    rem := x % factor
    return if rem < 0 { -1 } else if rem > 0 { 1 } else { 0 }
}

/// Returns -1, 0 or 1 for less, equal or greater by value, even when
/// aligning the scales would overflow. O(1), allocates nothing.
export Decimal.Cmp(self, other: Decimal): int {
    if self.scale < other.scale {
        return -CompareParts(other.coefficient, Pow10(other.scale - self.scale), self.coefficient)
    }
    return CompareParts(self.coefficient, Pow10(self.scale - other.scale), other.coefficient)
}

/// Tests numeric equality across scales. O(1), allocates nothing.
impl Eq for Decimal {
    Eq(&self, other: &Decimal): bool {
        return self.Cmp(*other) == 0
    }
}

/// Orders by numeric value. O(1), allocates nothing.
impl Ord for Decimal {
    Less(&self, other: &Decimal): bool {
        return self.Cmp(*other) < 0
    }
}

/// Hashes the coefficient and scale after removing fractional trailing
/// zeros, so equal values hash alike. O(1), allocates nothing.
impl Hash for Decimal {
    Hash(&self, h: mut Hasher) {
        var n := self.coefficient
        var scale := self.scale
        for scale > 0 && n % 10 == 0 {
            n /= 10
            scale -= 1
        }
        h.U64(Trunc[u64](n))
        h.U64(Trunc[u64](scale))
    }
}
