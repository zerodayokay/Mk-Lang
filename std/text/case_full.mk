// Why: ASCII and 1-to-1 simple case tables in std.core and fold.mk cannot
// expand multi-codepoint casings such as "ß" -> "SS", "İ" -> "i\u0307", handle
// context-sensitive Greek Final_Sigma, or apply language-specific Lithuanian,
// Turkish, and Azeri casing rules required by Unicode Section 3.13.
//
// What: CaseLocale, ToUpperFull, ToLowerFull, ToUpperLocale, and
// ToLowerLocale implementing full Unicode 18.0.0 SpecialCasing.txt +
// UnicodeData.txt simple fallbacks, safe and allocation-free per scalar past
// the single output Text buffer.
//
// How: checks context/locale rules on the exact trigger code points using UCD
// properties (props.Has) and combining classes (NormMeta), then reads a
// two-stage block table (CasePageIdx + CaseBlocks + CaseRules + CaseMulti)
// generated from UCD 18.0.0 SpecialCasing.txt and UnicodeData.txt.

import std.simd

/// Language tailoring for full Unicode case conversion (UCD SpecialCasing.txt).
export enum CaseLocale {
    /// Default locale-independent rules, including Greek Final_Sigma.
    Default
    /// Lithuanian rules (soft-dotted dot removal and More_Above dot insertion).
    Lithuanian
    /// Turkish rules (dotted/dotless I pair and After_I combining dot removal).
    Turkish
    /// Azeri rules (equivalent to Turkish SpecialCasing rules).
    Azeri
}

/// Converts every character in `s` to uppercase according to full Unicode
/// 18.0.0 Default Case Conversion (including multi-codepoint expansions such as
/// `"ß" -> "SS"` and ligatures), returning the result in `a`.
/// O(s.Len()); allocates the result in `a`.
export ToUpperFull(a: &Arena, s: str): OutOfMemory!str from a {
    return try CaseMapFull(a, s, true, CaseLocale.Default)
}

/// Converts every character in `s` to lowercase according to full Unicode
/// 18.0.0 Default Case Conversion (including `"İ" -> "i\u0307"` and context-
/// sensitive Greek `Final_Sigma`), returning the result in `a`.
/// O(s.Len()); allocates the result in `a`.
export ToLowerFull(a: &Arena, s: str): OutOfMemory!str from a {
    return try CaseMapFull(a, s, false, CaseLocale.Default)
}

/// Converts `s` to uppercase using full Unicode 18.0.0 SpecialCasing rules
/// tailored for `locale`, returning the result in `a`. O(s.Len()); allocates
/// the result in `a`.
export ToUpperLocale(a: &Arena, s: str, locale: CaseLocale): OutOfMemory!str from a {
    return try CaseMapFull(a, s, true, locale)
}

/// Converts `s` to lowercase using full Unicode 18.0.0 SpecialCasing rules
/// tailored for `locale`, returning the result in `a`. O(s.Len()); allocates
/// the result in `a`.
export ToLowerLocale(a: &Arena, s: str, locale: CaseLocale): OutOfMemory!str from a {
    return try CaseMapFull(a, s, false, locale)
}

struct CaseRule {
    lo_kind: u8
    lo_arg: i32
    up_kind: u8
    up_arg: i32
}

CaseMapFull(a: &Arena, s: str, upper: bool, locale: CaseLocale): OutOfMemory!str from a {
    b := s.AsBytes()
    n := b.Len()
    if n > 0 && locale == CaseLocale.Default && simd.IsAscii(b) {
        if upper {
            return try s.ToUpper(a)
        }
        return try s.ToLower(a)
    }
    var t := Text.New(a)
    turkic := match locale {
        .Turkish { true }
        .Azeri { true }
        .Default { false }
        .Lithuanian { false }
    }
    lith := match locale {
        .Lithuanian { true }
        .Default { false }
        .Turkish { false }
        .Azeri { false }
    }
    var i := 0
    for i < n {
        // Copy maximal runs of ASCII bytes that map to themselves unchanged.
        run_start := i
        for i < n && b[i] < u8(0x80) {
            byte_val := b[i]
            if upper {
                if byte_val >= u8(0x61) && byte_val <= u8(0x7A) {
                    break
                }
            } else {
                if byte_val >= u8(0x41) && byte_val <= u8(0x5A) {
                    break
                }
            }
            i += 1
        }
        if i > run_start {
            try t.Push(s[run_start..i])
            if i >= n {
                break
            }
        }
        d := Decode(b, i)
        c := d.c
        next_i := i + d.n
        if c < u32(0x80) {
            if upper {
                if turkic && c == u32(0x69) {
                    try t.PushChar(Cast[char](u32(0x0130)))
                } else if c >= u32(0x61) && c <= u32(0x7A) {
                    try t.PushChar(Cast[char](c - u32(32)))
                } else {
                    try t.PushChar(Cast[char](c))
                }
            } else {
                if turkic && c == u32(0x49) {
                    if IsNotBeforeDot(b, next_i) {
                        try t.PushChar(Cast[char](u32(0x0131)))
                    } else {
                        try t.Push("i")
                    }
                } else if lith && (c == u32(0x49) || c == u32(0x4A)) && IsMoreAbove(b, next_i) {
                    try t.PushChar(Cast[char](c + u32(32)))
                    try t.PushChar(Cast[char](u32(0x0307)))
                } else if c >= u32(0x41) && c <= u32(0x5A) {
                    try t.PushChar(Cast[char](c + u32(32)))
                } else {
                    try t.PushChar(Cast[char](c))
                }
            }
            i = next_i
            continue
        }
        if upper {
            if lith && c == u32(0x0307) && IsAfterSoftDotted(b, i) {
                i = next_i
                continue
            }
            rule := LookupCaseRule(c)
            try PushRuleMapping(mut t, c, rule.up_kind, rule.up_arg)
            i = next_i
            continue
        }
        // Conditional lowercase special cases per UCD 18.0.0 SpecialCasing.txt.
        if c == u32(0x03A3) && IsFinalSigma(b, i, next_i) {
            try t.PushChar(Cast[char](u32(0x03C2)))
            i = next_i
            continue
        }
        if lith {
            if c == u32(0x00CC) {
                try t.PushChar(Cast[char](u32(0x0069)))
                try t.PushChar(Cast[char](u32(0x0307)))
                try t.PushChar(Cast[char](u32(0x0300)))
                i = next_i
                continue
            }
            if c == u32(0x00CD) {
                try t.PushChar(Cast[char](u32(0x0069)))
                try t.PushChar(Cast[char](u32(0x0307)))
                try t.PushChar(Cast[char](u32(0x0301)))
                i = next_i
                continue
            }
            if c == u32(0x0128) {
                try t.PushChar(Cast[char](u32(0x0069)))
                try t.PushChar(Cast[char](u32(0x0307)))
                try t.PushChar(Cast[char](u32(0x0303)))
                i = next_i
                continue
            }
            if c == u32(0x012E) && IsMoreAbove(b, next_i) {
                try t.PushChar(Cast[char](u32(0x012F)))
                try t.PushChar(Cast[char](u32(0x0307)))
                i = next_i
                continue
            }
        } else if turkic {
            if c == u32(0x0130) {
                try t.Push("i")
                i = next_i
                continue
            }
            if c == u32(0x0307) && IsAfterI(b, i) {
                i = next_i
                continue
            }
        }
        rule := LookupCaseRule(c)
        try PushRuleMapping(mut t, c, rule.lo_kind, rule.lo_arg)
        i = next_i
    }
    return t.Done()
}

