// Why: ECMA-402 Intl.NumberFormat v3 formats decimal, percent, currency, and
// unit quantities with standard, scientific, engineering, and compact notations,
// full CLDR numbering systems, grouping rules, formatToParts, and formatRange.
//
// What: NumberStyle, Notation, CompactDisplay, CurrencyDisplay, CurrencySign,
// UnitDisplay, SignDisplay, UseGrouping, PartKind, PartSource, NumberPart,
// NumberOptions, NumberFormat (New, FormatDecimal, FormatF64, FormatI64,
// FormatToParts, FormatF64ToParts, FormatI64ToParts, FormatRange,
// FormatRangeToParts, FormatF64Range, FormatF64RangeToParts,
// CurrencyFractionDigits, TransliterateDigits).
//
// How: resolves per-locale NUMF, NUMS, UNIT, and PLRL data with CLDR parent
// inheritance from blob.Provider, applies exact DecVal rounding, parses CLDR
// grouping/affix patterns, and emits structured NumberPart sequences.

import blob
import locale
import plural

/// ECMA-402 `NumberFormat` `style`.
export enum NumberStyle {
    Decimal
    Percent
    Currency
    Unit
}

/// ECMA-402 `NumberFormat` `notation`.
export enum Notation {
    Standard
    Scientific
    Engineering
    Compact
}

/// ECMA-402 `NumberFormat` `compactDisplay`.
export enum CompactDisplay {
    Short
    Long
}

/// ECMA-402 `NumberFormat` `currencyDisplay`.
export enum CurrencyDisplay {
    Symbol
    NarrowSymbol
    Code
    Name
}

/// ECMA-402 `NumberFormat` `currencySign`.
export enum CurrencySign {
    Standard
    Accounting
}

/// ECMA-402 `NumberFormat` `unitDisplay`.
export enum UnitDisplay {
    Long
    Short
    Narrow
}

/// ECMA-402 `NumberFormat` `signDisplay`.
export enum SignDisplay {
    Auto
    Never
    Always
    ExceptZero
    Negative
}

/// ECMA-402 `NumberFormat` `useGrouping`.
export enum UseGrouping {
    Always
    Auto
    Min2
    False
}

/// Token type emitted by `NumberFormat.FormatToParts` / `FormatRangeToParts`.
export enum PartKind {
    Literal
    Integer
    Group
    Decimal
    Fraction
    MinusSign
    PlusSign
    PercentSign
    Currency
    Unit
    Compact
    ExponentSeparator
    ExponentMinusSign
    ExponentInteger
    Infinity
    Nan
    ApproximatelySign
}

/// Returns the canonical ECMA-402 part type name string.
export PartKind.Str(self): str {
    return match self {
        .Literal { "literal" }
        .Integer { "integer" }
        .Group { "group" }
        .Decimal { "decimal" }
        .Fraction { "fraction" }
        .MinusSign { "minusSign" }
        .PlusSign { "plusSign" }
        .PercentSign { "percentSign" }
        .Currency { "currency" }
        .Unit { "unit" }
        .Compact { "compact" }
        .ExponentSeparator { "exponentSeparator" }
        .ExponentMinusSign { "exponentMinusSign" }
        .ExponentInteger { "exponentInteger" }
        .Infinity { "infinity" }
        .Nan { "nan" }
        .ApproximatelySign { "approximatelySign" }
    }
}

/// Source attribution for `formatRangeToParts`.
export enum PartSource {
    Shared
    StartRange
    EndRange
}

/// Returns `"shared"`, `"startRange"`, or `"endRange"`.
export PartSource.Str(self): str {
    return match self {
        .Shared { "shared" }
        .StartRange { "startRange" }
        .EndRange { "endRange" }
    }
}

/// One formatted part emitted by `NumberFormat`.
export plain view struct NumberPart {
    export kind: PartKind
    export value: str
    export source: PartSource
}

/// Options configuring an `Intl.NumberFormat` v3 instance.
export plain view struct NumberOptions {
    export style: NumberStyle
    export notation: Notation
    export compact_display: CompactDisplay
    export currency: str
    export currency_display: CurrencyDisplay
    export currency_sign: CurrencySign
    export unit: str
    export unit_display: UnitDisplay
    export numbering_system: str
    export sign_display: SignDisplay
    export use_grouping: UseGrouping
    export min_int_digits: int
    export use_frac_digits: bool
    export min_frac_digits: int
    export max_frac_digits: int
    export use_sig_digits: bool
    export min_sig_digits: int
    export max_sig_digits: int
    export rounding_increment: int
    export rounding_mode: RoundingMode
    export rounding_priority: RoundingPriority
    export trailing_zero_display: TrailingZeroDisplay
}

/// Returns default ECMA-402 `NumberFormat` options (decimal, standard, halfExpand).
export NumberOptions.Default(): NumberOptions {
    return NumberOptions(
        style: NumberStyle.Decimal,
        notation: Notation.Standard,
        compact_display: CompactDisplay.Short,
        currency: "",
        currency_display: CurrencyDisplay.Symbol,
        currency_sign: CurrencySign.Standard,
        unit: "",
        unit_display: UnitDisplay.Short,
        numbering_system: "",
        sign_display: SignDisplay.Auto,
        use_grouping: UseGrouping.Auto,
        min_int_digits: 1,
        use_frac_digits: false,
        min_frac_digits: 0,
        max_frac_digits: 3,
        use_sig_digits: false,
        min_sig_digits: 1,
        max_sig_digits: 21,
        rounding_increment: 1,
        rounding_mode: RoundingMode.HalfExpand,
        rounding_priority: RoundingPriority.Auto,
        trailing_zero_display: TrailingZeroDisplay.Auto,
    )
}

/// Resolved locale number symbols from `NUMF`.
export plain view struct NumberSymbols {
    export decimal: str
    export group: str
    export percent: str
    export plus: str
    export minus: str
    export approx: str
    export exp: str
    export inf: str
    export nan: str
    export time_sep: str
}

/// Resolved ECMA-402 v3 `NumberFormat` bound to a `blob.Provider` and locale.
export plain view struct NumberFormat {
    prov: &blob.Provider
    locale_idx: int
    lang: str
    ns: str
    opts: NumberOptions
    syms: NumberSymbols
    min_grouping: int
    primary_group: int
    secondary_group: int
    std_dec: str
    pct_pat: str
    curr_std: str
    curr_acct: str
    sci_pat: str
    range_pat: str
}

