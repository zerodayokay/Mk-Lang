// Why: a JSON number is text of any precision, and a reader asks for it as
// one machine type: an integer must be read exactly or refused, and an f32
// must be the text's nearest f32, not the rounding of its nearest f64.
//
// What: ScanInt, which reads a number's sign and integer magnitude in the
// pass that checks its grammar, and NearestF32, the text's correctly
// rounded f32 (DomValue.F32, Decoder.ReadF32).
//
// How: ScanInt checks the number with ScanNumber (parse.mk) and accumulates
// the digits of a number with no fraction and no exponent into a u64,
// noting overflow; the caller range-checks the magnitude. NearestF32 is
// Go's strconv.ParseFloat(t, 32): d := ParseFloat(t) is the correctly
// rounded f64. Rounding d to f32 is then also correct, except when d is
// exactly the midpoint m of two adjacent f32 values while t is not: an f32
// midpoint has 25 significant bits, so it is an f64, and one strictly
// between t and d would be nearer t than d is. Only then does NearestF32
// decide by an exact comparison of t's decimal digits with m's (MidCmp:
// m's exact decimal, at most 131 digits, built by doubling or by
// multiplying by 5 in a stack buffer, against t's digit stream), as the
// round-to-odd argument of Boldo and Melquiond says a wider correctly
// rounded result needs. That case costs O(len(t) + 131 * 176) steps; every
// other number costs one ParseFloat and one compare. The largest midpoint,
// 2^128 - 2^103, rounds to an infinity, so a t at or above it is none and
// one below it is f32's largest value.

// U64MaxDiv10 and U64MaxLastDigit split 2^64 - 1 for the overflow test of
// one more decimal digit: n * 10 + d fits while n < U64MaxDiv10, or n is
// it and d <= U64MaxLastDigit.
const U64MaxDiv10: u64 = 1844674407370955161
const U64MaxLastDigit: u64 = 5

// I64MinMagnitude is the magnitude of the least i64, 2^63.
const I64MinMagnitude: u64 = 9223372036854775808

// F32OverflowMid is the midpoint between f32's largest value and 2^128,
// 2^128 - 2^103: a number at or above it rounds to an infinity.
const F32OverflowMid: f64 = 3.4028235677973366e38

// F32Largest is f32's largest finite value, 2^128 - 2^104.
const F32Largest: f64 = 3.4028234663852886e38

// MidHi and MidLo bound the 26-bit significand MidCmp scales a midpoint
// into: 2^26 and 2^25.
const MidHi: f64 = 67108864.0
const MidLo: f64 = 33554432.0

// MidDigits holds a midpoint's exact decimal digits: at most 131 for an
// f32 midpoint, with room to spare.
const MidDigits = 160

// ExpCap stops a long exponent from overflowing int; any exponent past it
// already puts the number far outside f32's range.
const ExpCap = 100000000

// IntScan is what ScanInt read of a number: where it ends, whether it is
// negative, and its magnitude when fits holds (no fraction, no exponent,
// at most 2^64 - 1).
struct IntScan {
    end: int
    neg: bool
    mag: u64
    fits: bool
}

// ScanInt checks the number at b[i0] (RFC 8259 section 6) and reads it as
// an integer. Syntax as ScanNumber's; a number that is not an integer or
// whose magnitude passes 2^64 - 1 has fits false.
ScanInt(b: []u8, i0: int): Syntax!IntScan {
    end := try ScanNumber(b, i0)
    neg := b[i0] == 0x2D
    var i := if neg { i0 +% 1 } else { i0 }
    var mag: u64 = 0
    var fits := true
    for i < end {
        c := b[i]
        if (c -% 0x30) >= 10 {
            // A fraction or an exponent.
            fits = false
            break
        }
        d := u64(c - 0x30)
        if mag > U64MaxDiv10 || (mag == U64MaxDiv10 && d > U64MaxLastDigit) {
            fits = false
            break
        }
        mag = mag * 10 + d
        i = i +% 1
    }
    return IntScan(end: end, neg: neg, mag: mag, fits: fits)
}

