// Why: ECMA-402 NumberFormat v3 requires exact decimal rounding across all 9
// IEEE/UTS-35 rounding modes, rounding increments (1,2,5,10..5000), significant
// vs. fraction digit rules with roundingPriority (auto, morePrecision,
// lessPrecision), and trailingZeroDisplay without floating-point double rounding.
//
// What: DecKind, RoundingMode, RoundingPriority, TrailingZeroDisplay, DecVal
// (FromI64, FromF64, FromStr, ScalePow10, RoundFrac, RoundSig, ApplyRounding,
// IsZero, RawDecimalStr).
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

/// Exact decimal representation for ECMA-402 number formatting and rounding.
/// Value when `Finite` and `len > 0` is `(-1)^neg * (0.digits[0..len]) * 10^dec_pos`
/// (i.e. `digits[0..len]` has the decimal point placed after `dec_pos` digits).
/// `digits[i]` stores numeric digit values `0..9`.
///
/// `FromStr` keeps the first `ExactDigits` significant digits exactly. When a
/// later digit is nonzero it appends one sticky `1` digit, so the stored value
/// lies strictly between its truncation and the next unit of the last exact
/// digit. Rounding that keeps at most `ExactDigits - 1` (790) significant
/// digits is therefore exact in every rounding mode. Rounding that keeps more
/// digits drops the sticky digit and truncates; output never shows it.
export struct DecVal {
    export kind: DecKind
    export neg: bool
    export digits: [800]u8
    export len: int
    export dec_pos: int
    /// Number of visible fraction digits after rounding (including trailing zeros).
    export frac_digits: int
}

/// Number of leading significant digits `DecVal.FromStr` stores exactly.
const ExactDigits: int = 791

/// Largest scientific exponent magnitude `DecVal.FromStr` accepts from a
/// written exponent. Formatting costs time and space linear in the exponent,
/// so a short string such as `"1e100000000"` would otherwise expand to 10^8
/// digits. Beyond the bound a value overflows to infinity or underflows to
/// zero, the result ECMA-402 `ToIntlMathematicalValue` gives for anything
/// outside the `f64` range; every `f64` value stays well inside it.
const MaxDecExp: int = 10_000

/// Saturation point of the written exponent while parsing, far below `int`
/// overflow and far above any input length.
const ExpSaturation: int = 1_000_000_000_000_000

