// Why: when a determinant is close to zero, only its exact value has a
// trustworthy sign.
// What: ExactLine, ExactPlane and ExactCircle, the determinants behind the
// predicates over unrounded coordinates.
// How: a finite f64 is an integer of 53 bits times a power of two. Leibniz'
// formula sums the products of such integers in one fixed-point number that
// spans every exponent a product can have, so nothing is rounded, overflows or
// underflows. Double-double kernels cannot do that, because their products are
// exact in a part of the range only.

import std.math

// The value is bits * 2^exp in a unit common to all coordinates of a call,
// negated if negative.
struct Exact {
    bits: u64
    exp: int
    negative: bool
}

const FractionBits: int = 52

// A finite x in the unit 2^-1074.
Unpack(x: f64): Exact {
    raw := x.Bits()
    biased := Cast[int](raw >> FractionBits & 0x7FF)
    fraction := raw & 0x000F_FFFF_FFFF_FFFF
    negative := raw >> 63 != 0
    if biased == 0 {
        return Exact(bits: fraction, exp: 0, negative)
    }
    return Exact(bits: fraction | 1 << FractionBits, exp: biased - 1, negative)
}

// A product of two or four coordinates, (hi * 2^64 + lo) * 2^exp.
struct Term {
    hi: u64
    lo: u64
    exp: int
    negative: bool
}

const One: Term = Term(hi: 0, lo: 1, exp: 0, negative: false)

Term.IsZero(self): bool {
    return self.lo == 0 && self.hi == 0
}

Exact.Times(self, o: Exact): Term {
    p := math.MulWide(self.bits, o.bits)
    return Term(hi: p.hi, lo: p.lo, exp: self.exp + o.exp, negative: self.negative != o.negative)
}

// An exact sum. Lane i counts 2^(32 * i). A term adds digits of 32 bits to a
// few lanes and leaves the carries there, for which a lane has room 2^31 times.
// All lanes outside low..high are zero.
struct Total {
    lanes: [Lanes]i64
    low: int
    high: int
}

const LaneBits: int = 32
const LaneMask: u64 = 0xFFFF_FFFF

// A term of up to 256 bits, moved by up to 31, reaches this many lanes.
const TermLanes: int = 9

// Room for four factors with the largest exponent, 2045.
const Lanes: int = 4 * 2045 / LaneBits + TermLanes

Total.New(): Total {
    return Total(lanes: [0; Lanes], low: Lanes, high: 0)
}

Total.Digits(mut self, bits: u64, at: int, negative: bool) {
    first := at / LaneBits
    shift := at % LaneBits
    low := (bits & LaneMask) << shift
    high := (bits >> LaneBits << shift) + (low >> LaneBits)
    digits := [low & LaneMask, high & LaneMask, high >> LaneBits]
    for i in 0..3 {
        digit := Cast[i64](digits[i])
        self.lanes[first + i] += if negative { -digit } else { digit }
    }
}

// Adds a * b, or subtracts it if odd.
Total.Add(mut self, a: Term, b: Term, odd: bool) {
    // The exponent of a zero says nothing and would only widen the range.
    if a.IsZero() || b.IsZero() {
        return
    }
    negative := (a.negative != b.negative) != odd
    at := a.exp + b.exp
    low := at / LaneBits
    self.low = if low < self.low { low } else { self.low }
    self.high = if low + TermLanes > self.high { low + TermLanes } else { self.high }
    for i, x in [a.lo, a.hi] {
        for j, y in [b.lo, b.hi] {
            // Round coordinates and small factors leave the upper halves empty.
            if x == 0 || y == 0 {
                continue
            }
            p := math.MulWide(x, y)
            self.Digits(p.lo, at + 64 * (i + j), negative)
            self.Digits(p.hi, at + 64 * (i + j) + 64, negative)
        }
    }
}

// Carrying upward leaves digits of at least zero, so the last carry alone
// tells a negative sum.
Total.Sign(&self): Sign {
    var carry: i64 = 0
    var rest: i64 = 0
    for i in self.low..self.high {
        sum := self.lanes[i] + carry
        rest |= sum & 0xFFFF_FFFF
        carry = sum >> LaneBits
    }
    if carry < 0 {
        return Sign.Negative
    }
    return if carry > 0 || rest != 0 { Sign.Positive } else { Sign.Zero }
}

// The determinant of the rows (x, y, 1).
ExactLine(a: Vec2, b: Vec2, c: Vec2): ?Sign {
    if !(a.IsFinite() && b.IsFinite() && c.IsFinite()) {
        return none
    }
    x := [Unpack(a.x), Unpack(b.x), Unpack(c.x)]
    y := [Unpack(a.y), Unpack(b.y), Unpack(c.y)]
    var total := Total.New()
    for i in 0..3 {
        j := (i + 1) % 3
        total.Add(x[i].Times(y[j]), One, false)
        total.Add(y[i].Times(x[j]), One, true)
    }
    return some(total.Sign())
}

ExactPlane(a: Vec3, b: Vec3, c: Vec3, d: Vec3): ?Sign {
    if !(a.IsFinite() && b.IsFinite() && c.IsFinite() && d.IsFinite()) {
        return none
    }
    // The determinant of the rows (x, y, z, 1) is that of (b - a, c - a, d - a)
    // negated, which exchanging two columns undoes.
    x := [Unpack(a.x), Unpack(b.x), Unpack(c.x), Unpack(d.x)]
    y := [Unpack(a.y), Unpack(b.y), Unpack(c.y), Unpack(d.y)]
    z := [Unpack(a.z), Unpack(b.z), Unpack(c.z), Unpack(d.z)]
    var total := Total.New()
    for p in Orders {
        third := y[p.third]
        term := Term(hi: 0, lo: third.bits, exp: third.exp, negative: third.negative)
        total.Add(x[p.first].Times(z[p.second]), term, p.odd)
    }
    return some(total.Sign())
}

ExactCircle(a: Vec2, b: Vec2, c: Vec2, d: Vec2): ?Sign {
    if !(a.IsFinite() && b.IsFinite() && c.IsFinite() && d.IsFinite()) {
        return none
    }
    x := [Unpack(a.x), Unpack(b.x), Unpack(c.x), Unpack(d.x)]
    y := [Unpack(a.y), Unpack(b.y), Unpack(c.y), Unpack(d.y)]
    var total := Total.New()
    for p in Orders {
        pair := x[p.first].Times(y[p.second])
        total.Add(pair, x[p.third].Times(x[p.third]), p.odd)
        total.Add(pair, y[p.third].Times(y[p.third]), p.odd)
    }
    return some(total.Sign())
}

// The rows that a product of Leibniz' formula takes its factors from. The row
// left over gives the 1.
struct Order {
    first: int
    second: int
    third: int
    odd: bool
}

const Orders: [24]Order = AllOrders()

AllOrders(): [24]Order {
    var out := [Order(first: 0, second: 0, third: 0, odd: false); 24]
    var n := 0
    for i in 0..4 {
        for j in 0..4 {
            for k in 0..4 {
                if i == j || i == k || j == k {
                    continue
                }
                last := 6 - i - j - k
                row := [i, j, k, last]
                var inversions := 0
                for low in 0..3 {
                    for high in low + 1..4 {
                        inversions += if row[low] > row[high] { 1 } else { 0 }
                    }
                }
                out[n] = Order(first: i, second: j, third: k, odd: inversions % 2 == 1)
                n += 1
            }
        }
    }
    return out
}