LookupCaseRule(c: u32): CaseRule {
    if c > CaseMaxScalar {
        return CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(0), up_arg: 0)
    }
    blk := Cast[int](CasePageIdx[Cast[int](c >> u32(6))])
    if blk == 0 {
        return CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(0), up_arg: 0)
    }
    idx := Cast[int](CaseBlocks[blk * 64 + Cast[int](c & u32(63))])
    return CaseRules[idx]
}

PushRuleMapping(t: mut Text, c: u32, kind: u8, arg: i32): OutOfMemory!void {
    if kind == u8(0) {
        try t.PushChar(Cast[char](c))
        return
    }
    if kind == u8(1) {
        mapped := Cast[u32](Cast[i32](c) + arg)
        try t.PushChar(Cast[char](mapped))
        return
    }
    off := Cast[int](arg >> 4)
    cnt := Cast[int](arg & 0xF)
    for k in 0..cnt {
        try t.PushChar(Cast[char](CaseMulti[off + k]))
    }
}

PrevScalar(b: []u8, pos: int): (c: u32, start: int) {
    var j := pos - 1
    for j > 0 && (b[j] & u8(0xC0)) == u8(0x80) {
        j -= 1
    }
    d := Decode(b, j)
    return (c: d.c, start: j)
}

ScalarCcc(c: u32): int {
    id := NormId(c)
    if id == 0 {
        return 0
    }
    return Cast[int](NormMeta[id]) & 0xFF
}

IsFinalSigma(b: []u8, pos: int, after: int): bool {
    var p := pos
    var before_ok := false
    for p > 0 {
        prev := PrevScalar(b, p)
        ch := Cast[char](prev.c)
        if Has(ch, Property.CaseIgnorable) {
            p = prev.start
            continue
        }
        if Has(ch, Property.Cased) {
            before_ok = true
        }
        break
    }
    if !before_ok {
        return false
    }
    n := b.Len()
    var q := after
    for q < n {
        d := Decode(b, q)
        ch := Cast[char](d.c)
        if Has(ch, Property.CaseIgnorable) {
            q += d.n
            continue
        }
        if Has(ch, Property.Cased) {
            return false
        }
        break
    }
    return true
}

IsAfterSoftDotted(b: []u8, pos: int): bool {
    var p := pos
    for p > 0 {
        prev := PrevScalar(b, p)
        if Has(Cast[char](prev.c), Property.SoftDotted) {
            return true
        }
        ccc := ScalarCcc(prev.c)
        if ccc == 0 || ccc == 230 {
            return false
        }
        p = prev.start
    }
    return false
}

IsMoreAbove(b: []u8, after: int): bool {
    n := b.Len()
    var q := after
    for q < n {
        d := Decode(b, q)
        ccc := ScalarCcc(d.c)
        if ccc == 230 {
            return true
        }
        if ccc == 0 {
            return false
        }
        q += d.n
    }
    return false
}

IsAfterI(b: []u8, pos: int): bool {
    var p := pos
    for p > 0 {
        prev := PrevScalar(b, p)
        if prev.c == u32(0x0049) {
            return true
        }
        ccc := ScalarCcc(prev.c)
        if ccc == 0 || ccc == 230 {
            return false
        }
        p = prev.start
    }
    return false
}

IsNotBeforeDot(b: []u8, after: int): bool {
    n := b.Len()
    var q := after
    for q < n {
        d := Decode(b, q)
        if d.c == u32(0x0307) {
            return false
        }
        ccc := ScalarCcc(d.c)
        if ccc == 0 || ccc == 230 {
            return true
        }
        q += d.n
    }
    return true
}

