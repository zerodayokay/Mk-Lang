// Why: ECMA-402 Intl.PluralRules, NumberFormat compact/currency/unit patterns,
// RelativeTimeFormat, and DurationFormat all select CLDR plural categories
// (zero, one, two, few, many, other) from numeric operands and ranges.
//
// What: PluralCategory, PluralType, Operands (FromDecimal, FromI64, FromF64),
// PluralRules (New, Select, SelectDecimal, SelectI64, SelectF64, SelectRange).
//
// How: executes the compact CLDR 47 plural bytecode VM stored in Provider.plrl
// (cardinal, ordinal, and 6x6 plural range matrices) with zero heap allocation.

import blob
import std.math

/// CLDR / ECMA-402 plural category.
export enum PluralCategory {
    Zero
    One
    Two
    Few
    Many
    Other
}

/// Cardinal (`1 item`) vs. Ordinal (`1st item`) plural rule set.
export enum PluralType {
    Cardinal
    Ordinal
}

/// Converts a `PluralCategory` to its 0..5 CLDR bytecode code.
export PluralCategory.Code(self): u8 {
    return match self {
        .Zero { 0 }
        .One { 1 }
        .Two { 2 }
        .Few { 3 }
        .Many { 4 }
        .Other { 5 }
    }
}

/// Converts a 0..5 code into a `PluralCategory`.
export CategoryFromCode(code: u8): PluralCategory {
    if code == 0 { return PluralCategory.Zero }
    if code == 1 { return PluralCategory.One }
    if code == 2 { return PluralCategory.Two }
    if code == 3 { return PluralCategory.Few }
    if code == 4 { return PluralCategory.Many }
    return PluralCategory.Other
}

/// Returns the canonical ECMA-402 string (`"zero"`, `"one"`, `"two"`, `"few"`, `"many"`, `"other"`).
export PluralCategory.Str(self): str {
    return match self {
        .Zero { "zero" }
        .One { "one" }
        .Two { "two" }
        .Few { "few" }
        .Many { "many" }
        .Other { "other" }
    }
}

/// UTS-35 LDML plural operands extracted from a formatted decimal number.
export struct Operands {
    /// Integer magnitude `i` (also equals `n` when `has_frac` is false).
    export i: u64
    /// Number of visible fraction digits, including trailing zeros (`v`).
    export v: u32
    /// Number of visible fraction digits, excluding trailing zeros (`w`).
    export w: u32
    /// Visible fraction digits as an integer, including trailing zeros (`f`).
    export f: u64
    /// Visible fraction digits as an integer, excluding trailing zeros (`t`).
    export t: u64
    /// Compact decimal exponent value (`c` / `e`).
    export c: u32
    /// True when the number has a non-zero fractional part (`t != 0`).
    export has_frac: bool
}

/// Extracts UTS-35 plural operands from an ASCII decimal string (e.g. `"-12.30"`, `"1.5c6"`).
export Operands.FromDecimal(s: str): Operands {
    b := s.AsBytes()
    n := b.Len()
    var pos := 0
    if pos < n && (b[pos] == b'+' || b[pos] == b'-') {
        pos += 1
    }
    var int_val: u64 = 0
    for pos < n && b[pos] >= b'0' && b[pos] <= b'9' {
        d := u64(b[pos] - b'0')
        // Preserve low 12 digits safely (CLDR plural moduli are <= 1000000).
        if int_val > 10000000000000000 {
            int_val = (int_val % 1000000000000) * 10 + d
        } else {
            int_val = int_val * 10 + d
        }
        pos += 1
    }
    var v: u32 = 0
    var w: u32 = 0
    var f: u64 = 0
    var t: u64 = 0
    if pos < n && b[pos] == b'.' {
        pos += 1
        frac_start := pos
        for pos < n && b[pos] >= b'0' && b[pos] <= b'9' {
            pos += 1
        }
        frac_end := pos
        v = Trunc[u32](frac_end - frac_start)
        var t_end := frac_end
        for t_end > frac_start && b[t_end - 1] == b'0' {
            t_end -= 1
        }
        w = Trunc[u32](t_end - frac_start)
        for k in frac_start..frac_end {
            d := u64(b[k] - b'0')
            if f > 10000000000000000 {
                f = (f % 1000000000000) * 10 + d
            } else {
                f = f * 10 + d
            }
        }
        for k in frac_start..t_end {
            d := u64(b[k] - b'0')
            if t > 10000000000000000 {
                t = (t % 1000000000000) * 10 + d
            } else {
                t = t * 10 + d
            }
        }
    }
    var c: u32 = 0
    if pos < n && (b[pos] == b'c' || b[pos] == b'e' || b[pos] == b'E') {
        pos += 1
        if pos < n && b[pos] == b'+' {
            pos += 1
        }
        for pos < n && b[pos] >= b'0' && b[pos] <= b'9' {
            c = c * 10 + u32(b[pos] - b'0')
            pos += 1
        }
    }
    return Operands(i: int_val, v: v, w: w, f: f, t: t, c: c, has_frac: t != 0)
}

