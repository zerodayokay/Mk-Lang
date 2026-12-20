// Why: ECMA-402 Intl.Collator requires full Unicode Collation Algorithm (UCA 16)
// multi-level string comparison with DUCET weights, contractions, implicit CJK
// weights, CLDR locale tailorings (including French backwards secondary weights),
// numeric sorting, caseFirst, ignorePunctuation, and sensitivity modes.
//
// What: Usage, Sensitivity, CaseFirst, CollatorOptions, Collator (New, Compare, SortKey).
//
// How: decomposes inputs via std.text.Normalize(Nfd), streams 3-level collation
// elements from Provider.uca (tailorings -> contractions -> singles -> UCA
// implicit weights), and compares primary, secondary, and tertiary streams.

import blob
import locale
import std.text

/// ECMA-402 `Collator` `usage`.
export enum Usage {
    Sort
    Search
}

/// ECMA-402 `Collator` `sensitivity`.
export enum Sensitivity {
    Base
    Accent
    Case
    Variant
}

/// ECMA-402 `Collator` `caseFirst`.
export enum CaseFirst {
    False
    Upper
    Lower
}

/// Configuration options for `Collator.New`.
export plain view struct CollatorOptions {
    export usage: Usage
    export sensitivity: Sensitivity
    export ignore_punctuation: bool
    export numeric: bool
    export case_first: CaseFirst
    /// Explicit collation override (`"phonebk"`, `"trad"`, `"dict"`, `""` = inherit).
    export collation: str
}

/// Returns default ECMA-402 `CollatorOptions` (`Sort`, `Variant`, `caseFirst: False`).
export CollatorOptions.Default(): CollatorOptions {
    return CollatorOptions(
        sensitivity: Sensitivity.Variant,
        collation: "",
        ..zero
    )
}

/// Resolved UCA 16.0.0 + CLDR 47 `Intl.Collator`.
export plain view struct Collator {
    prov: &blob.Provider
    settings: Settings
    starts: [2]u64
}

// The contraction table is sorted by scalar sequence. Only its initial
// rows can begin with ASCII. Build a two-word filter from the selected
// provider once, so ordinary text skips searches for impossible pairs.
ContractionStarts(p: &blob.Provider): [2]u64 {
    var bits: [2]u64 = Zero()
    if p.uca.Len() < 20 { return bits }
    off := blob.SubOff(p.uca, 1)
    count := blob.TableCount(p.uca, off, 20)
    for i in 0..count {
        first := int(blob.U32(p.uca, off + 4 + 20 * i))
        if first >= 128 { break }
        bits[first / 64] |= u64(1) << (first % 64)
    }
    return bits
}

Collator.MayContract(&self, cp: u32): bool {
    if cp >= 128 { return true }
    i := int(cp)
    return self.starts[i / 64] & (u64(1) << (i % 64)) != 0
}

// Searches UCA subtable 3 (tailorings) for `key`, returning (flags, rule_off, rule_cnt).
FindTailoring(p: &blob.Provider, key: []u8): ?(flags: u8, rule_off: int, rule_cnt: int) {
    if p.uca.Len() < 20 {
        return none
    }
    toff := blob.SubOff(p.uca, 3)
    cnt := blob.TableCount(p.uca, toff, 16)
    if cnt == 0 {
        return none
    }
    base := toff + 4
    var lo := 0
    var hi := cnt
    for lo < hi {
        mid := lo + (hi - lo) / 2
        eoff := base + mid * 16
        ksid := blob.U32(p.uca, eoff)
        c := blob.CompareBytes(p.StrBytes(ksid), key)
        if c == 0 {
            return some((
                flags: blob.U8(p.uca, eoff + 4),
                rule_off: int(blob.U32(p.uca, eoff + 8)),
                rule_cnt: int(blob.U32(p.uca, eoff + 12)),
            ))
        }
        if c < 0 {
            lo = mid + 1
        } else {
            hi = mid
        }
    }
    return none
}