/// Looks up the default ISO 4217 currency fraction digits from `NUMF` subtable 0
/// (e.g. `JPY` -> 0, `USD` -> 2, `KWD` -> 3).
export CurrencyFractionDigits(p: &blob.Provider, code: str): int {
    if p.numf.Len() < 8 {
        return 2
    }
    off := blob.SubOff(p.numf, 0)
    count := blob.TableCount(p.numf, off, 8)
    if count == 0 {
        return 2
    }
    base := off + 4
    var lo := 0
    var hi := count
    key := code.AsBytes()
    for lo < hi {
        mid := lo + (hi - lo) / 2
        eoff := base + mid * 8
        ksid := blob.U32(p.numf, eoff)
        c := blob.CompareBytes(p.StrBytes(ksid), key)
        if c == 0 {
            return int(blob.U8(p.numf, eoff + 4))
        }
        if c < 0 {
            lo = mid + 1
        } else {
            hi = mid
        }
    }
    return 2
}

// Helper to locate a locale's NUMF record offset (absolute in p.numf), or -1.
NumfRecOff(p: &blob.Provider, loc_idx: int): int {
    if p.numf.Len() < 8 || loc_idx < 0 || loc_idx >= p.LocaleCount() {
        return -1
    }
    loc_base := blob.SubOff(p.numf, 1)
    if loc_base < 0 || loc_base > p.numf.Len() - (loc_idx + 1) * 4 {
        return -1
    }
    roff := int(blob.U32(p.numf, loc_base + loc_idx * 4))
    if roff <= 0 || roff > p.numf.Len() - loc_base - 40 {
        return -1
    }
    return loc_base + roff
}

// Parses primary and secondary grouping sizes from a CLDR decimal pattern (e.g. "#,##,##0.###" -> (3, 2)).
ParseGroupingSizes(pat: str): (primary: int, secondary: int) {
    b := pat.AsBytes()
    var end := b.Len()
    for i in 0..b.Len() {
        if b[i] == b'.' || b[i] == b';' {
            end = i
            break
        }
    }
    var last_comma := -1
    var prev_comma := -1
    var last_dig := -1
    for i in 0..end {
        if b[i] == b',' {
            prev_comma = last_comma
            last_comma = i
        } else if b[i] == b'#' || b[i] == b'0' {
            last_dig = i
        }
    }
    if last_comma < 0 || last_dig <= last_comma {
        return (primary: 3, secondary: 3)
    }
    prim := last_dig - last_comma
    sec := if prev_comma >= 0 { last_comma - prev_comma - 1 } else { prim }
    if prim <= 0 {
        return (primary: 3, secondary: 3)
    }
    if sec <= 0 {
        return (primary: prim, secondary: prim)
    }
    return (primary: prim, secondary: sec)
}

LookupNumSymbols(p: &blob.Provider, start_idx: int, want_ns: str): NumberSymbols from p {
    var out := NumberSymbols(
        decimal: ".", group: ",", percent: "%", plus: "+", minus: "-",
        approx: "~", exp: "E", inf: "∞", nan: "NaN", time_sep: ":",
    )
    var cur := start_idx
    for cur >= 0 {
        rec := NumfRecOff(p, cur)
        if rec >= 0 {
            sym_cnt := int(blob.U16(p.numf, rec + 8))
            sym_base := rec + 40
            if sym_base < 0 || sym_base > p.numf.Len() || sym_cnt > (p.numf.Len() - sym_base) / 44 {
                cur = p.ParentOf(cur)
                continue
            }
            // Try exact ns first, then "latn".
            var found_off := -1
            var latn_off := -1
            for s in 0..sym_cnt {
                soff := sym_base + s * 44
                ns_str := p.Str(blob.U32(p.numf, soff))
                if ns_str == want_ns {
                    found_off = soff
                    break
                }
                if ns_str == "latn" {
                    latn_off = soff
                }
            }
            pick := if found_off >= 0 { found_off } else { latn_off }
            if pick >= 0 {
                dec := p.Str(blob.U32(p.numf, pick + 4))
                grp := p.Str(blob.U32(p.numf, pick + 8))
                pct := p.Str(blob.U32(p.numf, pick + 12))
                pls := p.Str(blob.U32(p.numf, pick + 16))
                mns := p.Str(blob.U32(p.numf, pick + 20))
                apx := p.Str(blob.U32(p.numf, pick + 24))
                exp := p.Str(blob.U32(p.numf, pick + 28))
                inf := p.Str(blob.U32(p.numf, pick + 32))
                nan := p.Str(blob.U32(p.numf, pick + 36))
                tsep := p.Str(blob.U32(p.numf, pick + 40))
                if dec.Len() > 0 { out.decimal = dec }
                if grp.Len() > 0 { out.group = grp }
                if pct.Len() > 0 { out.percent = pct }
                if pls.Len() > 0 { out.plus = pls }
                if mns.Len() > 0 { out.minus = mns }
                if apx.Len() > 0 { out.approx = apx }
                if exp.Len() > 0 { out.exp = exp }
                if inf.Len() > 0 { out.inf = inf }
                if nan.Len() > 0 { out.nan = nan }
                if tsep.Len() > 0 { out.time_sep = tsep }
                return out
            }
        }
        cur = p.ParentOf(cur)
    }
    return out
}