/// Extracts UTS-35 plural operands from a signed 64-bit integer.
export Operands.FromI64(n: i64): Operands {
    mag: u64 = if n < 0 {
        u64(0) - Trunc[u64](n)
    } else {
        Trunc[u64](n)
    }
    return Operands(i: mag, v: 0, w: 0, f: 0, t: 0, c: 0, has_frac: false)
}

/// Extracts UTS-35 plural operands from an IEEE-754 `f64` using its shortest decimal form.
export Operands.FromF64(x: f64): Operands {
    bits := x.Bits()
    exp_bits := (bits >> 52) & 0x7FF
    if exp_bits == 0x7FF {
        return Operands(i: 0, v: 0, w: 0, f: 0, t: 0, c: 0, has_frac: false)
    }
    sd := math.ShortestDigits(x)
    if sd.len == 0 {
        return Operands(i: 0, v: 0, w: 0, f: 0, t: 0, c: 0, has_frac: false)
    }
    // Value is sd.digits[0..sd.len] with decimal point after dp = sd.exp + 1 digits.
    dp := sd.exp + 1
    var int_val: u64 = 0
    var f_val: u64 = 0
    var v: u32 = 0
    if dp > 0 {
        for idx in 0..dp {
            d: u64 = if idx < sd.len { u64(sd.digits[idx] - b'0') } else { 0 }
            if int_val > 10000000000000000 {
                int_val = (int_val % 1000000000000) * 10 + d
            } else {
                int_val = int_val * 10 + d
            }
        }
        if sd.len > dp {
            v = Trunc[u32](sd.len - dp)
            for idx in dp..sd.len {
                d := u64(sd.digits[idx] - b'0')
                if f_val > 10000000000000000 {
                    f_val = (f_val % 1000000000000) * 10 + d
                } else {
                    f_val = f_val * 10 + d
                }
            }
        }
    } else {
        lead_zeros := -dp
        v = Trunc[u32](lead_zeros + sd.len)
        for idx in 0..sd.len {
            d := u64(sd.digits[idx] - b'0')
            if f_val > 10000000000000000 {
                f_val = (f_val % 1000000000000) * 10 + d
            } else {
                f_val = f_val * 10 + d
            }
        }
    }
    return Operands(i: int_val, v: v, w: v, f: f_val, t: f_val, c: 0, has_frac: f_val != 0)
}

/// Compiled CLDR plural rule evaluator bound to one locale and rule type.
export plain view struct PluralRules {
    prov: &blob.Provider
    kind: PluralType
    code_off: int
    code_len: int
    range_off: int
}

FindRuleEntry(p: &blob.Provider, table_off: int, key: []u8): ?(off: int, len: int) {
    count := blob.TableCount(p.plrl, table_off, 12)
    if count == 0 {
        return none
    }
    base := table_off + 4
    var lo := 0
    var hi := count
    for lo < hi {
        mid := lo + (hi - lo) / 2
        eoff := base + mid * 12
        ksid := blob.U32(p.plrl, eoff)
        c := blob.CompareBytes(p.StrBytes(ksid), key)
        if c == 0 {
            return some((off: int(blob.U32(p.plrl, eoff + 4)), len: int(blob.U32(p.plrl, eoff + 8))))
        }
        if c < 0 {
            lo = mid + 1
        } else {
            hi = mid
        }
    }
    return none
}

FindRangeEntry(p: &blob.Provider, table_off: int, key: []u8): int {
    count := blob.TableCount(p.plrl, table_off, 8)
    if count == 0 {
        return -1
    }
    base := table_off + 4
    var lo := 0
    var hi := count
    for lo < hi {
        mid := lo + (hi - lo) / 2
        eoff := base + mid * 8
        ksid := blob.U32(p.plrl, eoff)
        c := blob.CompareBytes(p.StrBytes(ksid), key)
        if c == 0 {
            return int(blob.U32(p.plrl, eoff + 4))
        }
        if c < 0 {
            lo = mid + 1
        } else {
            hi = mid
        }
    }
    return -1
}

/// Creates a `PluralRules` evaluator for `lang` (e.g. `"en"`, `"ar"`, `"ru"`, `"pt-PT"`)
/// and `kind` (`Cardinal` or `Ordinal`).
export PluralRules.New(p: &blob.Provider, lang: str, kind: PluralType): PluralRules from p {
    var code_off := -1
    var code_len := 0
    var range_off := -1
    if p.plrl.Len() >= 16 {
        slot := match kind {
            .Cardinal { 0 }
            .Ordinal { 1 }
        }
        rtab := blob.SubOff(p.plrl, slot)
        gtab := blob.SubOff(p.plrl, 2)
        // Try exact tag first, then primary language prefix before '-'.
        if e := FindRuleEntry(p, rtab, lang.AsBytes()) {
            code_off = e.off
            code_len = e.len
        } else {
            b := lang.AsBytes()
            var dash := -1
            for k in 0..b.Len() {
                if b[k] == b'-' {
                    dash = k
                    break
                }
            }
            if dash > 0 {
                if e := FindRuleEntry(p, rtab, b[0..dash]) {
                    code_off = e.off
                    code_len = e.len
                }
            }
            if code_off < 0 {
                if e := FindRuleEntry(p, rtab, "root".AsBytes()) {
                    code_off = e.off
                    code_len = e.len
                }
            }
        }
        range_off = FindRangeEntry(p, gtab, lang.AsBytes())
        if range_off < 0 {
            b := lang.AsBytes()
            var dash := -1
            for k in 0..b.Len() {
                if b[k] == b'-' {
                    dash = k
                    break
                }
            }
            if dash > 0 {
                range_off = FindRangeEntry(p, gtab, b[0..dash])
            }
        }
    }
    return PluralRules(prov: p, kind: kind, code_off: code_off, code_len: code_len, range_off: range_off)
}