/// Constructs a `Collator` for resolved locale `res` and `opts`. The
/// returned value borrows p. In addition to locale resolution, this
/// reads the leading ASCII rows of p's sorted contraction table once.
/// The two-word filter lives in the collator.
export Collator.New(
    a: &Arena,
    p: &blob.Provider,
    res: &locale.ResolvedLocale,
    opts_in: CollatorOptions,
): OutOfMemory!Collator from p {
    var opts := opts_in
    // Merge -u- extension defaults when not overridden.
    var co := opts.collation
    if co.Len() == 0 {
        if ext_co := res.requested.Collation() {
            co = ext_co
        }
    }
    if !opts.numeric && res.requested.Numeric() {
        opts.numeric = true
    }
    if opts.case_first == CaseFirst.False {
        if kf := res.requested.CaseFirst() {
            if kf == "upper" {
                opts.case_first = CaseFirst.Upper
            } else if kf == "lower" {
                opts.case_first = CaseFirst.Lower
            }
        }
    }
    // Lookup tailoring: try lang-co, lang-region, lang-script, lang.
    var t_off := 0
    var t_cnt := 0
    var back_sec := false
    var found := false
    if co.Len() > 0 && co != "default" && co != "standard" && co != "search" {
        var k := Text.New(a)
        try k.Push(res.requested.language)
        try k.Push("-")
        try k.Push(co)
        if tl := FindTailoring(p, k.Str().AsBytes()) {
            t_off = tl.rule_off
            t_cnt = tl.rule_cnt
            back_sec = (tl.flags & 1) != 0
            found = true
        }
    }
    if !found && res.requested.region.Len() > 0 {
        var k := Text.New(a)
        try k.Push(res.requested.language)
        try k.Push("-")
        try k.Push(res.requested.region)
        if tl := FindTailoring(p, k.Str().AsBytes()) {
            t_off = tl.rule_off
            t_cnt = tl.rule_cnt
            back_sec = (tl.flags & 1) != 0
            found = true
        }
    }
    if !found && res.requested.script.Len() > 0 {
        var k := Text.New(a)
        try k.Push(res.requested.language)
        try k.Push("-")
        try k.Push(res.requested.script)
        if tl := FindTailoring(p, k.Str().AsBytes()) {
            t_off = tl.rule_off
            t_cnt = tl.rule_cnt
            back_sec = (tl.flags & 1) != 0
            found = true
        }
    }
    if !found {
        if tl := FindTailoring(p, res.requested.language.AsBytes()) {
            t_off = tl.rule_off
            t_cnt = tl.rule_cnt
            back_sec = (tl.flags & 1) != 0
        }
    }
    return Collator(
        prov: p,
        starts: ContractionStarts(p),
        settings: Settings(
            version: p.version_hash,
            minimal: p.is_minimal,
            locale_idx: res.locale_idx,
            usage: opts.usage,
            sensitivity: opts.sensitivity,
            ignore_punctuation: opts.ignore_punctuation,
            numeric: opts.numeric,
            case_first: opts.case_first,
            tailor_off: t_off,
            tailor_cnt: t_cnt,
            backwards_secondary: back_sec,
        ),
    )
}

struct ColElem {
    p: u16
    s: u16
    t: u16
}

// Decodes UTF-8 string into codepoint slice.
DecodeCodePoints(a: &Arena, s: str): OutOfMemory![]u32 from a {
    b := s.AsBytes()
    n := b.Len()
    var out := List[u32].New(a)
    var i := 0
    for i < n {
        b0 := b[i]
        if b0 < 0x80 {
            try out.Push(u32(b0))
            i += 1
        } else if (b0 & 0xE0) == 0xC0 && i + 1 < n {
            cp := ((u32(b0) & 0x1F) << 6) | (u32(b[i + 1]) & 0x3F)
            try out.Push(cp)
            i += 2
        } else if (b0 & 0xF0) == 0xE0 && i + 2 < n {
            cp := ((u32(b0) & 0x0F) << 12) | ((u32(b[i + 1]) & 0x3F) << 6) | (u32(b[i + 2]) & 0x3F)
            try out.Push(cp)
            i += 3
        } else if (b0 & 0xF8) == 0xF0 && i + 3 < n {
            cp := ((u32(b0) & 0x07) << 18) | ((u32(b[i + 1]) & 0x3F) << 12) | ((u32(b[i + 2]) & 0x3F) << 6) | (u32(b[i + 3]) & 0x3F)
            try out.Push(cp)
            i += 4
        } else {
            try out.Push(0xFFFD)
            i += 1
        }
    }
    return out.Done()[..]
}