// SignedOf is the i64 of a scan that fits, or none past i64's range.
SignedOf(s: &IntScan): ?i64 {
    if s.neg {
        if s.mag > I64MinMagnitude {
            return none
        }
        if s.mag == I64MinMagnitude {
            return some(Cast[i64](0) - Cast[i64](I64MinMagnitude - 1) - 1)
        }
        return some(-Cast[i64](s.mag))
    }
    if s.mag >= I64MinMagnitude {
        return none
    }
    return some(Cast[i64](s.mag))
}

// NearestF32 is the f32 nearest to the number t, ties to even, or none past
// f32's range, as Go's strconv.ParseFloat(t, 32). The text is a JSON number
// (or a Number made by hand, which ParseFloat may refuse: none).
NearestF32(t: str): ?f32 {
    d := t.ParseFloat() else {
        return none
    }
    neg := d < 0.0
    ad := if neg { -d } else { d }
    var r: f32 = 0.0
    if ad > F32OverflowMid {
        return none
    }
    if ad == F32OverflowMid {
        if MidCmp(t, ad) >= 0 {
            return none
        }
        r = Cast[f32](F32Largest)
    } else {
        r = Cast[f32](ad)
        back := Cast[f64](r)
        if back != ad {
            other := 2.0 * ad - back
            if other < F32OverflowMid && Cast[f64](Cast[f32](other)) == other && (back + other) * 0.5 == ad {
                k := MidCmp(t, ad)
                if k != 0 {
                    pick := if (k > 0) == (other > back) { other } else { back }
                    r = Cast[f32](pick)
                }
            }
        }
    }
    return some(if neg { -r } else { r })
}

// MidCmp compares the magnitude of the decimal number t with the f64 m (an
// f32 midpoint): -1, 0 or 1 as t is below, at or above it.
MidCmp(t: str, m: f64): int {
    var x := m
    var e := 0
    for x >= MidHi {
        x = x * 0.5
        e += 1
    }
    for x < MidLo {
        x = x * 2.0
        e -= 1
    }
    var dg: [MidDigits]u8 = [0; MidDigits]
    var nd := 0
    var v := Cast[u64](x)
    for v > 0 {
        dg[nd] = Trunc[u8](v % 10)
        v = v / 10
        nd += 1
    }
    var steps := e
    var mul: u64 = 2
    if e < 0 {
        steps = -e
        mul = 5
    }
    for _ in 0..steps {
        var carry: u64 = 0
        for i in 0..nd {
            p := u64(dg[i]) * mul + carry
            dg[i] = Trunc[u8](p % 10)
            carry = p / 10
        }
        for carry > 0 {
            dg[nd] = Trunc[u8](carry % 10)
            carry = carry / 10
            nd += 1
        }
    }
    mdp := if e < 0 { nd + e } else { nd }
    var lo := 0
    for dg[lo] == 0 {
        lo += 1
    }
    b := t.AsBytes()
    n := b.Len()
    var i := 0
    if i < n && (b[i] == 0x2D || b[i] == 0x2B) {
        i += 1
    }
    var j := i
    for j < n && (b[j] | 0x20) != 0x65 {
        j += 1
    }
    var ex := 0
    if j < n {
        var q := j + 1
        var eneg := false
        if q < n && (b[q] == 0x2D || b[q] == 0x2B) {
            eneg = b[q] == 0x2D
            q += 1
        }
        for q < n {
            if ex < ExpCap {
                ex = ex * 10 + Cast[int](b[q] - 0x30)
            }
            q += 1
        }
        if eneg {
            ex = -ex
        }
    }
    var xdp := 0
    var seen := false
    var dot := false
    var first := j
    for p in i..j {
        ch := b[p]
        if ch == 0x2E {
            dot = true
            continue
        }
        if !seen {
            if ch == 0x30 {
                if dot {
                    xdp -= 1
                }
                continue
            }
            seen = true
            first = p
        }
        if !dot {
            xdp += 1
        }
    }
    if !seen {
        return -1
    }
    xdp += ex
    if xdp != mdp {
        return if xdp > mdp { 1 } else { -1 }
    }
    var at := nd - 1
    for p in first..j {
        ch := b[p]
        if ch == 0x2E {
            continue
        }
        dx := ch - 0x30
        if at < lo {
            if dx != 0 {
                return 1
            }
            continue
        }
        if dx != dg[at] {
            return if dx > dg[at] { 1 } else { -1 }
        }
        at -= 1
    }
    if at >= lo {
        return -1
    }
    return 0
}
