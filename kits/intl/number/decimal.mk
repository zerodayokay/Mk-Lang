// Why: ECMA-402 NumberFormat v3 requires exact decimal rounding across all 9
// IEEE/UTS-35 rounding modes, rounding increments (1,2,5,10..5000), significant
// vs. fraction digit rules with roundingPriority (auto, morePrecision,
// lessPrecision), and trailingZeroDisplay without floating-point double rounding.
//
// What: DecKind, RoundingMode, RoundingPriority, TrailingZeroDisplay, DecVal
// (FromI64, FromU64, FromF64, FromStr, ParseExact, ScalePow10, RoundFrac,
// RoundSig, ApplyRounding, IsZero, RawDecimalStr).
//
// How: represents finite numbers as exact decimal digit arrays (obtained from
// std.math.ExactDigits for f64 so zero double-rounding occurs), implements all
// 9 tie-breaking rules and rounding increments cleanly in pure Mk.

import std.math

/// Kind of numeric value represented by `DecVal`.
export enum DecKind {
    Finite
    NaN
    Infinity
}

/// ECMA-402 v3 rounding modes.
export enum RoundingMode {
    Ceil
    Floor
    Expand
    Trunc
    HalfCeil
    HalfFloor
    HalfExpand
    HalfTrunc
    HalfEven
}

/// ECMA-402 v3 `roundingPriority` when both fraction and significant bounds apply.
export enum RoundingPriority {
    Auto
    MorePrecision
    LessPrecision
}

/// ECMA-402 v3 `trailingZeroDisplay`.
export enum TrailingZeroDisplay {
    Auto
    StripIfInteger
}

/// The complete input must be a signed or unsigned ASCII decimal, optionally
/// with a decimal point and a base-ten exponent.
export error InvalidDecimal

/// A finite decimal cannot be represented exactly at this precision or scale.
export error DecimalRange

/// Display value with a decimal point after `dec_pos` digits. For a finite
/// nonzero value, `digits[0..len]` holds up to 800 numeric digits (0 through 9)
/// starting at the first significant digit. Zero has length zero. Leave
/// unused bytes zero in literals. Use `ParseExact` to require lossless input.
///
/// When `FromStr` sees a nonzero tail beyond 800 digits, it retains 799 digits
/// plus rounding information in the unused last byte. All rounding modes are
/// then exact through 799 significant digits. Keeping more truncates the tail.
export struct DecVal {
    export kind: DecKind
    export neg: bool
    export digits: [800]u8
    export len: int
    export dec_pos: int
    /// Number of visible fraction digits after rounding (including trailing zeros).
    export frac_digits: int
}

const Capacity: int = 800

// A marked last byte records the first omitted digit and a nonzero tail
// beyond it. No ordinary numeric digit can be confused with this tag.
const TailTag: u8 = 240

// Bound the expanded exponent by the larger of 10,000 and twice the number
// of mantissa digits. Large inputs can shift a few places in either direction
// while formatting a short string still has a fixed cost limit.
const MaxDecExp: int = 10_000

/// Saturation point of the written exponent while parsing, far below `int`
/// overflow and far above any input length.
const ExpSaturation: int = 1_000_000_000_000_000

/// Constructs an exact `DecVal` from a signed 64-bit integer.
export DecVal.FromI64(n: i64): DecVal {
    mag := if n < 0 { u64(0) -% Trunc[u64](n) } else { Trunc[u64](n) }
    var d := DecVal.FromU64(mag)
    d.neg = n < 0
    return d
}

/// Constructs an exact `DecVal` from an unsigned 64-bit integer.
export DecVal.FromU64(n: u64): DecVal {
    var d := Zero[DecVal]()
    if n == 0 {
        return d
    }
    var mag := n
    var rev: [24]u8 = [0; 24]
    var k := 0
    for mag > 0 {
        rev[k] = Trunc[u8](mag % 10)
        mag = mag / 10
        k += 1
    }
    for i in 0..k {
        d.digits[i] = rev[k - 1 - i]
    }
    d.len = k
    d.dec_pos = k
    d.TrimTrailing()
    return d
}