/// Constructs a `NumberFormat` for resolved locale `res` and `opts`.
export NumberFormat.New(p: &blob.Provider, res: &locale.ResolvedLocale, opts_in: NumberOptions): NumberFormat from p, res, opts_in {
    var opts := opts_in
    // Resolve numbering system: option -> locale -u-nu- -> locale NUMF default -> "latn".
    var ns := opts.numbering_system
    if ns.Len() == 0 {
        if nu := res.requested.NumberingSystem() {
            if locale.IsValidNumberingSystem(p, nu) {
                ns = nu
            }
        }
    }
    var min_grp := 1
    var std_dec := "#,##0.###"
    var pct_pat := "#,##0%"
    var curr_std := "¤#,##0.00"
    var curr_acct := "¤#,##0.00"
    var sci_pat := "#E0"
    var range_pat := "{0}–{1}"

    var cur := res.locale_idx
    var got_pats := false
    for cur >= 0 {
        rec := NumfRecOff(p, cur)
        if rec >= 0 {
            if ns.Len() == 0 {
                def_ns := p.Str(blob.U32(p.numf, rec))
                if def_ns.Len() > 0 && locale.IsValidNumberingSystem(p, def_ns) {
                    ns = def_ns
                }
            }
            if !got_pats {
                mg := int(blob.U8(p.numf, rec + 4))
                if mg >= 1 { min_grp = mg }
                s0 := p.Str(blob.U32(p.numf, rec + 16))
                s1 := p.Str(blob.U32(p.numf, rec + 20))
                s2 := p.Str(blob.U32(p.numf, rec + 24))
                s3 := p.Str(blob.U32(p.numf, rec + 28))
                s4 := p.Str(blob.U32(p.numf, rec + 32))
                s5 := p.Str(blob.U32(p.numf, rec + 36))
                if s0.Len() > 0 { std_dec = s0 }
                if s1.Len() > 0 { pct_pat = s1 }
                if s2.Len() > 0 { curr_std = s2 }
                if s3.Len() > 0 { curr_acct = s3 }
                if s4.Len() > 0 { sci_pat = s4 }
                if s5.Len() > 0 { range_pat = s5 }
                got_pats = true
            }
            if ns.Len() > 0 && got_pats {
                break
            }
        }
        cur = p.ParentOf(cur)
    }
    if ns.Len() == 0 || !locale.IsValidNumberingSystem(p, ns) {
        ns = "latn"
    }
    // ECMA-402 SetNumberFormatDigitOptions defaults when neither frac nor sig specified.
    if !opts.use_frac_digits && !opts.use_sig_digits {
        if opts.notation == Notation.Compact {
            opts.use_frac_digits = true
            opts.min_frac_digits = 0
            opts.max_frac_digits = 0
            opts.use_sig_digits = true
            opts.min_sig_digits = 1
            opts.max_sig_digits = 2
            opts.rounding_priority = RoundingPriority.MorePrecision
            opts.trailing_zero_display = TrailingZeroDisplay.StripIfInteger
        } else if opts.style == NumberStyle.Currency {
            cd := CurrencyFractionDigits(p, opts.currency)
            opts.use_frac_digits = true
            opts.min_frac_digits = cd
            opts.max_frac_digits = cd
        } else if opts.style == NumberStyle.Percent {
            opts.use_frac_digits = true
            opts.min_frac_digits = 0
            opts.max_frac_digits = 0
        } else {
            opts.use_frac_digits = true
            opts.min_frac_digits = 0
            opts.max_frac_digits = 3
        }
    }
    if opts.min_int_digits < 1 {
        opts.min_int_digits = 1
    }
    if opts.rounding_increment < 1 {
        opts.rounding_increment = 1
    }
    syms := LookupNumSymbols(p, res.locale_idx, ns)
    grp := ParseGroupingSizes(std_dec)
    return NumberFormat(
        prov: p,
        locale_idx: res.locale_idx,
        lang: res.requested.language,
        ns: ns,
        opts: opts,
        syms: syms,
        min_grouping: min_grp,
        primary_group: grp.primary,
        secondary_group: grp.secondary,
        std_dec: std_dec,
        pct_pat: pct_pat,
        curr_std: curr_std,
        curr_acct: curr_acct,
        sci_pat: sci_pat,
        range_pat: range_pat,
    )
}

/// Transliterates ASCII digits `'0'..'9'` in `ascii` into the 10 UTF-8 digits
/// of numbering system `ns` from `Provider.nums` (fast no-op for `"latn"`).
export TransliterateDigits(a: &Arena, p: &blob.Provider, ns: str, ascii: str): OutOfMemory!str from a {
    if ns == "latn" || ns.Len() == 0 {
        return try a.Dup(ascii)
    }
    dsid := p.KvLookup(p.nums, 0, ns.AsBytes()) else { return try a.Dup(ascii) }
    dstr := p.Str(dsid)
    db := dstr.AsBytes()
    // Pre-index the 10 UTF-8 scalar spans in dstr.
    var starts: [10]int = [0; 10]
    var ends: [10]int = [0; 10]
    var off := 0
    var cnt := 0
    for cnt < 10 && off < db.Len() {
        b0 := db[off]
        w := if b0 < 0x80 { 1 } else if (b0 & 0xE0) == 0xC0 { 2 } else if (b0 & 0xF0) == 0xE0 { 3 } else { 4 }
        if off + w > db.Len() {
            break
        }
        starts[cnt] = off
        ends[cnt] = off + w
        off += w
        cnt += 1
    }
    if cnt != 10 {
        return try a.Dup(ascii)
    }
    var out := Text.New(a)
    ab := ascii.AsBytes()
    for i in 0..ab.Len() {
        c := ab[i]
        if c >= b'0' && c <= b'9' {
            d := int(c - b'0')
            try out.Push(dstr[starts[d]..ends[d]])
        } else {
            try out.Push(ascii[i..i + 1])
        }
    }
    return out.Done()
}

// Looks up compact pattern (pow10, plural category) in NUMF with parent fallback.
LookupCompact(p: &blob.Provider, start_idx: int, is_long: bool, pow10: int, cat: u8): ?(zeros: int, pat: str) from p {
    var cur := start_idx
    for cur >= 0 {
        rec := NumfRecOff(p, cur)
        if rec >= 0 {
            sym_cnt := int(blob.U16(p.numf, rec + 8))
            cs_cnt := int(blob.U16(p.numf, rec + 10))
            cl_cnt := int(blob.U16(p.numf, rec + 12))
            cs_base := rec + 40 + sym_cnt * 44
            cl_base := cs_base + cs_cnt * 8
            base := if is_long { cl_base } else { cs_base }
            cnt := if is_long { cl_cnt } else { cs_cnt }
            if base < 0 || base > p.numf.Len() || cnt > (p.numf.Len() - base) / 8 {
                cur = p.ParentOf(cur)
                continue
            }
            var other_z := 0
            var other_pat := ""
            for i in 0..cnt {
                eoff := base + i * 8
                epow := int(blob.U8(p.numf, eoff))
                ecat := blob.U8(p.numf, eoff + 1)
                if epow == pow10 {
                    ez := int(blob.U8(p.numf, eoff + 2))
                    epat := p.Str(blob.U32(p.numf, eoff + 4))
                    if ecat == cat {
                        return some((zeros: ez, pat: epat))
                    }
                    if ecat == 5 {
                        other_z = ez
                        other_pat = epat
                    }
                }
            }
            if other_pat.Len() > 0 {
                return some((zeros: other_z, pat: other_pat))
            }
        }
        cur = p.ParentOf(cur)
    }
    return none
}