// BEGIN GENERATED CASE_FULL TABLES (std/std-text_casefull_test.go -update)
// UCD SpecialCasing version: 18.0.0
const CaseMaxScalar: u32 = u32(0x1E97F)
const CaseMulti: [160]u32 = [
    u32(0x0053), u32(0x0053), u32(0x0069), u32(0x0307), u32(0x02BC), u32(0x004E), u32(0x004A), u32(0x030C), u32(0x0399), u32(0x0308),
    u32(0x0301), u32(0x03A5), u32(0x0308), u32(0x0301), u32(0x0535), u32(0x0552), u32(0x0048), u32(0x0331), u32(0x0054), u32(0x0308),
    u32(0x0057), u32(0x030A), u32(0x0059), u32(0x030A), u32(0x0041), u32(0x02BE), u32(0x03A5), u32(0x0313), u32(0x03A5), u32(0x0313),
    u32(0x0300), u32(0x03A5), u32(0x0313), u32(0x0301), u32(0x03A5), u32(0x0313), u32(0x0342), u32(0x1F08), u32(0x0399), u32(0x1F09),
    u32(0x0399), u32(0x1F0A), u32(0x0399), u32(0x1F0B), u32(0x0399), u32(0x1F0C), u32(0x0399), u32(0x1F0D), u32(0x0399), u32(0x1F0E),
    u32(0x0399), u32(0x1F0F), u32(0x0399), u32(0x1F28), u32(0x0399), u32(0x1F29), u32(0x0399), u32(0x1F2A), u32(0x0399), u32(0x1F2B),
    u32(0x0399), u32(0x1F2C), u32(0x0399), u32(0x1F2D), u32(0x0399), u32(0x1F2E), u32(0x0399), u32(0x1F2F), u32(0x0399), u32(0x1F68),
    u32(0x0399), u32(0x1F69), u32(0x0399), u32(0x1F6A), u32(0x0399), u32(0x1F6B), u32(0x0399), u32(0x1F6C), u32(0x0399), u32(0x1F6D),
    u32(0x0399), u32(0x1F6E), u32(0x0399), u32(0x1F6F), u32(0x0399), u32(0x1FBA), u32(0x0399), u32(0x0391), u32(0x0399), u32(0x0386),
    u32(0x0399), u32(0x0391), u32(0x0342), u32(0x0391), u32(0x0342), u32(0x0399), u32(0x1FCA), u32(0x0399), u32(0x0397), u32(0x0399),
    u32(0x0389), u32(0x0399), u32(0x0397), u32(0x0342), u32(0x0397), u32(0x0342), u32(0x0399), u32(0x0399), u32(0x0308), u32(0x0300),
    u32(0x0399), u32(0x0342), u32(0x0399), u32(0x0308), u32(0x0342), u32(0x03A5), u32(0x0308), u32(0x0300), u32(0x03A1), u32(0x0313),
    u32(0x03A5), u32(0x0342), u32(0x03A5), u32(0x0308), u32(0x0342), u32(0x1FFA), u32(0x0399), u32(0x03A9), u32(0x0399), u32(0x038F),
    u32(0x0399), u32(0x03A9), u32(0x0342), u32(0x03A9), u32(0x0342), u32(0x0399), u32(0x0046), u32(0x0046), u32(0x0046), u32(0x0049),
    u32(0x0046), u32(0x004C), u32(0x0046), u32(0x0046), u32(0x0049), u32(0x0046), u32(0x0046), u32(0x004C), u32(0x0053), u32(0x0054),
    u32(0x0544), u32(0x0546), u32(0x0544), u32(0x0535), u32(0x0544), u32(0x053B), u32(0x054E), u32(0x0546), u32(0x0544), u32(0x053D)
]
const CaseRules: [286]CaseRule = [
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(0), up_arg: 0),
    CaseRule(lo_kind: u8(1), lo_arg: 32, up_kind: u8(0), up_arg: 0),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(1), up_arg: -32),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(1), up_arg: 743),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(2), up_arg: 2),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(1), up_arg: 121),
    CaseRule(lo_kind: u8(1), lo_arg: 1, up_kind: u8(0), up_arg: 0),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(1), up_arg: -1),
    CaseRule(lo_kind: u8(2), lo_arg: 34, up_kind: u8(0), up_arg: 0),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(1), up_arg: -232),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(2), up_arg: 66),
    CaseRule(lo_kind: u8(1), lo_arg: -121, up_kind: u8(0), up_arg: 0),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(1), up_arg: -300),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(1), up_arg: 195),
    CaseRule(lo_kind: u8(1), lo_arg: 210, up_kind: u8(0), up_arg: 0),
    CaseRule(lo_kind: u8(1), lo_arg: 206, up_kind: u8(0), up_arg: 0),
    CaseRule(lo_kind: u8(1), lo_arg: 205, up_kind: u8(0), up_arg: 0),
    CaseRule(lo_kind: u8(1), lo_arg: 79, up_kind: u8(0), up_arg: 0),
    CaseRule(lo_kind: u8(1), lo_arg: 202, up_kind: u8(0), up_arg: 0),
    CaseRule(lo_kind: u8(1), lo_arg: 203, up_kind: u8(0), up_arg: 0),
    CaseRule(lo_kind: u8(1), lo_arg: 207, up_kind: u8(0), up_arg: 0),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(1), up_arg: 97),
    CaseRule(lo_kind: u8(1), lo_arg: 211, up_kind: u8(0), up_arg: 0),
    CaseRule(lo_kind: u8(1), lo_arg: 209, up_kind: u8(0), up_arg: 0),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(1), up_arg: 163),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(1), up_arg: 42561),
    CaseRule(lo_kind: u8(1), lo_arg: 213, up_kind: u8(0), up_arg: 0),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(1), up_arg: 130),
    CaseRule(lo_kind: u8(1), lo_arg: 214, up_kind: u8(0), up_arg: 0),
    CaseRule(lo_kind: u8(1), lo_arg: 218, up_kind: u8(0), up_arg: 0),
    CaseRule(lo_kind: u8(1), lo_arg: 217, up_kind: u8(0), up_arg: 0),
    CaseRule(lo_kind: u8(1), lo_arg: 219, up_kind: u8(0), up_arg: 0),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(1), up_arg: 56),
    CaseRule(lo_kind: u8(1), lo_arg: 2, up_kind: u8(0), up_arg: 0),
    CaseRule(lo_kind: u8(1), lo_arg: 1, up_kind: u8(1), up_arg: -1),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(1), up_arg: -2),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(1), up_arg: -79),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(2), up_arg: 98),
    CaseRule(lo_kind: u8(1), lo_arg: -97, up_kind: u8(0), up_arg: 0),
    CaseRule(lo_kind: u8(1), lo_arg: -56, up_kind: u8(0), up_arg: 0),
    CaseRule(lo_kind: u8(1), lo_arg: -130, up_kind: u8(0), up_arg: 0),
    CaseRule(lo_kind: u8(1), lo_arg: 10795, up_kind: u8(0), up_arg: 0),
    CaseRule(lo_kind: u8(1), lo_arg: -163, up_kind: u8(0), up_arg: 0),
    CaseRule(lo_kind: u8(1), lo_arg: 10792, up_kind: u8(0), up_arg: 0),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(1), up_arg: 10815),
    CaseRule(lo_kind: u8(1), lo_arg: -195, up_kind: u8(0), up_arg: 0),
    CaseRule(lo_kind: u8(1), lo_arg: 69, up_kind: u8(0), up_arg: 0),
    CaseRule(lo_kind: u8(1), lo_arg: 71, up_kind: u8(0), up_arg: 0),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(1), up_arg: 10783),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(1), up_arg: 10780),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(1), up_arg: 10782),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(1), up_arg: -210),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(1), up_arg: -206),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(1), up_arg: -205),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(1), up_arg: -202),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(1), up_arg: -203),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(1), up_arg: 42319),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(1), up_arg: 42315),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(1), up_arg: -207),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(1), up_arg: 42343),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(1), up_arg: 42280),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(1), up_arg: 42308),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(1), up_arg: -209),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(1), up_arg: -211),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(1), up_arg: 10743),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(1), up_arg: 42305),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(1), up_arg: 10749),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(1), up_arg: -213),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(1), up_arg: -214),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(1), up_arg: 42342),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(1), up_arg: 10727),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(1), up_arg: -218),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(1), up_arg: 42307),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(1), up_arg: 42282),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(1), up_arg: -69),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(1), up_arg: -217),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(1), up_arg: -71),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(1), up_arg: -219),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(1), up_arg: 42261),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(1), up_arg: 42258),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(1), up_arg: 84),
    CaseRule(lo_kind: u8(1), lo_arg: 116, up_kind: u8(0), up_arg: 0),
    CaseRule(lo_kind: u8(1), lo_arg: 38, up_kind: u8(0), up_arg: 0),
    CaseRule(lo_kind: u8(1), lo_arg: 37, up_kind: u8(0), up_arg: 0),
    CaseRule(lo_kind: u8(1), lo_arg: 64, up_kind: u8(0), up_arg: 0),
    CaseRule(lo_kind: u8(1), lo_arg: 63, up_kind: u8(0), up_arg: 0),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(2), up_arg: 131),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(1), up_arg: -38),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(1), up_arg: -37),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(2), up_arg: 179),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(1), up_arg: -31),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(1), up_arg: -64),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(1), up_arg: -63),
    CaseRule(lo_kind: u8(1), lo_arg: 8, up_kind: u8(0), up_arg: 0),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(1), up_arg: -62),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(1), up_arg: -57),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(1), up_arg: -47),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(1), up_arg: -54),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(1), up_arg: -8),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(1), up_arg: -86),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(1), up_arg: -80),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(1), up_arg: 7),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(1), up_arg: -116),
    CaseRule(lo_kind: u8(1), lo_arg: -60, up_kind: u8(0), up_arg: 0),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(1), up_arg: -96),
    CaseRule(lo_kind: u8(1), lo_arg: -7, up_kind: u8(0), up_arg: 0),
    CaseRule(lo_kind: u8(1), lo_arg: 80, up_kind: u8(0), up_arg: 0),
    CaseRule(lo_kind: u8(1), lo_arg: 15, up_kind: u8(0), up_arg: 0),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(1), up_arg: -15),
    CaseRule(lo_kind: u8(1), lo_arg: 48, up_kind: u8(0), up_arg: 0),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(1), up_arg: -48),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(2), up_arg: 226),
    CaseRule(lo_kind: u8(1), lo_arg: 7264, up_kind: u8(0), up_arg: 0),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(1), up_arg: 3008),
    CaseRule(lo_kind: u8(1), lo_arg: 38864, up_kind: u8(0), up_arg: 0),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(1), up_arg: -6254),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(1), up_arg: -6253),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(1), up_arg: -6244),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(1), up_arg: -6242),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(1), up_arg: -6243),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(1), up_arg: -6236),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(1), up_arg: -6181),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(1), up_arg: 35266),
    CaseRule(lo_kind: u8(1), lo_arg: -3008, up_kind: u8(0), up_arg: 0),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(1), up_arg: 35332),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(1), up_arg: 3814),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(1), up_arg: 35384),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(2), up_arg: 258),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(2), up_arg: 290),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(2), up_arg: 322),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(2), up_arg: 354),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(2), up_arg: 386),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(1), up_arg: -59),
    CaseRule(lo_kind: u8(1), lo_arg: -7615, up_kind: u8(0), up_arg: 0),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(1), up_arg: 8),
    CaseRule(lo_kind: u8(1), lo_arg: -8, up_kind: u8(0), up_arg: 0),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(2), up_arg: 418),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(2), up_arg: 451),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(2), up_arg: 499),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(2), up_arg: 547),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(1), up_arg: 74),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(1), up_arg: 86),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(1), up_arg: 100),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(1), up_arg: 128),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(1), up_arg: 112),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(1), up_arg: 126),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(2), up_arg: 594),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(2), up_arg: 626),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(2), up_arg: 658),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(2), up_arg: 690),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(2), up_arg: 722),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(2), up_arg: 754),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(2), up_arg: 786),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(2), up_arg: 818),
    CaseRule(lo_kind: u8(1), lo_arg: -8, up_kind: u8(2), up_arg: 594),
    CaseRule(lo_kind: u8(1), lo_arg: -8, up_kind: u8(2), up_arg: 626),
    CaseRule(lo_kind: u8(1), lo_arg: -8, up_kind: u8(2), up_arg: 658),
    CaseRule(lo_kind: u8(1), lo_arg: -8, up_kind: u8(2), up_arg: 690),
    CaseRule(lo_kind: u8(1), lo_arg: -8, up_kind: u8(2), up_arg: 722),
    CaseRule(lo_kind: u8(1), lo_arg: -8, up_kind: u8(2), up_arg: 754),
    CaseRule(lo_kind: u8(1), lo_arg: -8, up_kind: u8(2), up_arg: 786),
    CaseRule(lo_kind: u8(1), lo_arg: -8, up_kind: u8(2), up_arg: 818),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(2), up_arg: 850),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(2), up_arg: 882),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(2), up_arg: 914),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(2), up_arg: 946),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(2), up_arg: 978),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(2), up_arg: 1010),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(2), up_arg: 1042),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(2), up_arg: 1074),
    CaseRule(lo_kind: u8(1), lo_arg: -8, up_kind: u8(2), up_arg: 850),
    CaseRule(lo_kind: u8(1), lo_arg: -8, up_kind: u8(2), up_arg: 882),
    CaseRule(lo_kind: u8(1), lo_arg: -8, up_kind: u8(2), up_arg: 914),
    CaseRule(lo_kind: u8(1), lo_arg: -8, up_kind: u8(2), up_arg: 946),
    CaseRule(lo_kind: u8(1), lo_arg: -8, up_kind: u8(2), up_arg: 978),
    CaseRule(lo_kind: u8(1), lo_arg: -8, up_kind: u8(2), up_arg: 1010),
    CaseRule(lo_kind: u8(1), lo_arg: -8, up_kind: u8(2), up_arg: 1042),
    CaseRule(lo_kind: u8(1), lo_arg: -8, up_kind: u8(2), up_arg: 1074),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(2), up_arg: 1106),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(2), up_arg: 1138),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(2), up_arg: 1170),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(2), up_arg: 1202),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(2), up_arg: 1234),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(2), up_arg: 1266),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(2), up_arg: 1298),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(2), up_arg: 1330),
    CaseRule(lo_kind: u8(1), lo_arg: -8, up_kind: u8(2), up_arg: 1106),
    CaseRule(lo_kind: u8(1), lo_arg: -8, up_kind: u8(2), up_arg: 1138),
    CaseRule(lo_kind: u8(1), lo_arg: -8, up_kind: u8(2), up_arg: 1170),
    CaseRule(lo_kind: u8(1), lo_arg: -8, up_kind: u8(2), up_arg: 1202),
    CaseRule(lo_kind: u8(1), lo_arg: -8, up_kind: u8(2), up_arg: 1234),
    CaseRule(lo_kind: u8(1), lo_arg: -8, up_kind: u8(2), up_arg: 1266),
    CaseRule(lo_kind: u8(1), lo_arg: -8, up_kind: u8(2), up_arg: 1298),
    CaseRule(lo_kind: u8(1), lo_arg: -8, up_kind: u8(2), up_arg: 1330),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(2), up_arg: 1362),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(2), up_arg: 1394),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(2), up_arg: 1426),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(2), up_arg: 1458),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(2), up_arg: 1491),
    CaseRule(lo_kind: u8(1), lo_arg: -74, up_kind: u8(0), up_arg: 0),
    CaseRule(lo_kind: u8(1), lo_arg: -9, up_kind: u8(2), up_arg: 1394),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(1), up_arg: -7205),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(2), up_arg: 1538),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(2), up_arg: 1570),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(2), up_arg: 1602),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(2), up_arg: 1634),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(2), up_arg: 1667),
    CaseRule(lo_kind: u8(1), lo_arg: -86, up_kind: u8(0), up_arg: 0),
    CaseRule(lo_kind: u8(1), lo_arg: -9, up_kind: u8(2), up_arg: 1570),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(2), up_arg: 1715),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(2), up_arg: 1762),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(2), up_arg: 1795),
    CaseRule(lo_kind: u8(1), lo_arg: -100, up_kind: u8(0), up_arg: 0),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(2), up_arg: 1843),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(2), up_arg: 1890),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(2), up_arg: 1922),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(2), up_arg: 1955),
    CaseRule(lo_kind: u8(1), lo_arg: -112, up_kind: u8(0), up_arg: 0),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(2), up_arg: 2002),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(2), up_arg: 2034),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(2), up_arg: 2066),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(2), up_arg: 2098),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(2), up_arg: 2131),
    CaseRule(lo_kind: u8(1), lo_arg: -128, up_kind: u8(0), up_arg: 0),
    CaseRule(lo_kind: u8(1), lo_arg: -126, up_kind: u8(0), up_arg: 0),
    CaseRule(lo_kind: u8(1), lo_arg: -9, up_kind: u8(2), up_arg: 2034),
    CaseRule(lo_kind: u8(1), lo_arg: -7517, up_kind: u8(0), up_arg: 0),
    CaseRule(lo_kind: u8(1), lo_arg: -8383, up_kind: u8(0), up_arg: 0),
    CaseRule(lo_kind: u8(1), lo_arg: -8262, up_kind: u8(0), up_arg: 0),
    CaseRule(lo_kind: u8(1), lo_arg: 28, up_kind: u8(0), up_arg: 0),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(1), up_arg: -28),
    CaseRule(lo_kind: u8(1), lo_arg: 16, up_kind: u8(0), up_arg: 0),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(1), up_arg: -16),
    CaseRule(lo_kind: u8(1), lo_arg: 26, up_kind: u8(0), up_arg: 0),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(1), up_arg: -26),
    CaseRule(lo_kind: u8(1), lo_arg: -10743, up_kind: u8(0), up_arg: 0),
    CaseRule(lo_kind: u8(1), lo_arg: -3814, up_kind: u8(0), up_arg: 0),
    CaseRule(lo_kind: u8(1), lo_arg: -10727, up_kind: u8(0), up_arg: 0),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(1), up_arg: -10795),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(1), up_arg: -10792),
    CaseRule(lo_kind: u8(1), lo_arg: -10780, up_kind: u8(0), up_arg: 0),
    CaseRule(lo_kind: u8(1), lo_arg: -10749, up_kind: u8(0), up_arg: 0),
    CaseRule(lo_kind: u8(1), lo_arg: -10783, up_kind: u8(0), up_arg: 0),
    CaseRule(lo_kind: u8(1), lo_arg: -10782, up_kind: u8(0), up_arg: 0),
    CaseRule(lo_kind: u8(1), lo_arg: -10815, up_kind: u8(0), up_arg: 0),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(1), up_arg: -7264),
    CaseRule(lo_kind: u8(1), lo_arg: -35332, up_kind: u8(0), up_arg: 0),
    CaseRule(lo_kind: u8(1), lo_arg: -42280, up_kind: u8(0), up_arg: 0),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(1), up_arg: 48),
    CaseRule(lo_kind: u8(1), lo_arg: -42308, up_kind: u8(0), up_arg: 0),
    CaseRule(lo_kind: u8(1), lo_arg: -42319, up_kind: u8(0), up_arg: 0),
    CaseRule(lo_kind: u8(1), lo_arg: -42315, up_kind: u8(0), up_arg: 0),
    CaseRule(lo_kind: u8(1), lo_arg: -42305, up_kind: u8(0), up_arg: 0),
    CaseRule(lo_kind: u8(1), lo_arg: -42258, up_kind: u8(0), up_arg: 0),
    CaseRule(lo_kind: u8(1), lo_arg: -42282, up_kind: u8(0), up_arg: 0),
    CaseRule(lo_kind: u8(1), lo_arg: -42261, up_kind: u8(0), up_arg: 0),
    CaseRule(lo_kind: u8(1), lo_arg: 928, up_kind: u8(0), up_arg: 0),
    CaseRule(lo_kind: u8(1), lo_arg: -48, up_kind: u8(0), up_arg: 0),
    CaseRule(lo_kind: u8(1), lo_arg: -42307, up_kind: u8(0), up_arg: 0),
    CaseRule(lo_kind: u8(1), lo_arg: -35384, up_kind: u8(0), up_arg: 0),
    CaseRule(lo_kind: u8(1), lo_arg: -42343, up_kind: u8(0), up_arg: 0),
    CaseRule(lo_kind: u8(1), lo_arg: -42561, up_kind: u8(0), up_arg: 0),
    CaseRule(lo_kind: u8(1), lo_arg: -42342, up_kind: u8(0), up_arg: 0),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(1), up_arg: 33),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(1), up_arg: -928),
    CaseRule(lo_kind: u8(1), lo_arg: -33, up_kind: u8(0), up_arg: 0),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(1), up_arg: -38864),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(2), up_arg: 2178),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(2), up_arg: 2210),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(2), up_arg: 2242),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(2), up_arg: 2275),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(2), up_arg: 2323),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(2), up_arg: 2370),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(2), up_arg: 2402),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(2), up_arg: 2434),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(2), up_arg: 2466),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(2), up_arg: 2498),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(2), up_arg: 2530),
    CaseRule(lo_kind: u8(1), lo_arg: 40, up_kind: u8(0), up_arg: 0),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(1), up_arg: -40),
    CaseRule(lo_kind: u8(1), lo_arg: 39, up_kind: u8(0), up_arg: 0),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(1), up_arg: -39),
    CaseRule(lo_kind: u8(1), lo_arg: 27, up_kind: u8(0), up_arg: 0),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(1), up_arg: -27),
    CaseRule(lo_kind: u8(1), lo_arg: 34, up_kind: u8(0), up_arg: 0),
    CaseRule(lo_kind: u8(0), lo_arg: 0, up_kind: u8(1), up_arg: -34),
]
const CasePageIdx: [1958]u16 = [
    u16(0), u16(1), u16(2), u16(3), u16(4), u16(5), u16(6), u16(7), u16(8), u16(9), u16(10), u16(0), u16(0), u16(11), u16(12), u16(13),
    u16(14), u16(15), u16(16), u16(17), u16(18), u16(19), u16(20), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(21), u16(22), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(23), u16(24),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(25), u16(0), u16(0), u16(26), u16(27), u16(0), u16(28), u16(28), u16(29), u16(28), u16(30), u16(31), u16(32), u16(33),
    u16(0), u16(0), u16(0), u16(0), u16(34), u16(35), u16(36), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(37), u16(38), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(39), u16(40), u16(28), u16(41), u16(42), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(43), u16(44), u16(0), u16(45), u16(46), u16(47), u16(48),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(49), u16(50), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(51), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(52), u16(53), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(54), u16(55), u16(56), u16(57), u16(0), u16(58), u16(59), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(60), u16(61), u16(0), u16(62), u16(63), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(64), u16(65), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(66), u16(67), u16(68), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(69), u16(70), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(71), u16(72)
]
const CaseBlocks: [4672]u16 = [
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1),
    u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2),
    u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(3), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1),
    u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(0), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(4),
    u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2),
    u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(0), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(5),
    u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7),
    u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7),
    u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7),
    u16(8), u16(9), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(0), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6),
    u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(10), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7),
    u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7),
    u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7),
    u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(11), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(12),
    u16(13), u16(14), u16(6), u16(7), u16(6), u16(7), u16(15), u16(6), u16(7), u16(16), u16(16), u16(6), u16(7), u16(0), u16(17), u16(18),
    u16(19), u16(6), u16(7), u16(16), u16(20), u16(21), u16(22), u16(23), u16(6), u16(7), u16(24), u16(25), u16(22), u16(26), u16(27), u16(28),
    u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(29), u16(6), u16(7), u16(29), u16(0), u16(0), u16(6), u16(7), u16(29), u16(6),
    u16(7), u16(30), u16(30), u16(6), u16(7), u16(6), u16(7), u16(31), u16(6), u16(7), u16(0), u16(0), u16(6), u16(7), u16(0), u16(32),
    u16(0), u16(0), u16(0), u16(0), u16(33), u16(34), u16(35), u16(33), u16(34), u16(35), u16(33), u16(34), u16(35), u16(6), u16(7), u16(6),
    u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(36), u16(6), u16(7),
    u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7),
    u16(37), u16(33), u16(34), u16(35), u16(6), u16(7), u16(38), u16(39), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7),
    u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7),
    u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7),
    u16(40), u16(0), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7),
    u16(6), u16(7), u16(6), u16(7), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(41), u16(6), u16(7), u16(42), u16(43), u16(44),
    u16(44), u16(6), u16(7), u16(45), u16(46), u16(47), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7),
    u16(48), u16(49), u16(50), u16(51), u16(52), u16(0), u16(53), u16(53), u16(0), u16(54), u16(0), u16(55), u16(56), u16(0), u16(0), u16(0),
    u16(53), u16(57), u16(0), u16(58), u16(59), u16(60), u16(61), u16(0), u16(62), u16(63), u16(61), u16(64), u16(65), u16(0), u16(0), u16(63),
    u16(0), u16(66), u16(67), u16(0), u16(0), u16(68), u16(0), u16(69), u16(0), u16(0), u16(0), u16(0), u16(69), u16(70), u16(0), u16(0),
    u16(71), u16(0), u16(72), u16(71), u16(0), u16(0), u16(0), u16(73), u16(71), u16(74), u16(75), u16(75), u16(76), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(77), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(78), u16(79), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(80), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(6), u16(7), u16(6), u16(7), u16(0), u16(0), u16(6), u16(7), u16(0), u16(0), u16(0), u16(27), u16(27), u16(27), u16(0), u16(81),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(82), u16(0), u16(83), u16(83), u16(83), u16(0), u16(84), u16(0), u16(85), u16(85),
    u16(86), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1),
    u16(1), u16(1), u16(0), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(87), u16(88), u16(88), u16(88),
    u16(89), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2),
    u16(2), u16(2), u16(90), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(91), u16(92), u16(92), u16(93),
    u16(94), u16(95), u16(0), u16(0), u16(0), u16(96), u16(97), u16(98), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7),
    u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7),
    u16(99), u16(100), u16(101), u16(102), u16(103), u16(104), u16(0), u16(6), u16(7), u16(105), u16(6), u16(7), u16(0), u16(40), u16(40), u16(40),
    u16(106), u16(106), u16(106), u16(106), u16(106), u16(106), u16(106), u16(106), u16(106), u16(106), u16(106), u16(106), u16(106), u16(106), u16(106), u16(106),
    u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1),
    u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1),
    u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2),
    u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2),
    u16(100), u16(100), u16(100), u16(100), u16(100), u16(100), u16(100), u16(100), u16(100), u16(100), u16(100), u16(100), u16(100), u16(100), u16(100), u16(100),
    u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7),
    u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7),
    u16(6), u16(7), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7),
    u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7),
    u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7),
    u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7),
    u16(107), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(108),
    u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7),
    u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7),
    u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7),
    u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7),
    u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7),
    u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7),
    u16(0), u16(109), u16(109), u16(109), u16(109), u16(109), u16(109), u16(109), u16(109), u16(109), u16(109), u16(109), u16(109), u16(109), u16(109), u16(109),
    u16(109), u16(109), u16(109), u16(109), u16(109), u16(109), u16(109), u16(109), u16(109), u16(109), u16(109), u16(109), u16(109), u16(109), u16(109), u16(109),
    u16(109), u16(109), u16(109), u16(109), u16(109), u16(109), u16(109), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(110), u16(110), u16(110), u16(110), u16(110), u16(110), u16(110), u16(110), u16(110), u16(110), u16(110), u16(110), u16(110), u16(110), u16(110),
    u16(110), u16(110), u16(110), u16(110), u16(110), u16(110), u16(110), u16(110), u16(110), u16(110), u16(110), u16(110), u16(110), u16(110), u16(110), u16(110),
    u16(110), u16(110), u16(110), u16(110), u16(110), u16(110), u16(110), u16(111), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(112), u16(112), u16(112), u16(112), u16(112), u16(112), u16(112), u16(112), u16(112), u16(112), u16(112), u16(112), u16(112), u16(112), u16(112), u16(112),
    u16(112), u16(112), u16(112), u16(112), u16(112), u16(112), u16(112), u16(112), u16(112), u16(112), u16(112), u16(112), u16(112), u16(112), u16(112), u16(112),
    u16(112), u16(112), u16(112), u16(112), u16(112), u16(112), u16(0), u16(112), u16(0), u16(0), u16(0), u16(0), u16(0), u16(112), u16(0), u16(0),
    u16(113), u16(113), u16(113), u16(113), u16(113), u16(113), u16(113), u16(113), u16(113), u16(113), u16(113), u16(113), u16(113), u16(113), u16(113), u16(113),
    u16(113), u16(113), u16(113), u16(113), u16(113), u16(113), u16(113), u16(113), u16(113), u16(113), u16(113), u16(113), u16(113), u16(113), u16(113), u16(113),
    u16(113), u16(113), u16(113), u16(113), u16(113), u16(113), u16(113), u16(113), u16(113), u16(113), u16(113), u16(0), u16(0), u16(113), u16(113), u16(113),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(114), u16(114), u16(114), u16(114), u16(114), u16(114), u16(114), u16(114), u16(114), u16(114), u16(114), u16(114), u16(114), u16(114), u16(114), u16(114),
    u16(114), u16(114), u16(114), u16(114), u16(114), u16(114), u16(114), u16(114), u16(114), u16(114), u16(114), u16(114), u16(114), u16(114), u16(114), u16(114),
    u16(114), u16(114), u16(114), u16(114), u16(114), u16(114), u16(114), u16(114), u16(114), u16(114), u16(114), u16(114), u16(114), u16(114), u16(114), u16(114),
    u16(114), u16(114), u16(114), u16(114), u16(114), u16(114), u16(114), u16(114), u16(114), u16(114), u16(114), u16(114), u16(114), u16(114), u16(114), u16(114),
    u16(114), u16(114), u16(114), u16(114), u16(114), u16(114), u16(114), u16(114), u16(114), u16(114), u16(114), u16(114), u16(114), u16(114), u16(114), u16(114),
    u16(93), u16(93), u16(93), u16(93), u16(93), u16(93), u16(0), u16(0), u16(98), u16(98), u16(98), u16(98), u16(98), u16(98), u16(0), u16(0),
    u16(115), u16(116), u16(117), u16(118), u16(118), u16(119), u16(120), u16(121), u16(122), u16(6), u16(7), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(123), u16(123), u16(123), u16(123), u16(123), u16(123), u16(123), u16(123), u16(123), u16(123), u16(123), u16(123), u16(123), u16(123), u16(123), u16(123),
    u16(123), u16(123), u16(123), u16(123), u16(123), u16(123), u16(123), u16(123), u16(123), u16(123), u16(123), u16(123), u16(123), u16(123), u16(123), u16(123),
    u16(123), u16(123), u16(123), u16(123), u16(123), u16(123), u16(123), u16(123), u16(123), u16(123), u16(123), u16(0), u16(0), u16(123), u16(123), u16(123),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(124), u16(0), u16(0), u16(0), u16(125), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(126), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7),
    u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7),
    u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7),
    u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7),
    u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7),
    u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(127), u16(128), u16(129), u16(130), u16(131), u16(132), u16(0), u16(0), u16(133), u16(0),
    u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7),
    u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7),
    u16(134), u16(134), u16(134), u16(134), u16(134), u16(134), u16(134), u16(134), u16(135), u16(135), u16(135), u16(135), u16(135), u16(135), u16(135), u16(135),
    u16(134), u16(134), u16(134), u16(134), u16(134), u16(134), u16(0), u16(0), u16(135), u16(135), u16(135), u16(135), u16(135), u16(135), u16(0), u16(0),
    u16(134), u16(134), u16(134), u16(134), u16(134), u16(134), u16(134), u16(134), u16(135), u16(135), u16(135), u16(135), u16(135), u16(135), u16(135), u16(135),
    u16(134), u16(134), u16(134), u16(134), u16(134), u16(134), u16(134), u16(134), u16(135), u16(135), u16(135), u16(135), u16(135), u16(135), u16(135), u16(135),
    u16(134), u16(134), u16(134), u16(134), u16(134), u16(134), u16(0), u16(0), u16(135), u16(135), u16(135), u16(135), u16(135), u16(135), u16(0), u16(0),
    u16(136), u16(134), u16(137), u16(134), u16(138), u16(134), u16(139), u16(134), u16(0), u16(135), u16(0), u16(135), u16(0), u16(135), u16(0), u16(135),
    u16(134), u16(134), u16(134), u16(134), u16(134), u16(134), u16(134), u16(134), u16(135), u16(135), u16(135), u16(135), u16(135), u16(135), u16(135), u16(135),
    u16(140), u16(140), u16(141), u16(141), u16(141), u16(141), u16(142), u16(142), u16(143), u16(143), u16(144), u16(144), u16(145), u16(145), u16(0), u16(0),
    u16(146), u16(147), u16(148), u16(149), u16(150), u16(151), u16(152), u16(153), u16(154), u16(155), u16(156), u16(157), u16(158), u16(159), u16(160), u16(161),
    u16(162), u16(163), u16(164), u16(165), u16(166), u16(167), u16(168), u16(169), u16(170), u16(171), u16(172), u16(173), u16(174), u16(175), u16(176), u16(177),
    u16(178), u16(179), u16(180), u16(181), u16(182), u16(183), u16(184), u16(185), u16(186), u16(187), u16(188), u16(189), u16(190), u16(191), u16(192), u16(193),
    u16(134), u16(134), u16(194), u16(195), u16(196), u16(0), u16(197), u16(198), u16(135), u16(135), u16(199), u16(199), u16(200), u16(0), u16(201), u16(0),
    u16(0), u16(0), u16(202), u16(203), u16(204), u16(0), u16(205), u16(206), u16(207), u16(207), u16(207), u16(207), u16(208), u16(0), u16(0), u16(0),
    u16(134), u16(134), u16(209), u16(86), u16(0), u16(0), u16(210), u16(211), u16(135), u16(135), u16(212), u16(212), u16(0), u16(0), u16(0), u16(0),
    u16(134), u16(134), u16(213), u16(89), u16(214), u16(101), u16(215), u16(216), u16(135), u16(135), u16(217), u16(217), u16(105), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(218), u16(219), u16(220), u16(0), u16(221), u16(222), u16(223), u16(223), u16(224), u16(224), u16(225), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(226), u16(0), u16(0), u16(0), u16(227), u16(228), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(229), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(230), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(231), u16(231), u16(231), u16(231), u16(231), u16(231), u16(231), u16(231), u16(231), u16(231), u16(231), u16(231), u16(231), u16(231), u16(231), u16(231),
    u16(232), u16(232), u16(232), u16(232), u16(232), u16(232), u16(232), u16(232), u16(232), u16(232), u16(232), u16(232), u16(232), u16(232), u16(232), u16(232),
    u16(0), u16(0), u16(0), u16(6), u16(7), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(233), u16(233), u16(233), u16(233), u16(233), u16(233), u16(233), u16(233), u16(233), u16(233),
    u16(233), u16(233), u16(233), u16(233), u16(233), u16(233), u16(233), u16(233), u16(233), u16(233), u16(233), u16(233), u16(233), u16(233), u16(233), u16(233),
    u16(234), u16(234), u16(234), u16(234), u16(234), u16(234), u16(234), u16(234), u16(234), u16(234), u16(234), u16(234), u16(234), u16(234), u16(234), u16(234),
    u16(234), u16(234), u16(234), u16(234), u16(234), u16(234), u16(234), u16(234), u16(234), u16(234), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(109), u16(109), u16(109), u16(109), u16(109), u16(109), u16(109), u16(109), u16(109), u16(109), u16(109), u16(109), u16(109), u16(109), u16(109), u16(109),
    u16(109), u16(109), u16(109), u16(109), u16(109), u16(109), u16(109), u16(109), u16(109), u16(109), u16(109), u16(109), u16(109), u16(109), u16(109), u16(109),
    u16(109), u16(109), u16(109), u16(109), u16(109), u16(109), u16(109), u16(109), u16(109), u16(109), u16(109), u16(109), u16(109), u16(109), u16(109), u16(109),
    u16(110), u16(110), u16(110), u16(110), u16(110), u16(110), u16(110), u16(110), u16(110), u16(110), u16(110), u16(110), u16(110), u16(110), u16(110), u16(110),
    u16(110), u16(110), u16(110), u16(110), u16(110), u16(110), u16(110), u16(110), u16(110), u16(110), u16(110), u16(110), u16(110), u16(110), u16(110), u16(110),
    u16(110), u16(110), u16(110), u16(110), u16(110), u16(110), u16(110), u16(110), u16(110), u16(110), u16(110), u16(110), u16(110), u16(110), u16(110), u16(110),
    u16(6), u16(7), u16(235), u16(236), u16(237), u16(238), u16(239), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(240), u16(241), u16(242),
    u16(243), u16(0), u16(6), u16(7), u16(0), u16(6), u16(7), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(244), u16(244),
    u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7),
    u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7),
    u16(6), u16(7), u16(6), u16(7), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(6), u16(7), u16(6), u16(7), u16(0),
    u16(0), u16(0), u16(6), u16(7), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(245), u16(245), u16(245), u16(245), u16(245), u16(245), u16(245), u16(245), u16(245), u16(245), u16(245), u16(245), u16(245), u16(245), u16(245), u16(245),
    u16(245), u16(245), u16(245), u16(245), u16(245), u16(245), u16(245), u16(245), u16(245), u16(245), u16(245), u16(245), u16(245), u16(245), u16(245), u16(245),
    u16(245), u16(245), u16(245), u16(245), u16(245), u16(245), u16(0), u16(245), u16(0), u16(0), u16(0), u16(0), u16(0), u16(245), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7),
    u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7),
    u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7),
    u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7),
    u16(0), u16(0), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7),
    u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7),
    u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7),
    u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(6), u16(7), u16(6), u16(7), u16(246), u16(6), u16(7),
    u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(0), u16(0), u16(0), u16(6), u16(7), u16(247), u16(0), u16(0),
    u16(6), u16(7), u16(6), u16(7), u16(248), u16(0), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7),
    u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(249), u16(250), u16(251), u16(252), u16(249), u16(0),
    u16(253), u16(254), u16(255), u16(256), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7),
    u16(6), u16(7), u16(6), u16(7), u16(257), u16(258), u16(259), u16(6), u16(7), u16(6), u16(7), u16(260), u16(6), u16(7), u16(6), u16(7),
    u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(261), u16(262), u16(0), u16(0),
    u16(0), u16(0), u16(262), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(6), u16(7), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(263), u16(263), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(264), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(265), u16(265), u16(0), u16(0),
    u16(266), u16(266), u16(266), u16(266), u16(266), u16(266), u16(266), u16(266), u16(266), u16(266), u16(266), u16(266), u16(266), u16(266), u16(266), u16(266),
    u16(266), u16(266), u16(266), u16(266), u16(266), u16(266), u16(266), u16(266), u16(266), u16(266), u16(266), u16(266), u16(266), u16(266), u16(266), u16(266),
    u16(266), u16(266), u16(266), u16(266), u16(266), u16(266), u16(266), u16(266), u16(266), u16(266), u16(266), u16(266), u16(266), u16(266), u16(266), u16(266),
    u16(266), u16(266), u16(266), u16(266), u16(266), u16(266), u16(266), u16(266), u16(266), u16(266), u16(266), u16(266), u16(266), u16(266), u16(266), u16(266),
    u16(266), u16(266), u16(266), u16(266), u16(266), u16(266), u16(266), u16(266), u16(266), u16(266), u16(266), u16(266), u16(266), u16(266), u16(266), u16(266),
    u16(267), u16(268), u16(269), u16(270), u16(271), u16(272), u16(272), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(273), u16(274), u16(275), u16(276), u16(277), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1),
    u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2),
    u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(278), u16(278), u16(278), u16(278), u16(278), u16(278), u16(278), u16(278), u16(278), u16(278), u16(278), u16(278), u16(278), u16(278), u16(278), u16(278),
    u16(278), u16(278), u16(278), u16(278), u16(278), u16(278), u16(278), u16(278), u16(278), u16(278), u16(278), u16(278), u16(278), u16(278), u16(278), u16(278),
    u16(278), u16(278), u16(278), u16(278), u16(278), u16(278), u16(278), u16(278), u16(279), u16(279), u16(279), u16(279), u16(279), u16(279), u16(279), u16(279),
    u16(279), u16(279), u16(279), u16(279), u16(279), u16(279), u16(279), u16(279), u16(279), u16(279), u16(279), u16(279), u16(279), u16(279), u16(279), u16(279),
    u16(279), u16(279), u16(279), u16(279), u16(279), u16(279), u16(279), u16(279), u16(279), u16(279), u16(279), u16(279), u16(279), u16(279), u16(279), u16(279),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(278), u16(278), u16(278), u16(278), u16(278), u16(278), u16(278), u16(278), u16(278), u16(278), u16(278), u16(278), u16(278), u16(278), u16(278), u16(278),
    u16(278), u16(278), u16(278), u16(278), u16(278), u16(278), u16(278), u16(278), u16(278), u16(278), u16(278), u16(278), u16(278), u16(278), u16(278), u16(278),
    u16(278), u16(278), u16(278), u16(278), u16(0), u16(0), u16(0), u16(0), u16(279), u16(279), u16(279), u16(279), u16(279), u16(279), u16(279), u16(279),
    u16(279), u16(279), u16(279), u16(279), u16(279), u16(279), u16(279), u16(279), u16(279), u16(279), u16(279), u16(279), u16(279), u16(279), u16(279), u16(279),
    u16(279), u16(279), u16(279), u16(279), u16(279), u16(279), u16(279), u16(279), u16(279), u16(279), u16(279), u16(279), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(280), u16(280), u16(280), u16(280), u16(280), u16(280), u16(280), u16(280), u16(280), u16(280), u16(280), u16(0), u16(280), u16(280), u16(280), u16(280),
    u16(280), u16(280), u16(280), u16(280), u16(280), u16(280), u16(280), u16(280), u16(280), u16(280), u16(280), u16(0), u16(280), u16(280), u16(280), u16(280),
    u16(280), u16(280), u16(280), u16(0), u16(280), u16(280), u16(0), u16(281), u16(281), u16(281), u16(281), u16(281), u16(281), u16(281), u16(281), u16(281),
    u16(281), u16(281), u16(0), u16(281), u16(281), u16(281), u16(281), u16(281), u16(281), u16(281), u16(281), u16(281), u16(281), u16(281), u16(281), u16(281),
    u16(281), u16(281), u16(0), u16(281), u16(281), u16(281), u16(281), u16(281), u16(281), u16(281), u16(0), u16(281), u16(281), u16(0), u16(0), u16(0),
    u16(84), u16(84), u16(84), u16(84), u16(84), u16(84), u16(84), u16(84), u16(84), u16(84), u16(84), u16(84), u16(84), u16(84), u16(84), u16(84),
    u16(84), u16(84), u16(84), u16(84), u16(84), u16(84), u16(84), u16(84), u16(84), u16(84), u16(84), u16(84), u16(84), u16(84), u16(84), u16(84),
    u16(84), u16(84), u16(84), u16(84), u16(84), u16(84), u16(84), u16(84), u16(84), u16(84), u16(84), u16(84), u16(84), u16(84), u16(84), u16(84),
    u16(84), u16(84), u16(84), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(91), u16(91), u16(91), u16(91), u16(91), u16(91), u16(91), u16(91), u16(91), u16(91), u16(91), u16(91), u16(91), u16(91), u16(91), u16(91),
    u16(91), u16(91), u16(91), u16(91), u16(91), u16(91), u16(91), u16(91), u16(91), u16(91), u16(91), u16(91), u16(91), u16(91), u16(91), u16(91),
    u16(91), u16(91), u16(91), u16(91), u16(91), u16(91), u16(91), u16(91), u16(91), u16(91), u16(91), u16(91), u16(91), u16(91), u16(91), u16(91),
    u16(91), u16(91), u16(91), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1),
    u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2),
    u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1),
    u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1),
    u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2),
    u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1),
    u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1), u16(1),
    u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2),
    u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2), u16(2),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(282), u16(282), u16(282), u16(282), u16(282), u16(282), u16(282), u16(282), u16(282), u16(282), u16(282), u16(282), u16(282), u16(282), u16(282), u16(282),
    u16(282), u16(282), u16(282), u16(282), u16(282), u16(282), u16(282), u16(282), u16(282), u16(0), u16(0), u16(283), u16(283), u16(283), u16(283), u16(283),
    u16(283), u16(283), u16(283), u16(283), u16(283), u16(283), u16(283), u16(283), u16(283), u16(283), u16(283), u16(283), u16(283), u16(283), u16(283), u16(283),
    u16(283), u16(283), u16(283), u16(283), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(6), u16(7), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(6), u16(7), u16(6), u16(7), u16(0), u16(6), u16(7), u16(0),
    u16(0), u16(6), u16(7), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7),
    u16(0), u16(0), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7), u16(6), u16(7),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(4), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(284), u16(284), u16(284), u16(284), u16(284), u16(284), u16(284), u16(284), u16(284), u16(284), u16(284), u16(284), u16(284), u16(284), u16(284), u16(284),
    u16(284), u16(284), u16(284), u16(284), u16(284), u16(284), u16(284), u16(284), u16(284), u16(284), u16(284), u16(284), u16(284), u16(284), u16(284), u16(284),
    u16(284), u16(284), u16(285), u16(285), u16(285), u16(285), u16(285), u16(285), u16(285), u16(285), u16(285), u16(285), u16(285), u16(285), u16(285), u16(285),
    u16(285), u16(285), u16(285), u16(285), u16(285), u16(285), u16(285), u16(285), u16(285), u16(285), u16(285), u16(285), u16(285), u16(285), u16(285), u16(285),
    u16(285), u16(285), u16(285), u16(285), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0),
    u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0), u16(0)
]
// END GENERATED CASE_FULL TABLES