/// Constructs an exact unrounded `DecVal` from an IEEE-754 `f64` via `std.math.ExactDigits`.
export DecVal.FromF64(x: f64): DecVal {
    bits := x.Bits()
    neg := (bits >> 63) != 0
    exp_bits := (bits >> 52) & 0x7FF
    mant := bits & 0xFFFFFFFFFFFFF
    if exp_bits == 0x7FF {
        if mant != 0 {
            return DecVal(kind: DecKind.NaN, ..zero)
        }
        return DecVal(kind: DecKind.Infinity, neg, ..zero)
    }
    if exp_bits == 0 && mant == 0 {
        return DecVal(neg, ..zero)
    }
    ed := math.ExactDigits(x, 768, math.DigitMode.Significant)
    var d := DecVal(neg, len: ed.len, dec_pos: ed.exp + 1, ..zero)
    for i in 0..ed.len {
        d.digits[i] = ed.digits[i] - b'0'
    }
    d.TrimTrailing()
    return d
}

/// Reads a display value, accepting the historical decimal prefix and special
/// values. Beyond the expansion limit this returns signed infinity or zero.
/// This operation does not apply JavaScript's conversion through RoundMVResult.
export DecVal.FromStr(s: str): DecVal {
    return ReadDecimal(s).value
}

/// Parses an entire finite decimal without rounding. A sign, a decimal point
/// and an exponent are optional. At least one mantissa digit and, after e or E,
/// at least one exponent digit are required. Whitespace is invalid.
export DecVal.ParseExact(s: str): InvalidDecimal|DecimalRange!DecVal {
    r := ReadDecimal(s)
    if !r.valid {
        fail InvalidDecimal
    }
    if !r.exact {
        fail DecimalRange
    }
    return r.value
}

ReadDecimal(s: str): (value: DecVal, valid: bool, exact: bool) {
    b := s.AsBytes()
    n := b.Len()
    var i := 0
    for i < n && (b[i] == b' ' || b[i] == b'\t') {
        i += 1
    }
    var syntax := i == 0
    var neg := false
    if i < n && b[i] == b'-' {
        neg = true
        i += 1
    } else if i < n && b[i] == b'+' {
        i += 1
    }
    if i < n && (b[i] == b'N' || b[i] == b'n') {
        return (value: DecVal(kind: DecKind.NaN, ..zero), valid: false, exact: false)
    }
    if i < n && (b[i] == b'I' || b[i] == b'i') {
        return (value: DecVal(kind: DecKind.Infinity, neg, ..zero), valid: false, exact: false)
    }
    var d := DecVal(neg, ..zero)
    var seen_dot := false
    var dp := 0
    var leading := true
    var sticky := false
    var count := 0
    for i < n {
        c := b[i]
        if c == b'.' && !seen_dot {
            seen_dot = true
            i += 1
            continue
        }
        if c == b'e' || c == b'E' {
            i += 1
            var eneg := false
            if i < n && b[i] == b'-' {
                eneg = true
                i += 1
            } else if i < n && b[i] == b'+' {
                i += 1
            }
            // Saturate: stop accumulating past `ExpSaturation` but consume every digit.
            start := i
            var ev := 0
            for i < n && b[i] >= b'0' && b[i] <= b'9' {
                if ev < ExpSaturation {
                    ev = ev * 10 + int(b[i] - b'0')
                }
                i += 1
            }
            if ev > ExpSaturation {
                ev = ExpSaturation
            }
            syntax = syntax && i > start
            dp += if eneg { -ev } else { ev }
            break
        }
        if c >= b'0' && c <= b'9' {
            count += 1
            dig := c - b'0'
            if leading && dig == 0 {
                if seen_dot {
                    dp -= 1
                }
            } else {
                leading = false
                if !seen_dot {
                    dp += 1
                }
                if d.len < Capacity {
                    d.digits[d.len] = dig
                    d.len += 1
                } else if dig != 0 {
                    sticky = true
                }
            }
            i += 1
        } else {
            break
        }
    }
    valid := syntax && count > 0 && i == n
    limit := if count * 2 > MaxDecExp { count * 2 } else { MaxDecExp }
    if d.len == 0 {
        return (value: d, valid, exact: true)
    }
    if dp - 1 > limit {
        return (value: DecVal(kind: DecKind.Infinity, neg, ..zero), valid, exact: false)
    }
    if dp - 1 < -limit {
        return (value: DecVal(neg, ..zero), valid, exact: false)
    }
    d.dec_pos = dp
    if sticky {
        d.len -= 1
        d.digits[d.len] += TailTag
    } else {
        d.TrimTrailing()
    }
    return (value: d, valid, exact: !sticky)
}