// Looks up currency display string for `code` in NUMF with parent fallback.
LookupCurrencyDisplay(p: &blob.Provider, start_idx: int, code: str, disp: CurrencyDisplay, cat: plural.PluralCategory): str from p, code {
    if disp == CurrencyDisplay.Code {
        return code
    }
    var cur := start_idx
    key := code.AsBytes()
    for cur >= 0 {
        rec := NumfRecOff(p, cur)
        if rec >= 0 {
            sym_cnt := int(blob.U16(p.numf, rec + 8))
            cs_cnt := int(blob.U16(p.numf, rec + 10))
            cl_cnt := int(blob.U16(p.numf, rec + 12))
            cu_cnt := int(blob.U16(p.numf, rec + 14))
            cu_base := rec + 40 + sym_cnt * 44 + (cs_cnt + cl_cnt) * 8
            if cu_base < 0 || cu_base > p.numf.Len() || cu_cnt > (p.numf.Len() - cu_base) / 24 {
                cur = p.ParentOf(cur)
                continue
            }
            var lo := 0
            var hi := cu_cnt
            for lo < hi {
                mid := lo + (hi - lo) / 2
                eoff := cu_base + mid * 24
                ksid := blob.U32(p.numf, eoff)
                c := blob.CompareBytes(p.StrBytes(ksid), key)
                if c == 0 {
                    res := match disp {
                        .Symbol { p.Str(blob.U32(p.numf, eoff + 4)) }
                        .NarrowSymbol { p.Str(blob.U32(p.numf, eoff + 8)) }
                        .Code { code }
                        .Name {
                            if cat == plural.PluralCategory.One {
                                s := p.Str(blob.U32(p.numf, eoff + 16))
                                if s.Len() > 0 { s } else { p.Str(blob.U32(p.numf, eoff + 12)) }
                            } else {
                                s := p.Str(blob.U32(p.numf, eoff + 20))
                                if s.Len() > 0 { s } else { p.Str(blob.U32(p.numf, eoff + 12)) }
                            }
                        }
                    }
                    if res.Len() > 0 {
                        return res
                    }
                    break
                }
                if c < 0 {
                    lo = mid + 1
                } else {
                    hi = mid
                }
            }
        }
        cur = p.ParentOf(cur)
    }
    return code
}

// Looks up a CLDR unit pattern (e.g. "{0} km") from UNIT section with parent fallback.
LookupUnitPattern(p: &blob.Provider, start_idx: int, unit_name: str, style: UnitDisplay, cat: u8): str from p {
    if p.unit_sec.Len() < p.LocaleCount() * 4 {
        return "{0} "
    }
    sidx := match style {
        .Long { 0 }
        .Short { 1 }
        .Narrow { 2 }
    }
    key := unit_name.AsBytes()
    var cur := start_idx
    for cur >= 0 {
        roff := int(blob.U32(p.unit_sec, cur * 4))
        if roff != 0 && roff + 12 <= p.unit_sec.Len() {
            ucnt := blob.TableCount(p.unit_sec, roff + 8, 88)
            ubase := roff + 12
            var lo := 0
            var hi := ucnt
            for lo < hi {
                mid := lo + (hi - lo) / 2
                eoff := ubase + mid * 88
                ksid := blob.U32(p.unit_sec, eoff)
                c := blob.CompareBytes(p.StrBytes(ksid), key)
                if c == 0 {
                    st_off := eoff + 4 + sidx * 28
                    pat := p.Str(blob.U32(p.unit_sec, st_off + 4 + int(cat) * 4))
                    if pat.Len() > 0 {
                        return pat
                    }
                    other := p.Str(blob.U32(p.unit_sec, st_off + 4 + 5 * 4))
                    if other.Len() > 0 {
                        return other
                    }
                    break
                }
                if c < 0 {
                    lo = mid + 1
                } else {
                    hi = mid
                }
            }
        }
        cur = p.ParentOf(cur)
    }
    return ""
}

LookupUnitPerPattern(p: &blob.Provider, start_idx: int, unit_name: str, style: UnitDisplay): str from p {
    if p.unit_sec.Len() < p.LocaleCount() * 4 {
        return ""
    }
    sidx := match style {
        .Long { 0 }
        .Short { 1 }
        .Narrow { 2 }
    }
    key := unit_name.AsBytes()
    var cur := start_idx
    for cur >= 0 {
        roff := int(blob.U32(p.unit_sec, cur * 4))
        if roff != 0 && roff + 12 <= p.unit_sec.Len() {
            ucnt := blob.TableCount(p.unit_sec, roff + 8, 88)
            ubase := roff + 12
            var lo := 0
            var hi := ucnt
            for lo < hi {
                mid := lo + (hi - lo) / 2
                eoff := ubase + mid * 88
                ksid := blob.U32(p.unit_sec, eoff)
                c := blob.CompareBytes(p.StrBytes(ksid), key)
                if c == 0 {
                    st_off := eoff + 4 + sidx * 28
                    per := p.Str(blob.U32(p.unit_sec, st_off))
                    if per.Len() > 0 {
                        return per
                    }
                    break
                }
                if c < 0 {
                    lo = mid + 1
                } else {
                    hi = mid
                }
            }
        }
        cur = p.ParentOf(cur)
    }
    return ""
}

// Extracts prefix and suffix around the numeric body (first '#' or '0' to last '#' or '0') of a CLDR subpattern.
SplitSubpattern(pat: str, use_neg_sub: bool): (prefix: str, suffix: str, has_neg_sub: bool) from pat {
    b := pat.AsBytes()
    var semi := -1
    for i in 0..b.Len() {
        if b[i] == b';' {
            semi = i
            break
        }
    }
    sub := if use_neg_sub && semi >= 0 { pat[semi + 1..b.Len()] } else if semi >= 0 { pat[0..semi] } else { pat }
    sb := sub.AsBytes()
    var first_num := -1
    var last_num := -1
    for i in 0..sb.Len() {
        c := sb[i]
        if c == b'#' || c == b'0' || c == b',' || c == b'.' {
            if first_num < 0 {
                first_num = i
            }
            last_num = i
        }
    }
    if first_num < 0 {
        return (prefix: sub, suffix: "", has_neg_sub: semi >= 0)
    }
    return (prefix: sub[0..first_num], suffix: sub[last_num + 1..sb.Len()], has_neg_sub: semi >= 0)
}