// Binary-searches active tailoring rules for `(cp0, cp1)`.
LookupTailorRule(p: &blob.Provider, rule_off: int, rule_cnt: int, cp0: u32, cp1: u32): ?ColElem {
    if rule_off < 0 || rule_cnt <= 0 || p.uca.Len() < 20 {
        return none
    }
    rules_sec := blob.SubOff(p.uca, 4)
    if rules_sec < 0 || rules_sec > p.uca.Len() {
        return none
    }
    max_rules := (p.uca.Len() - rules_sec) / 16
    if rule_off > max_rules || rule_cnt > max_rules - rule_off {
        return none
    }
    rbase := rules_sec + rule_off * 16
    var lo := 0
    var hi := rule_cnt
    for lo < hi {
        mid := lo + (hi - lo) / 2
        eoff := rbase + mid * 16
        r0 := blob.U32(p.uca, eoff)
        r1 := blob.U32(p.uca, eoff + 4)
        if r0 == cp0 && r1 == cp1 {
            return some(ColElem(
                p: blob.U16(p.uca, eoff + 8),
                s: blob.U16(p.uca, eoff + 10),
                t: blob.U16(p.uca, eoff + 12),
            ))
        }
        if r0 < cp0 || (r0 == cp0 && r1 < cp1) {
            lo = mid + 1
        } else {
            hi = mid
        }
    }
    return none
}

// Width is the number of input scalars in the table entry. A zero
// third slot marks a pair even when the next input scalar is U+0000.
struct Mapping {
    ce_off: int
    ce_cnt: int
    flags: u8
    width: int
}

Mapping.At(uca: []u8, off: int, width: int): Mapping {
    return Mapping(
        ce_off: int(blob.U32(uca, off)),
        ce_cnt: int(blob.U8(uca, off + 4)),
        flags: blob.U8(uca, off + 5),
        width,
    )
}

LookupContract(p: &blob.Provider, cp0: u32, cp1: u32, cp2: u32): ?Mapping {
    if p.uca.Len() < 20 { return none }
    coff := blob.SubOff(p.uca, 1)
    cnt := blob.TableCount(p.uca, coff, 20)
    if cnt == 0 { return none }
    base := coff + 4
    // No two-scalar rule can match if the first search never saw
    // this prefix. On a shared prefix try the short key as well. A
    // search for a third scalar may have jumped over that shorter row.
    for suffix in [cp2, Cast[u32](0)] {
        var prefix := false
        var lo := 0
        var hi := cnt
        for lo < hi {
            mid := lo + (hi - lo) / 2
            eoff := base + mid * 20
            a0 := blob.U32(p.uca, eoff)
            if a0 != cp0 {
                if a0 < cp0 { lo = mid + 1 } else { hi = mid }
                continue
            }
            a1 := blob.U32(p.uca, eoff + 4)
            if a1 != cp1 {
                if a1 < cp1 { lo = mid + 1 } else { hi = mid }
                continue
            }
            prefix = true
            a2 := blob.U32(p.uca, eoff + 8)
            if a2 == suffix {
                width := if a2 == 0 { 2 } else { 3 }
                return some(Mapping.At(p.uca, eoff + 12, width))
            }
            if a2 < suffix { lo = mid + 1 } else { hi = mid }
        }
        if !prefix || suffix == 0 { break }
    }
    return none
}

// The start of each bundled singles table is dense. Verify the key
// before using its code point as an index. Sparse, filtered and custom
// providers use the ordinary binary search whenever that check fails.
LookupSingle(p: &blob.Provider, cp: u32): ?Mapping {
    if p.uca.Len() < 20 { return none }
    soff := blob.SubOff(p.uca, 0)
    cnt := blob.TableCount(p.uca, soff, 12)
    base := soff + 4
    if int(cp) < cnt {
        entry := base + int(cp) * 12
        if blob.U32(p.uca, entry) == cp {
            return some(Mapping.At(p.uca, entry + 4, 1))
        }
    }
    var lo := 0
    var hi := cnt
    for lo < hi {
        mid := lo + (hi - lo) / 2
        eoff := base + mid * 12
        a0 := blob.U32(p.uca, eoff)
        if a0 == cp { return some(Mapping.At(p.uca, eoff + 4, 1)) }
        if a0 < cp { lo = mid + 1 } else { hi = mid }
    }
    return none
}