DecVal.HasTail(&self): bool {
    return self.len == Capacity - 1 && self.digits[Capacity - 1] >= TailTag
}

// Fold the nonzero tail into comparisons with zero and five. The guard is
// consumed only when rounding removes it. It must never reach the output.
DecVal.PrepareRounding(mut self, keep: int) {
    if !self.HasTail() {
        return
    }
    guard := self.digits[Capacity - 1] - TailTag
    if keep >= Capacity {
        self.digits[Capacity - 1] = 0
        self.TrimTrailing()
        return
    }
    self.digits[Capacity - 1] = if guard == 0 || guard == 5 { guard + 1 } else { guard }
    self.len = Capacity
}

/// Strips trailing zeros from `self.digits` without changing numerical value.
export DecVal.TrimTrailing(mut self) {
    if self.HasTail() {
        return
    }
    for self.len > 0 && self.digits[self.len - 1] == 0 {
        self.len -= 1
    }
    if self.len == 0 {
        self.dec_pos = 0
    }
}

/// Returns true when the finite value is mathematically zero (`+0` or `-0`).
export DecVal.IsZero(&self): bool {
    return match self.kind {
        .Finite { self.len == 0 }
        _ { false }
    }
}

/// Multiplies `self` by `10^delta` in place.
export DecVal.ScalePow10(mut self, delta: int) {
    if self.len > 0 {
        self.dec_pos += delta
    }
}

/// Returns the decimal digit at position `pos` relative to `digits[0]` (0 if out
/// of range).
DigitAt(d: &DecVal, pos: int): u8 {
    if pos < 0 || pos >= d.len {
        return 0
    }
    return d.digits[pos]
}

// Decides whether to round magnitude UP (away from zero) given:
// - `neg`: sign of value
// - `mode`: RoundingMode
// - `rem_cmp`: comparison of remainder against half step (-1 = < half, 0 = == half, 1 = > half)
// - `nonzero_rem`: true if remainder != 0
// - `last_odd`: true if the kept unit digit (or increment quotient) is odd
ShouldRoundUp(
    neg: bool,
    mode: RoundingMode,
    rem_cmp: int,
    nonzero_rem: bool,
    last_odd: bool,
): bool {
    if !nonzero_rem {
        return false
    }
    return match mode {
        .Ceil { !neg }
        .Floor { neg }
        .Expand { true }
        .Trunc { false }
        .HalfCeil {
            if rem_cmp > 0 { true } else if rem_cmp < 0 { false } else { !neg }
        }
        .HalfFloor {
            if rem_cmp > 0 { true } else if rem_cmp < 0 { false } else { neg }
        }
        .HalfExpand { rem_cmp >= 0 }
        .HalfTrunc { rem_cmp > 0 }
        .HalfEven {
            if rem_cmp > 0 { true } else if rem_cmp < 0 { false } else { last_odd }
        }
    }
}

// Carry one unit through a prefix. An all-nines prefix becomes a single
// one at the next magnitude, including when the prefix is empty.
DecVal.BumpPrefix(mut self) {
    for self.len > 0 && self.digits[self.len - 1] == 9 {
        self.len -= 1
    }
    if self.len == 0 {
        self.digits[0] = 1
        self.len = 1
        self.dec_pos += 1
    } else {
        self.digits[self.len - 1] += 1
    }
}