Utf8StepNum(b: []u8, i: int): int {
    if i >= b.Len() {
        return 0
    }
    b0 := b[i]
    w := if b0 < 0x80 { 1 } else if (b0 & 0xE0) == 0xC0 { 2 } else if (b0 & 0xF0) == 0xE0 { 3 } else { 4 }
    return if i + w <= b.Len() { w } else { b.Len() - i }
}

// Emits a CLDR currency/percent affix template into `parts`, substituting `¤` -> currency and `%` -> percentSign,
// and unquoting single-quoted CLDR literals.
EmitAffix(a: &Arena into parts, parts: mut List[NumberPart], tmpl: str, curr_str: str, pct_str: str, minus_str: str, src: PartSource): OutOfMemory!void {
    b := tmpl.AsBytes()
    var lit := Text.New(a)
    var i := 0
    for i < b.Len() {
        c := b[i]
        if c == b'\'' {
            if i + 1 < b.Len() && b[i + 1] == b'\'' {
                try lit.Push("'")
                i += 2
            } else {
                i += 1
                for i < b.Len() && b[i] != b'\'' {
                    w := Utf8StepNum(b, i)
                    try lit.Push(tmpl[i..i + w])
                    i += w
                }
                if i < b.Len() {
                    i += 1
                }
            }
            continue
        }
        // UTF-8 currency placeholder '¤' is 0xC2 0xA4.
        if c == 0xC2 && i + 1 < b.Len() && b[i + 1] == 0xA4 {
            if lit.Len() > 0 {
                try parts.Push(NumberPart(kind: PartKind.Literal, value: lit.Done(), source: src))
                lit = Text.New(a)
            }
            if curr_str.Len() > 0 {
                try parts.Push(NumberPart(kind: PartKind.Currency, value: try a.Dup(curr_str), source: src))
            }
            i += 2
            continue
        }
        if c == b'%' {
            if lit.Len() > 0 {
                try parts.Push(NumberPart(kind: PartKind.Literal, value: lit.Done(), source: src))
                lit = Text.New(a)
            }
            try parts.Push(NumberPart(kind: PartKind.PercentSign, value: try a.Dup(pct_str), source: src))
            i += 1
            continue
        }
        if c == b'-' {
            if lit.Len() > 0 {
                try parts.Push(NumberPart(kind: PartKind.Literal, value: lit.Done(), source: src))
                lit = Text.New(a)
            }
            try parts.Push(NumberPart(kind: PartKind.MinusSign, value: try a.Dup(minus_str), source: src))
            i += 1
            continue
        }
        w := Utf8StepNum(b, i)
        try lit.Push(tmpl[i..i + w])
        i += w
    }
    if lit.Len() > 0 {
        try parts.Push(NumberPart(kind: PartKind.Literal, value: lit.Done(), source: src))
    }
}

DecideSign(sd: SignDisplay, neg: bool, zero: bool): int {
    return match sd {
        .Never { 0 }
        .Auto { if neg { -1 } else { 0 } }
        .Negative { if neg && !zero { -1 } else { 0 } }
        .Always { if neg { -1 } else { 1 } }
        .ExceptZero { if zero { 0 } else if neg { -1 } else { 1 } }
    }
}