// Emits UCA 16.0.0 implicit weights (UTS #10 §10.1) for CJK Unified/Ext and unassigned codepoints.
PushImplicitCEs(out: mut List[ColElem], cp: u32): OutOfMemory!void {
    base: u32 = if (cp >= 0x4E00 && cp <= 0x9FFF) || (cp >= 0xF900 && cp <= 0xFAFF) {
        0xFB40
    } else if (cp >= 0x3400 && cp <= 0x4DBF) || (cp >= 0x20000 && cp <= 0x3FFFF) {
        0xFB80
    } else {
        0xFBC0
    }
    aaaa := Trunc[u16](base + (cp >> 15))
    bbbb := Trunc[u16]((cp & 0x7FFF) | 0x8000)
    try out.Push(ColElem(p: aaaa, s: 0x0020, t: 0x0002))
    try out.Push(ColElem(p: bbbb, s: 0, t: 0))
}

Collator.BuildCEs(&self, a: &Arena, s: str): OutOfMemory![]ColElem from a {
    norm := try text.Normalize(a, s, text.Form.Nfd)
    cps := try DecodeCodePoints(a, norm)
    n := cps.Len()
    var out := List[ColElem].New(a)
    ces_base := if self.prov.uca.Len() >= 20 { blob.SubOff(self.prov.uca, 2) + 4 } else { 0 }

    var i := 0
    for i < n {
        cp0 := cps[i]

        // 1. Numeric collation mode (`-u-kn` / `numeric: true`): encode integer runs by magnitude.
        if self.settings.numeric && cp0 >= 0x30 && cp0 <= 0x39 {
            run_start := i
            for i < n && cps[i] >= 0x30 && cps[i] <= 0x39 {
                i += 1
            }
            var nz := run_start
            for nz < i && cps[nz] == 0x30 {
                nz += 1
            }
            sig_len := i - nz
            // Primary bucket 0x2200 is right at DUCET digit weights; encode (sig_len, digits...).
            if sig_len == 0 {
                try out.Push(ColElem(p: 0x2200, s: 0x0020, t: 0x0002))
                try out.Push(ColElem(p: 0x2201, s: 0x0020, t: 0x0002))
            } else {
                // Each full block gets a continuation weight greater than
                // any final length. A 251-digit run outranks 250 nines.
                var left := sig_len
                for left >= 250 {
                    try out.Push(ColElem(p: 0x22FA, s: 0x0020, t: 0x0002))
                    left -= 250
                }
                lcode := Trunc[u16](left)
                try out.Push(ColElem(p: 0x2200 + lcode, s: 0x0020, t: 0x0002))
                for k in nz..i {
                    try out.Push(ColElem(
                        p: 0x2201 + Trunc[u16](cps[k] - 0x30),
                        s: 0x0020,
                        t: 0x0002,
                    ))
                }
            }
            continue
        }

        // 2. Active CLDR locale tailoring overrides (2-cp then 1-cp).
        if self.settings.tailor_cnt > 0 {
            // Zero in the second slot denotes a one-scalar rule.
            if i + 1 < n && cps[i + 1] != 0 {
                if ce := LookupTailorRule(
                    self.prov,
                    self.settings.tailor_off,
                    self.settings.tailor_cnt,
                    cp0,
                    cps[i + 1],
                ) {
                    try out.Push(ce)
                    i += 2
                    continue
                }
            }
            if ce := LookupTailorRule(
                self.prov,
                self.settings.tailor_off,
                self.settings.tailor_cnt,
                cp0,
                0,
            ) {
                try out.Push(ce)
                i += 1
                continue
            }
        }

        // 3. Prefer a DUCET triple to a pair, then a single.
        var hit: ?Mapping = none
        if i + 1 < n && self.MayContract(cp0) {
            last := if i + 2 < n { cps[i + 2] } else { Cast[u32](0) }
            hit = LookupContract(self.prov, cp0, cps[i + 1], last)
        }
        if hit.IsNone() { hit = LookupSingle(self.prov, cp0) }
        if entry := hit {
            if !(self.settings.ignore_punctuation && (entry.flags & 1) != 0) {
                for k in 0..entry.ce_cnt {
                    coff := ces_base + (entry.ce_off + k) * 6
                    try out.Push(ColElem(
                        p: blob.U16(self.prov.uca, coff),
                        s: blob.U16(self.prov.uca, coff + 2),
                        t: blob.U16(self.prov.uca, coff + 4),
                    ))
                }
            }
            i += entry.width
            continue
        }

        // 4. UCA implicit weights (CJK Unified/Ext, unassigned).
        try PushImplicitCEs(mut out, cp0)
        i += 1
    }
    return out.Done()[..]
}