// Given a retained prefix and a decimal tail, compare the discarded value
// to half a step, including any fraction after the integer remainder.
RoundUp(d: &DecVal, keep: int, rem: u64, inc: u64, odd: bool, mode: RoundingMode): bool {
    first := DigitAt(d, keep)
    var more := keep < 0 && d.len != 0
    if keep >= 0 && keep < d.len {
        for i in keep + 1..d.len {
            if d.digits[i] != 0 {
                more = true
                break
            }
        }
    }
    tail := first != 0 || more
    twice := rem * 2
    var cmp := -1
    if twice > inc || (twice == inc && tail) {
        cmp = 1
    } else if twice == inc {
        cmp = 0
    } else if twice + 1 == inc {
        if first > 5 || (first == 5 && more) {
            cmp = 1
        } else if first == 5 {
            cmp = 0
        }
    }
    return ShouldRoundUp(d.neg, mode, cmp, rem != 0 || tail, odd)
}

// `keep` counts significant digits and may be negative for tiny values.
RoundKeepDigits(d: &DecVal, keep: int, mode: RoundingMode): DecVal {
    var out := *d
    out.PrepareRounding(keep)
    if out.len == 0 || keep >= out.len {
        return out
    }
    odd := keep > 0 && (out.digits[keep - 1] & 1) != 0
    up := RoundUp(&out, keep, 0, 1, odd, mode)
    if keep < 0 {
        out.len = 0
        out.dec_pos -= keep
    } else {
        out.len = keep
    }
    if up {
        out.BumpPrefix()
    }
    out.TrimTrailing()
    return out
}

// All ECMA-402 increments divide 100,000 with an even quotient. Removing
// higher multiples of 10^18 therefore preserves both remainder and quotient
// parity. Only a carry out of the suffix can affect the prefix.
RoundIncrement(d: &DecVal, frac: int, step: int, mode: RoundingMode): DecVal {
    var out := *d
    keep := out.dec_pos + frac
    out.PrepareRounding(keep)
    if 10_000 % step != 0 {
        // Older callers can supply other steps on small coefficients. Their
        // quotient depends on the entire integer, including implicit zeros.
        if keep > 18 {
            return RoundKeepDigits(d, keep, mode)
        }
    } else if keep >= out.len + 4 {
        return out
    }
    if out.len == 0 {
        return out
    }
    inc := Cast[u64](step)
    start := if keep > 18 { keep - 18 } else { 0 }
    var suffix: u64 = 0
    if keep > 0 {
        for i in start..keep {
            suffix = suffix * 10 + u64(DigitAt(&out, i))
        }
    }
    rem := suffix % inc
    odd := ((suffix / inc) & 1) != 0
    suffix -= rem
    if RoundUp(&out, keep, rem, inc, odd, mode) {
        suffix += inc
    }
    if start == 0 {
        out = DecVal.FromI64(Cast[i64](suffix))
        out.neg = d.neg
        out.ScalePow10(-frac)
    } else if suffix == 1_000_000_000_000_000_000 {
        out.len = start
        out.BumpPrefix()
    } else {
        out.len = if keep < Capacity { keep } else { Capacity }
        var i := keep
        for i > start {
            i -= 1
            if i < Capacity {
                out.digits[i] = Trunc[u8](suffix % 10)
            }
            suffix /= 10
        }
        out.TrimTrailing()
    }
    return out
}

/// Rounds to fraction digits with an ECMA-402 rounding increment. The
/// requested precision and the rounded coefficient must fit in `DecVal`.
export DecVal.RoundFrac(&self, min_frac: int, max_frac: int, inc: int, mode: RoundingMode): DecVal {
    var r := *self
    if r.kind != DecKind.Finite {
        return r
    }
    if inc <= 1 {
        r = RoundKeepDigits(self, r.dec_pos + max_frac, mode)
    } else {
        r = RoundIncrement(self, max_frac, inc, mode)
    }
    // Compute visible fraction digits clamped to [min_frac, max_frac].
    actual_frac := if r.len == 0 { 0 } else if r.len > r.dec_pos { r.len - r.dec_pos } else { 0 }
    r.frac_digits = if actual_frac < min_frac { min_frac } else if actual_frac > max_frac { max_frac } else { actual_frac }
    return r
}