// Formats the core numeric body (sign + integer with grouping + decimal + fraction + optional exponent)
// into `parts`, returning the plain ASCII decimal string (for plural selection) and compact pattern info.
NumberFormat.FormatCoreParts(
    &self,
    a: &Arena into parts,
    parts: mut List[NumberPart],
    val_in: DecVal,
    src: PartSource,
): OutOfMemory!(cat: plural.PluralCategory, compact_pat: str, is_neg: bool) from a {
    var val := val_in
    // Handle NaN and Infinity immediately.
    if val.kind == DecKind.NaN {
        try parts.Push(NumberPart(kind: PartKind.Nan, value: try a.Dup(self.syms.nan), source: src))
        return (cat: plural.PluralCategory.Other, compact_pat: "", is_neg: false)
    }
    if val.kind == DecKind.Infinity {
        sgn := DecideSign(self.opts.sign_display, val.neg, false)
        if sgn < 0 {
            try parts.Push(NumberPart(kind: PartKind.MinusSign, value: try a.Dup(self.syms.minus), source: src))
        } else if sgn > 0 {
            try parts.Push(NumberPart(kind: PartKind.PlusSign, value: try a.Dup(self.syms.plus), source: src))
        }
        try parts.Push(NumberPart(kind: PartKind.Infinity, value: try a.Dup(self.syms.inf), source: src))
        return (cat: plural.PluralCategory.Other, compact_pat: "", is_neg: val.neg)
    }

    // Percent multiplies by 100 before rounding.
    if self.opts.style == NumberStyle.Percent {
        val.ScalePow10(2)
    }

    var sci_exp := 0
    var has_exp := false
    var compact_pat := ""
    var compact_pow := 0

    if self.opts.notation == Notation.Scientific || self.opts.notation == Notation.Engineering {
        has_exp = true
        if !val.IsZero() {
            raw_exp := val.dec_pos - 1
            if self.opts.notation == Notation.Engineering {
                var rem := raw_exp % 3
                if rem < 0 {
                    rem += 3
                }
                sci_exp = raw_exp - rem
            } else {
                sci_exp = raw_exp
            }
            val.ScalePow10(-sci_exp)
        }
    } else if self.opts.notation == Notation.Compact && !val.IsZero() {
        mag_exp := val.dec_pos - 1
        if mag_exp >= 3 {
            is_long := self.opts.compact_display == CompactDisplay.Long
            var try_pow := if mag_exp > 15 { 15 } else { mag_exp }
            var found_c := false
            var c_zeros := 1
            for try_pow >= 3 {
                if ce := LookupCompact(self.prov, self.locale_idx, is_long, try_pow, 5) {
                    compact_pow = try_pow
                    c_zeros = ce.zeros
                    compact_pat = ce.pat
                    found_c = true
                    break
                }
                try_pow -= 1
            }
            if found_c {
                shift := compact_pow - (c_zeros - 1)
                val.ScalePow10(-shift)
            }
        }
    }

    // Apply ECMA-402 v3 rounding.
    rounded := val.ApplyRounding(
        self.opts.use_frac_digits, self.opts.min_frac_digits, self.opts.max_frac_digits,
        self.opts.use_sig_digits, self.opts.min_sig_digits, self.opts.max_sig_digits,
        self.opts.rounding_increment, self.opts.rounding_mode,
        self.opts.rounding_priority, self.opts.trailing_zero_display,
    )

    // Handle scientific carry (e.g. 9.999 -> 10.0 -> 1.0E1).
    var final_val := rounded
    if has_exp && !final_val.IsZero() {
        if self.opts.notation == Notation.Scientific && final_val.dec_pos > 1 {
            sci_exp += final_val.dec_pos - 1
            final_val.ScalePow10(-(final_val.dec_pos - 1))
        } else if self.opts.notation == Notation.Engineering && final_val.dec_pos > 3 {
            sci_exp += 3
            final_val.ScalePow10(-3)
        }
    }

    // Re-select plural-sensitive compact pattern after rounding.
    raw_dec := try final_val.RawDecimalStr(a, self.opts.min_int_digits)
    pr := plural.PluralRules.New(self.prov, self.lang, plural.PluralType.Cardinal)
    cat := pr.SelectDecimal(raw_dec)
    if compact_pow >= 3 {
        is_long := self.opts.compact_display == CompactDisplay.Long
        if ce := LookupCompact(self.prov, self.locale_idx, is_long, compact_pow, cat.Code()) {
            compact_pat = ce.pat
        }
    }

    is_zero := final_val.IsZero()
    sgn := DecideSign(self.opts.sign_display, final_val.neg, is_zero)
    use_acct_neg := self.opts.style == NumberStyle.Currency && self.opts.currency_sign == CurrencySign.Accounting && sgn < 0

    // Currency / Percent prefix.
    var curr_str := ""
    if self.opts.style == NumberStyle.Currency {
        curr_str = LookupCurrencyDisplay(self.prov, self.locale_idx, self.opts.currency, self.opts.currency_display, cat)
    }

    if self.opts.style == NumberStyle.Currency && self.opts.currency_display != CurrencyDisplay.Name {
        cpat := if self.opts.currency_sign == CurrencySign.Accounting { self.curr_acct } else { self.curr_std }
        sp := SplitSubpattern(cpat, sgn < 0)
        if use_acct_neg && sp.has_neg_sub {
            try EmitAffix(a, parts, sp.prefix, curr_str, self.syms.percent, self.syms.minus, src)
        } else {
            if sgn < 0 {
                try parts.Push(NumberPart(kind: PartKind.MinusSign, value: try a.Dup(self.syms.minus), source: src))
            } else if sgn > 0 {
                try parts.Push(NumberPart(kind: PartKind.PlusSign, value: try a.Dup(self.syms.plus), source: src))
            }
            try EmitAffix(a, parts, sp.prefix, curr_str, self.syms.percent, self.syms.minus, src)
        }
    } else {
        if sgn < 0 {
            try parts.Push(NumberPart(kind: PartKind.MinusSign, value: try a.Dup(self.syms.minus), source: src))
        } else if sgn > 0 {
            try parts.Push(NumberPart(kind: PartKind.PlusSign, value: try a.Dup(self.syms.plus), source: src))
        }
        if self.opts.style == NumberStyle.Percent {
            sp := SplitSubpattern(self.pct_pat, false)
            if sp.prefix.Len() > 0 {
                try EmitAffix(a, parts, sp.prefix, "", self.syms.percent, self.syms.minus, src)
            }
        }
    }

    // Split raw_dec into integer and fraction substrings.
    rb := raw_dec.AsBytes()
    var dot := rb.Len()
    for i in 0..rb.Len() {
        if rb[i] == b'.' {
            dot = i
            break
        }
    }
    int_ascii := raw_dec[0..dot]
    frac_ascii := if dot < rb.Len() { raw_dec[dot + 1..rb.Len()] } else { "" }

    // Decide whether to apply grouping separators.
    do_group := match self.opts.use_grouping {
        .False { false }
        .Always { int_ascii.Len() > self.primary_group }
        .Min2 { int_ascii.Len() >= self.primary_group + 2 }
        .Auto {
            if self.opts.notation == Notation.Compact {
                int_ascii.Len() >= self.primary_group + 2
            } else {
                int_ascii.Len() >= self.primary_group + self.min_grouping
            }
        }
    }

    if !do_group {
        int_tr := try TransliterateDigits(a, self.prov, self.ns, int_ascii)
        try parts.Push(NumberPart(kind: PartKind.Integer, value: int_tr, source: src))
    } else {
        // Compute group break positions from right to left (primary, then secondary...).
        n_int := int_ascii.Len()
        var breaks: [64]int = [0; 64]
        var bcnt := 0
        var rem := n_int - self.primary_group
        for rem > 0 && bcnt < 64 {
            breaks[bcnt] = rem
            bcnt += 1
            rem -= self.secondary_group
        }
        var prev := 0
        var bi := bcnt - 1
        for bi >= 0 {
            pos := breaks[bi]
            seg := try TransliterateDigits(a, self.prov, self.ns, int_ascii[prev..pos])
            try parts.Push(NumberPart(kind: PartKind.Integer, value: seg, source: src))
            try parts.Push(NumberPart(kind: PartKind.Group, value: try a.Dup(self.syms.group), source: src))
            prev = pos
            bi -= 1
        }
        tail := try TransliterateDigits(a, self.prov, self.ns, int_ascii[prev..n_int])
        try parts.Push(NumberPart(kind: PartKind.Integer, value: tail, source: src))
    }

    if frac_ascii.Len() > 0 {
        try parts.Push(NumberPart(kind: PartKind.Decimal, value: try a.Dup(self.syms.decimal), source: src))
        frac_tr := try TransliterateDigits(a, self.prov, self.ns, frac_ascii)
        try parts.Push(NumberPart(kind: PartKind.Fraction, value: frac_tr, source: src))
    }

    // Scientific / Engineering exponent.
    if has_exp {
        try parts.Push(NumberPart(kind: PartKind.ExponentSeparator, value: try a.Dup(self.syms.exp), source: src))
        var abs_e := sci_exp
        if sci_exp < 0 {
            try parts.Push(NumberPart(kind: PartKind.ExponentMinusSign, value: try a.Dup(self.syms.minus), source: src))
            abs_e = -sci_exp
        }
        edec := DecVal.FromI64(i64(abs_e))
        estr := try edec.RawDecimalStr(a, 1)
        etr := try TransliterateDigits(a, self.prov, self.ns, estr)
        try parts.Push(NumberPart(kind: PartKind.ExponentInteger, value: etr, source: src))
    }

    // Compact suffix (or prefix handled via compact_pat text outside 0s).
    if compact_pat.Len() > 0 {
        cb := compact_pat.AsBytes()
        var first0 := -1
        var last0 := -1
        for i in 0..cb.Len() {
            if cb[i] == b'0' {
                if first0 < 0 { first0 = i }
                last0 = i
            }
        }
        if last0 >= 0 && last0 + 1 < cb.Len() {
            suf := compact_pat[last0 + 1..cb.Len()]
            // Split leading whitespace (space or NBSP 0xC2 0xA0) as Literal, rest as Compact.
            sb := suf.AsBytes()
            var ws_end := 0
            for ws_end < sb.Len() {
                if sb[ws_end] == b' ' {
                    ws_end += 1
                } else if sb[ws_end] == 0xC2 && ws_end + 1 < sb.Len() && sb[ws_end + 1] == 0xA0 {
                    ws_end += 2
                } else {
                    break
                }
            }
            if ws_end > 0 {
                try parts.Push(NumberPart(kind: PartKind.Literal, value: try a.Dup(suf[0..ws_end]), source: src))
            }
            if ws_end < sb.Len() {
                // Unquote single quotes if present.
                var ct := Text.New(a)
                var k := ws_end
                for k < sb.Len() {
                    w := Utf8StepNum(sb, k)
                    if sb[k] != b'\'' {
                        try ct.Push(suf[k..k + w])
                    }
                    k += w
                }
                if ct.Len() > 0 {
                    try parts.Push(NumberPart(kind: PartKind.Compact, value: ct.Done(), source: src))
                }
            }
        }
    }

    // Currency / Percent suffix.
    if self.opts.style == NumberStyle.Currency {
        if self.opts.currency_display == CurrencyDisplay.Name {
            try parts.Push(NumberPart(kind: PartKind.Literal, value: " ", source: src))
            try parts.Push(NumberPart(kind: PartKind.Currency, value: try a.Dup(curr_str), source: src))
        } else {
            cpat := if self.opts.currency_sign == CurrencySign.Accounting { self.curr_acct } else { self.curr_std }
            sp := SplitSubpattern(cpat, use_acct_neg)
            if sp.suffix.Len() > 0 {
                try EmitAffix(a, parts, sp.suffix, curr_str, self.syms.percent, self.syms.minus, src)
            }
        }
    } else if self.opts.style == NumberStyle.Percent {
        sp := SplitSubpattern(self.pct_pat, false)
        if sp.suffix.Len() > 0 {
            try EmitAffix(a, parts, sp.suffix, "", self.syms.percent, self.syms.minus, src)
        }
    }

    return (cat: cat, compact_pat: try a.Dup(compact_pat), is_neg: final_val.neg)
}