/// Constructs an exact `DecVal` from a signed 64-bit integer.
export DecVal.FromI64(n: i64): DecVal {
    var d := DecVal(neg: n < 0, ..zero)
    if n == 0 {
        return d
    }
    var mag: u64 = if n < 0 { u64(0) -% Trunc[u64](n) } else { Trunc[u64](n) }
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

/// Parses an exact arbitrary-precision ASCII decimal string (e.g. `"-1234.560e-2"`, `"NaN"`, `"-Infinity"`).
/// Digits past the first `ExactDigits` collapse into one sticky digit (see
/// `DecVal`). When a written positive exponent puts the leading digit above
/// `10^MaxDecExp`, the value parses as signed infinity; when a written
/// negative exponent puts it below `10^-MaxDecExp`, as signed zero. Digits
/// alone (e.g. a BigInt's) never overflow: their cost is the input's length.
export DecVal.FromStr(s: str): DecVal {
    b := s.AsBytes()
    n := b.Len()
    var i := 0
    for i < n && (b[i] == b' ' || b[i] == b'\t') {
        i += 1
    }
    var neg := false
    if i < n && b[i] == b'-' {
        neg = true
        i += 1
    } else if i < n && b[i] == b'+' {
        i += 1
    }
    if i < n && (b[i] == b'N' || b[i] == b'n') {
        return DecVal(kind: DecKind.NaN, ..zero)
    }
    if i < n && (b[i] == b'I' || b[i] == b'i') {
        return DecVal(kind: DecKind.Infinity, neg, ..zero)
    }
    var d := DecVal(neg, ..zero)
    var seen_dot := false
    var dp := 0
    var leading := true
    var sticky := false
    var exp_sign := 0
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
            if eneg {
                dp -= ev
                exp_sign = if ev > 0 { -1 } else { 0 }
            } else {
                dp += ev
                exp_sign = if ev > 0 { 1 } else { 0 }
            }
            break
        }
        if c >= b'0' && c <= b'9' {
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
                if d.len < ExactDigits {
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
    if sticky {
        d.digits[d.len] = 1
        d.len += 1
    }
    if d.len == 0 {
        d.dec_pos = 0
    } else if exp_sign > 0 && dp - 1 > MaxDecExp {
        return DecVal(kind: DecKind.Infinity, neg, ..zero)
    } else if exp_sign < 0 && dp - 1 < -MaxDecExp {
        return DecVal(neg, ..zero)
    } else {
        d.dec_pos = dp
        d.TrimTrailing()
    }
    return d
}

/// Strips trailing zeros from `self.digits` without changing numerical value.
export DecVal.TrimTrailing(mut self) {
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
/// of range). The sticky digit past `ExactDigits` reads as 0.
DigitAt(d: &DecVal, pos: int): u8 {
    if pos < 0 || pos >= d.len || pos >= ExactDigits {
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

// Rounds `d` to keep `keep` leading digits from `d.digits[0..keep]` (where `keep` may be <= 0 or >= d.len).
RoundKeepDigits(d: &DecVal, keep: int, mode: RoundingMode): DecVal {
    var out := *d
    if out.len > ExactDigits && keep >= ExactDigits {
        // Keeping the sticky digit's place or beyond: its true digits are gone, so truncate.
        out.len = ExactDigits
        out.TrimTrailing()
    }
    if out.len == 0 || keep >= out.len {
        return out
    }
    if keep < 0 {
        // Remainder is strictly < 0.5 of the unit at index `keep` (since first nonzero digit is at 0 > keep).
        up := ShouldRoundUp(out.neg, mode, -1, true, false)
        if up {
            // One unit at index `keep - 1` has weight 10^(dec_pos - keep), so its
            // leading digit sits at dec_pos - keep + 1 (keep == 0 gives dec_pos + 1).
            out.digits[0] = 1
            out.len = 1
            out.dec_pos = out.dec_pos - keep + 1
        } else {
            out.len = 0
            out.dec_pos = 0
        }
        return out
    }
    if keep == 0 {
        first := out.digits[0]
        var has_after := false
        for i in 1..out.len {
            if out.digits[i] != 0 {
                has_after = true
                break
            }
        }
        rem_cmp := if first > 5 { 1 } else if first < 5 { -1 } else if has_after { 1 } else { 0 }
        up := ShouldRoundUp(out.neg, mode, rem_cmp, true, false)
        if up {
            out.digits[0] = 1
            out.len = 1
            out.dec_pos = out.dec_pos + 1
        } else {
            out.len = 0
            out.dec_pos = 0
        }
        return out
    }
    // 1 <= keep < out.len
    var nonzero_rem := false
    for i in keep..out.len {
        if out.digits[i] != 0 {
            nonzero_rem = true
            break
        }
    }
    if !nonzero_rem {
        out.len = keep
        out.TrimTrailing()
        return out
    }
    next_dig := out.digits[keep]
    var tail_nz := false
    for i in keep + 1..out.len {
        if out.digits[i] != 0 {
            tail_nz = true
            break
        }
    }
    rem_cmp := if next_dig > 5 { 1 } else if next_dig < 5 { -1 } else if tail_nz { 1 } else { 0 }
    last_odd := (out.digits[keep - 1] & 1) != 0
    out.len = keep
    if ShouldRoundUp(out.neg, mode, rem_cmp, true, last_odd) {
        var carry: u8 = 1
        var idx := keep - 1
        for idx >= 0 && carry != 0 {
            v := out.digits[idx] + carry
            if v >= 10 {
                out.digits[idx] = v - 10
                carry = 1
            } else {
                out.digits[idx] = v
                carry = 0
            }
            idx -= 1
        }
        if carry != 0 {
            // Shift right by 1 and prepend 1 (e.g. 999 -> 1000).
            var k := keep
            for k > 0 {
                out.digits[k] = out.digits[k - 1]
                k -= 1
            }
            out.digits[0] = 1
            out.len = keep + 1
            out.dec_pos += 1
        }
    }
    out.TrimTrailing()
    return out
}

// Rounds `d` to `max_frac` fractional digits with optional rounding increment `inc` (> 1).
export DecVal.RoundFrac(&self, min_frac: int, max_frac: int, inc: int, mode: RoundingMode): DecVal {
    var r := *self
    if r.kind != DecKind.Finite {
        return r
    }
    if inc <= 1 {
        keep := r.dec_pos + max_frac
        r = RoundKeepDigits(&r, keep, mode)
    } else {
        // Rounding increment (2, 5, 10, 20, 25, 50, 100, 200, 250, 500, 1000, 2000, 2500, 5000).
        // Scale by 10^max_frac, divide by inc, round integer quotient, multiply back by inc.
        var scaled := r
        scaled.ScalePow10(max_frac)
        // Extract exact integer part + fractional remainder relative to inc.
        if scaled.len > 0 && scaled.dec_pos <= 18 {
            var q_int: u64 = 0
            if scaled.dec_pos > 0 {
                for i in 0..scaled.dec_pos {
                    q_int = q_int * 10 + u64(DigitAt(&scaled, i))
                }
            }
            uinc := Cast[u64](inc)
            var quot := q_int / uinc
            rem_int := q_int % uinc
            var has_frac_tail := false
            var first_frac: u8 = 0
            if scaled.dec_pos < scaled.len {
                if scaled.dec_pos >= 0 {
                    first_frac = scaled.digits[scaled.dec_pos]
                    for i in scaled.dec_pos..scaled.len {
                        if scaled.digits[i] != 0 {
                            has_frac_tail = true
                            break
                        }
                    }
                } else {
                    has_frac_tail = true
                    if scaled.dec_pos == -1 {
                        first_frac = scaled.digits[0]
                    }
                }
            }
            nonzero_rem := rem_int != 0 || has_frac_tail
            // Compare (rem_int + frac) against uinc / 2 by multiplying both sides by 2:
            // 2 * rem_int + (2*frac) vs uinc.
            dbl_rem := rem_int * 2
            var rem_cmp := 0
            if dbl_rem > uinc {
                rem_cmp = 1
            } else if dbl_rem < uinc {
                if dbl_rem + 1 == uinc && has_frac_tail {
                    if first_frac > 5 {
                        rem_cmp = 1
                    } else if first_frac < 5 {
                        rem_cmp = -1
                    } else {
                        // Check if any digits after first_frac are non-zero.
                        var more := false
                        start_more := if scaled.dec_pos >= 0 { scaled.dec_pos + 1 } else { 1 }
                        for i in start_more..scaled.len {
                            if scaled.digits[i] != 0 {
                                more = true
                                break
                            }
                        }
                        rem_cmp = if more { 1 } else { 0 }
                    }
                } else {
                    rem_cmp = -1
                }
            } else {
                rem_cmp = if has_frac_tail { 1 } else { 0 }
            }
            if ShouldRoundUp(scaled.neg, mode, rem_cmp, nonzero_rem, (quot & 1) != 0) {
                quot += 1
            }
            res_u := quot * uinc
            r = DecVal.FromI64(Trunc[i64](res_u))
            r.neg = self.neg
            r.ScalePow10(-max_frac)
        } else {
            keep := r.dec_pos + max_frac
            r = RoundKeepDigits(&r, keep, mode)
        }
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
        // Precision comparison: higher frac_digits (more fractional resolution) = more precision.
        pick_sig := match priority {
            .MorePrecision { rs.frac_digits > rf.frac_digits }
            .LessPrecision { rs.frac_digits < rf.frac_digits }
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