/// Rounds `self` to significant digits `[min_sig, max_sig]` using `mode`.
export DecVal.RoundSig(&self, min_sig: int, max_sig: int, mode: RoundingMode): DecVal {
    var r := *self
    if r.kind != DecKind.Finite {
        return r
    }
    if r.len == 0 {
        r.frac_digits = if min_sig > 1 { min_sig - 1 } else { 0 }
        return r
    }
    r = RoundKeepDigits(&r, max_sig, mode)
    if r.len == 0 {
        r.frac_digits = if min_sig > 1 { min_sig - 1 } else { 0 }
        return r
    }
    // Visible significant digits = max(r.len, min_sig)
    vis_sig := if r.len < min_sig { min_sig } else { r.len }
    // If decimal point is at r.dec_pos, fractional digits = max(0, vis_sig - r.dec_pos)
    r.frac_digits = if vis_sig > r.dec_pos { vis_sig - r.dec_pos } else { 0 }
    return r
}

/// Applies ECMA-402 v3 rounding combining fraction bounds, optional significant
/// bounds, `RoundingPriority`, `RoundingIncrement`, `RoundingMode`, and
/// `TrailingZeroDisplay`.
export DecVal.ApplyRounding(
    &self,
    use_frac: bool, min_frac: int, max_frac: int,
    use_sig: bool, min_sig: int, max_sig: int,
    inc: int,
    mode: RoundingMode,
    priority: RoundingPriority,
    tz: TrailingZeroDisplay,
): DecVal {
    var out := *self
    if out.kind != DecKind.Finite {
        return out
    }
    if use_frac && use_sig {
        rf := out.RoundFrac(min_frac, max_frac, inc, mode)
        rs := out.RoundSig(min_sig, max_sig, mode)
        // ECMA-402 FormatNumericToString compares rounding magnitudes,
        // independent of how many trailing zeros the display will show.
        pos := if rs.IsZero() { 1 } else { rs.dec_pos }
        fixed_finer := -max_frac < pos - max_sig
        pick_sig := match priority {
            .MorePrecision { !fixed_finer }
            .LessPrecision { fixed_finer }
            .Auto { true }
        }
        out = if pick_sig { rs } else { rf }
    } else if use_sig {
        out = out.RoundSig(min_sig, max_sig, mode)
    } else {
        out = out.RoundFrac(min_frac, max_frac, inc, mode)
    }
    if tz == TrailingZeroDisplay.StripIfInteger {
        actual_frac := if out.len == 0 { 0 } else if out.len > out.dec_pos { out.len - out.dec_pos } else { 0 }
        if actual_frac == 0 {
            out.frac_digits = 0
        }
    }
    return out
}

DigitStr(d: u8): str {
    digits := "0123456789"
    idx := if d <= 9 { int(d) } else { 0 }
    return digits[idx..idx + 1]
}

/// Formats a rounded finite `DecVal` into plain ASCII decimal string (no grouping,
/// optional sign excluded) suitable for `PluralRules.SelectDecimal`.
export DecVal.RawDecimalStr(&self, a: &Arena, min_int: int): OutOfMemory!str from a {
    var t := Text.New(a)
    int_len := if self.len == 0 || self.dec_pos <= 0 { 1 } else { self.dec_pos }
    pad_int := if min_int > int_len { min_int - int_len } else { 0 }
    for _ in 0..pad_int {
        try t.Push("0")
    }
    if self.len == 0 || self.dec_pos <= 0 {
        try t.Push("0")
    } else {
        for i in 0..self.dec_pos {
            dig := DigitAt(self, i)
            try t.Push(DigitStr(dig))
        }
    }
    if self.frac_digits > 0 {
        try t.Push(".")
        for f in 0..self.frac_digits {
            pos := self.dec_pos + f
            dig := DigitAt(self, pos)
            try t.Push(DigitStr(dig))
        }
    }
    return t.Done()
}