// Wraps formatted numeric parts in a CLDR unit pattern (supporting simple and `-per-` compound units).
NumberFormat.WrapUnitParts(
    &self,
    a: &Arena into a,
    core: []NumberPart into a,
    cat: plural.PluralCategory,
    src: PartSource,
): OutOfMemory![]NumberPart from a, core {
    unit := self.opts.unit
    ub := unit.AsBytes()
    // Detect compound unit `<num>-per-<den>` (e.g. "kilometer-per-hour").
    var per_pos := -1
    if ub.Len() > 5 {
        for i in 0..ub.Len() - 4 {
            if ub[i] == b'-' && ub[i + 1] == b'p' && ub[i + 2] == b'e' && ub[i + 3] == b'r' && ub[i + 4] == b'-' {
                per_pos = i
                break
            }
        }
    }
    var pat := ""
    var per_suffix := ""
    if per_pos > 0 {
        num_u := unit[0..per_pos]
        den_u := unit[per_pos + 5..ub.Len()]
        pat = LookupUnitPattern(self.prov, self.locale_idx, num_u, self.opts.unit_display, cat.Code())
        per_suffix = LookupUnitPerPattern(self.prov, self.locale_idx, den_u, self.opts.unit_display)
        if per_suffix.Len() == 0 {
            den_pat := LookupUnitPattern(self.prov, self.locale_idx, den_u, self.opts.unit_display, 1)
            if den_pat.Len() > 0 {
                // Strip "{0}" and leading space from denominator pattern.
                var dt := Text.New(a)
                try dt.Push("{0}/")
                db := den_pat.AsBytes()
                var k := 0
                for k < db.Len() {
                    if k + 2 < db.Len() && db[k] == b'{' && db[k + 1] == b'0' && db[k + 2] == b'}' {
                        k += 3
                        if k < db.Len() && db[k] == b' ' {
                            k += 1
                        }
                        continue
                    }
                    w := Utf8StepNum(db, k)
                    try dt.Push(den_pat[k..k + w])
                    k += w
                }
                per_suffix = dt.Done()
            }
        }
    } else {
        pat = LookupUnitPattern(self.prov, self.locale_idx, unit, self.opts.unit_display, cat.Code())
    }
    if pat.Len() == 0 {
        var out := List[NumberPart].New(a)
        for p in core {
            try out.Push(p)
        }
        try out.Push(NumberPart(kind: PartKind.Literal, value: " ", source: src))
        try out.Push(NumberPart(kind: PartKind.Unit, value: try a.Dup(unit), source: src))
        return out.Done()[..]
    }

    var out := List[NumberPart].New(a)
    try ApplyUnitTemplate(a, mut out, pat, core, src)
    if per_suffix.Len() > 0 {
        // Wrap current parts into per_suffix's `{0}`.
        cur_parts := out.Done()[..]
        var out2 := List[NumberPart].New(a)
        try ApplyUnitTemplate(a, mut out2, per_suffix, cur_parts, src)
        return out2.Done()[..]
    }
    return out.Done()[..]
}

ApplyUnitTemplate(a: &Arena into out, out: mut List[NumberPart], pat: str, core: []NumberPart into out, src: PartSource): OutOfMemory!void {
    pb := pat.AsBytes()
    var ph := -1
    for i in 0..pb.Len() - 2 {
        if pb[i] == b'{' && pb[i + 1] == b'0' && pb[i + 2] == b'}' {
            ph = i
            break
        }
    }
    if ph < 0 {
        for p in core {
            try out.Push(NumberPart(kind: p.kind, value: try a.Dup(p.value), source: p.source))
        }
        return
    }
    if ph > 0 {
        try PushUnitAffix(a, out, pat[0..ph], src)
    }
    for p in core {
        try out.Push(NumberPart(kind: p.kind, value: try a.Dup(p.value), source: p.source))
    }
    if ph + 3 < pb.Len() {
        try PushUnitAffix(a, out, pat[ph + 3..pb.Len()], src)
    }
}