// Adjusts tertiary weight for `caseFirst: Upper` and `Sensitivity.Case`.
AdjustTertiary(ce: ColElem, cf: CaseFirst, case_only: bool): u16 {
    if case_only && ce.p == 0 {
        // Ignore combining-mark tertiary weights when sensitivity == Case (accent-insensitive).
        return 0
    }
    t := ce.t
    if t == 0 {
        return 0
    }
    // In DUCET, lowercase is 0x0002..0x0007 and uppercase/titlecase is 0x0008..0x001D.
    is_upper := t >= 0x0008 && t <= 0x001D
    if case_only {
        if cf == CaseFirst.Upper {
            return if is_upper { 1 } else { 2 }
        }
        return if is_upper { 2 } else { 1 }
    }
    if cf == CaseFirst.Upper {
        if is_upper {
            return t - 0x0007 // maps 0x0008..0x001D -> 0x0001..0x0016
        }
        return t + 0x0020 // pushes lowercase after uppercase
    }
    return t
}

/// Compares `x` and `y` under the resolved UCA 16 + CLDR collation settings,
/// returning `-1` (`x < y`), `0` (`x == y`), or `1` (`x > y`).
export Collator.Compare(&self, a: &Arena, x: str, y: str): OutOfMemory!int {
    if x == y {
        return 0
    }
    cx := try self.BuildCEs(a, x)
    cy := try self.BuildCEs(a, y)

    // Level 1: Primary weights (always compared).
    var ix := 0
    var iy := 0
    for {
        for ix < cx.Len() && cx[ix].p == 0 { ix += 1 }
        for iy < cy.Len() && cy[iy].p == 0 { iy += 1 }
        if ix >= cx.Len() || iy >= cy.Len() {
            if ix < cx.Len() { return 1 }
            if iy < cy.Len() { return -1 }
            break
        }
        if cx[ix].p != cy[iy].p {
            return if cx[ix].p < cy[iy].p { -1 } else { 1 }
        }
        ix += 1
        iy += 1
    }

    if self.settings.sensitivity == Sensitivity.Base {
        return 0
    }

    // Level 2: Secondary weights (accents) for Accent and Variant sensitivity.
    if self.settings.sensitivity == Sensitivity.Accent || self.settings.sensitivity == Sensitivity.Variant {
        if self.settings.backwards_secondary {
            // French (fr-CA) backwards secondary ordering: scan non-zero secondary weights from end to start.
            var bx := cx.Len() - 1
            var by := cy.Len() - 1
            for {
                for bx >= 0 && cx[bx].s == 0 { bx -= 1 }
                for by >= 0 && cy[by].s == 0 { by -= 1 }
                if bx < 0 || by < 0 {
                    if bx >= 0 { return 1 }
                    if by >= 0 { return -1 }
                    break
                }
                if cx[bx].s != cy[by].s {
                    return if cx[bx].s < cy[by].s { -1 } else { 1 }
                }
                bx -= 1
                by -= 1
            }
        } else {
            ix = 0
            iy = 0
            for {
                for ix < cx.Len() && cx[ix].s == 0 { ix += 1 }
                for iy < cy.Len() && cy[iy].s == 0 { iy += 1 }
                if ix >= cx.Len() || iy >= cy.Len() {
                    if ix < cx.Len() { return 1 }
                    if iy < cy.Len() { return -1 }
                    break
                }
                if cx[ix].s != cy[iy].s {
                    return if cx[ix].s < cy[iy].s { -1 } else { 1 }
                }
                ix += 1
                iy += 1
            }
        }
    }

    if self.settings.sensitivity == Sensitivity.Accent {
        return 0
    }

    // Level 3: Tertiary weights (case & compatibility variants) for Case and Variant sensitivity.
    case_only := self.settings.sensitivity == Sensitivity.Case
    ix = 0
    iy = 0
    for {
        var tx: u16 = 0
        for ix < cx.Len() {
            tx = AdjustTertiary(cx[ix], self.settings.case_first, case_only)
            ix += 1
            if tx != 0 { break }
        }
        var ty: u16 = 0
        for iy < cy.Len() {
            ty = AdjustTertiary(cy[iy], self.settings.case_first, case_only)
            iy += 1
            if ty != 0 { break }
        }
        if tx == 0 && ty == 0 {
            break
        }
        if tx != ty {
            return if tx < ty { -1 } else { 1 }
        }
    }
    return 0
}