/// Evaluates the CLDR plural rule bytecode against `ops`.
export PluralRules.Select(&self, ops: Operands): PluralCategory {
    if self.code_off < 0 || self.code_len <= 0 || self.prov.plrl.Len() < 16 {
        return PluralCategory.Other
    }
    code_base := blob.SubOff(self.prov.plrl, 3)
    if code_base < 0 || code_base > self.prov.plrl.Len() || self.code_off > self.prov.plrl.Len() - code_base {
        return PluralCategory.Other
    }
    start := code_base + self.code_off
    if self.code_len > self.prov.plrl.Len() - start {
        return PluralCategory.Other
    }
    end := start + self.code_len
    sec := self.prov.plrl
    var pc := start
    for pc < end {
        cat := blob.U8(sec, pc)
        pc += 1
        if cat == 0xFF {
            break
        }
        if pc >= end {
            break
        }
        or_count := int(blob.U8(sec, pc))
        pc += 1
        var rule_matched := false
        for _ in 0..or_count {
            if pc >= end {
                break
            }
            and_count := int(blob.U8(sec, pc))
            pc += 1
            var clause_ok := true
            for _ in 0..and_count {
                if pc + 6 > end {
                    clause_ok = false
                    break
                }
                op_flags := blob.U8(sec, pc)
                mod_val := u64(blob.U32(sec, pc + 1))
                rcount := int(blob.U8(sec, pc + 5))
                pc += 6
                if pc + rcount * 8 > end {
                    clause_ok = false
                    break
                }
                if clause_ok {
                    op_id := op_flags & 7
                    is_neg := (op_flags & 8) != 0
                    has_mod := (op_flags & 16) != 0
                    var frac_fail := false
                    var val: u64 = 0
                    if op_id == 0 {
                        // Operand n: has fractional part if ops.has_frac; never equals an integer.
                        val = ops.i
                        if ops.has_frac {
                            frac_fail = true
                        }
                    } else if op_id == 1 {
                        val = ops.i
                    } else if op_id == 2 {
                        val = u64(ops.v)
                    } else if op_id == 3 {
                        val = u64(ops.w)
                    } else if op_id == 4 {
                        val = ops.f
                    } else if op_id == 5 {
                        val = ops.t
                    } else {
                        val = u64(ops.c)
                    }
                    if has_mod && mod_val > 0 {
                        val = val % mod_val
                    }
                    var in_set := false
                    if !frac_fail {
                        for r in 0..rcount {
                            lo := u64(blob.U32(sec, pc + r * 8))
                            hi := u64(blob.U32(sec, pc + r * 8 + 4))
                            if val >= lo && val <= hi {
                                in_set = true
                                break
                            }
                        }
                    }
                    matched := if is_neg { !in_set } else { in_set }
                    if !matched {
                        clause_ok = false
                    }
                }
                pc += rcount * 8
            }
            if clause_ok {
                rule_matched = true
            }
        }
        if rule_matched {
            return CategoryFromCode(cat)
        }
    }
    return PluralCategory.Other
}

/// Convenience: selects a plural category from a formatted decimal string.
export PluralRules.SelectDecimal(&self, dec: str): PluralCategory {
    return self.Select(Operands.FromDecimal(dec))
}

/// Convenience: selects a plural category from an integer.
export PluralRules.SelectI64(&self, n: i64): PluralCategory {
    return self.Select(Operands.FromI64(n))
}

/// Convenience: selects a plural category from an IEEE-754 `f64`.
export PluralRules.SelectF64(&self, x: f64): PluralCategory {
    return self.Select(Operands.FromF64(x))
}

/// ECMA-402 `Intl.PluralRules.prototype.selectRange(start, end)`: combines
/// start and end plural categories using the CLDR 47 pluralRanges matrix.
export PluralRules.SelectRange(&self, start: PluralCategory, end: PluralCategory): PluralCategory {
    if self.range_off < 0 || self.prov.plrl.Len() < 16 {
        return end
    }
    code_base := blob.SubOff(self.prov.plrl, 3)
    if code_base < 0 || code_base > self.prov.plrl.Len() || self.range_off > self.prov.plrl.Len() - code_base {
        return end
    }
    idx := code_base + self.range_off + int(start.Code()) * 6 + int(end.Code())
    if idx < 0 || idx >= self.prov.plrl.Len() {
        return end
    }
    return CategoryFromCode(blob.U8(self.prov.plrl, idx))
}