PushUnitAffix(a: &Arena into out, out: mut List[NumberPart], s: str, src: PartSource): OutOfMemory!void {
    b := s.AsBytes()
    var lead := 0
    for lead < b.Len() {
        if b[lead] == b' ' {
            lead += 1
        } else if b[lead] == 0xC2 && lead + 1 < b.Len() && b[lead + 1] == 0xA0 {
            lead += 2
        } else {
            break
        }
    }
    var tail := b.Len()
    for tail > lead {
        if b[tail - 1] == b' ' {
            tail -= 1
        } else if tail - 2 >= lead && b[tail - 2] == 0xC2 && b[tail - 1] == 0xA0 {
            tail -= 2
        } else {
            break
        }
    }
    if lead > 0 {
        try out.Push(NumberPart(kind: PartKind.Literal, value: try a.Dup(s[0..lead]), source: src))
    }
    if tail > lead {
        try out.Push(NumberPart(kind: PartKind.Unit, value: try a.Dup(s[lead..tail]), source: src))
    }
    if tail < b.Len() {
        try out.Push(NumberPart(kind: PartKind.Literal, value: try a.Dup(s[tail..b.Len()]), source: src))
    }
}

/// Formats a `DecVal` into structured `NumberPart` tokens (`formatToParts`).
export NumberFormat.FormatToParts(&self, a: &Arena into a, val: DecVal): OutOfMemory![]NumberPart from a {
    return try self.FormatPartsWithSource(a, val, PartSource.Shared)
}

NumberFormat.FormatPartsWithSource(&self, a: &Arena into a, val: DecVal, src: PartSource): OutOfMemory![]NumberPart from a {
    var core := List[NumberPart].New(a)
    meta := try self.FormatCoreParts(a, mut core, val, src)
    core_slice := core.Done()[..]
    if self.opts.style == NumberStyle.Unit && self.opts.unit.Len() > 0 && val.kind == DecKind.Finite {
        return try self.WrapUnitParts(a, core_slice, meta.cat, src)
    }
    return core_slice
}

JoinParts(a: &Arena, parts: []NumberPart): OutOfMemory!str from a {
    var t := Text.New(a)
    for p in parts {
        try t.Push(p.value)
    }
    return t.Done()
}

/// Formats an exact `DecVal` into a localized string.
export NumberFormat.FormatDecimal(&self, a: &Arena into a, val: DecVal): OutOfMemory!str from a {
    parts := try self.FormatToParts(a, val)
    return try JoinParts(a, parts)
}

/// Formats an IEEE-754 `f64` into a localized string.
export NumberFormat.FormatF64(&self, a: &Arena into a, x: f64): OutOfMemory!str from a {
    return try self.FormatDecimal(a, DecVal.FromF64(x))
}

/// Formats an IEEE-754 `f64` into structured `NumberPart` tokens.
export NumberFormat.FormatF64ToParts(&self, a: &Arena into a, x: f64): OutOfMemory![]NumberPart from a {
    return try self.FormatToParts(a, DecVal.FromF64(x))
}

/// Formats a signed 64-bit integer into a localized string.
export NumberFormat.FormatI64(&self, a: &Arena into a, n: i64): OutOfMemory!str from a {
    return try self.FormatDecimal(a, DecVal.FromI64(n))
}

/// Formats a signed 64-bit integer into structured `NumberPart` tokens.
export NumberFormat.FormatI64ToParts(&self, a: &Arena into a, n: i64): OutOfMemory![]NumberPart from a {
    return try self.FormatToParts(a, DecVal.FromI64(n))
}

/// ECMA-402 `Intl.NumberFormat.prototype.formatRangeToParts(start, end)`.
export NumberFormat.FormatRangeToParts(&self, a: &Arena into a, start: DecVal, end: DecVal): OutOfMemory![]NumberPart from a {
    p1 := try self.FormatPartsWithSource(a, start, PartSource.StartRange)
    p2 := try self.FormatPartsWithSource(a, end, PartSource.EndRange)
    s1 := try JoinParts(a, p1)
    s2 := try JoinParts(a, p2)
    if s1 == s2 {
        // Collapse to approximatelySign + shared parts per ECMA-402 FormatNumericRangeToParts.
        var out := List[NumberPart].New(a)
        try out.Push(NumberPart(kind: PartKind.ApproximatelySign, value: try a.Dup(self.syms.approx), source: PartSource.Shared))
        for p in p1 {
            try out.Push(NumberPart(kind: p.kind, value: p.value, source: PartSource.Shared))
        }
        return out.Done()[..]
    }
    var out := List[NumberPart].New(a)
    rpat := self.range_pat
    rb := rpat.AsBytes()
    var i := 0
    for i < rb.Len() {
        if i + 2 < rb.Len() && rb[i] == b'{' && rb[i + 1] == b'0' && rb[i + 2] == b'}' {
            for p in p1 {
                try out.Push(p)
            }
            i += 3
            continue
        }
        if i + 2 < rb.Len() && rb[i] == b'{' && rb[i + 1] == b'1' && rb[i + 2] == b'}' {
            for p in p2 {
                try out.Push(p)
            }
            i += 3
            continue
        }
        lit_start := i
        for i < rb.Len() {
            if i + 2 < rb.Len() && rb[i] == b'{' && (rb[i + 1] == b'0' || rb[i + 1] == b'1') && rb[i + 2] == b'}' {
                break
            }
            i += 1
        }
        try out.Push(NumberPart(kind: PartKind.Literal, value: try a.Dup(rpat[lit_start..i]), source: PartSource.Shared))
    }
    return out.Done()[..]
}

/// ECMA-402 `Intl.NumberFormat.prototype.formatRange(start, end)` on `DecVal`.
export NumberFormat.FormatRange(&self, a: &Arena into a, start: DecVal, end: DecVal): OutOfMemory!str from a {
    parts := try self.FormatRangeToParts(a, start, end)
    return try JoinParts(a, parts)
}

/// Convenience: `formatRange` on `f64` values.
export NumberFormat.FormatF64Range(&self, a: &Arena into a, start: f64, end: f64): OutOfMemory!str from a {
    return try self.FormatRange(a, DecVal.FromF64(start), DecVal.FromF64(end))
}

/// Convenience: `formatRangeToParts` on `f64` values.
export NumberFormat.FormatF64RangeToParts(&self, a: &Arena into a, start: f64, end: f64): OutOfMemory![]NumberPart from a {
    return try self.FormatRangeToParts(a, DecVal.FromF64(start), DecVal.FromF64(end))
}
