// Why: ECMA-402 Intl.NumberFormat v3 formats decimal, percent, currency, and
// unit quantities with standard, scientific, engineering, and compact notations,
// full CLDR numbering systems, grouping rules, formatToParts, and formatRange.
//
// What: NumberStyle, Notation, CompactDisplay, CurrencyDisplay, CurrencySign,
// UnitDisplay, SignDisplay, UseGrouping, PartKind, PartSource, NumberPart,
// NumberOptions, NumberSymbols, NumberFormat.New, CurrencyFractionDigits,
// TransliterateDigits, and CLDR table lookup helpers (formatting methods live
// in number_fmt.mk).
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
        currency: "",
        unit: "",
        unit_display: UnitDisplay.Short,
        numbering_system: "",
        use_grouping: UseGrouping.Auto,
        min_int_digits: 1,
        max_frac_digits: 3,
        min_sig_digits: 1,
        max_sig_digits: 21,
        rounding_increment: 1,
        rounding_mode: RoundingMode.HalfExpand,
        ..zero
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
export NumberFormat.New(
    p: &blob.Provider,
    res: &locale.ResolvedLocale,
    opts_in: NumberOptions,
): NumberFormat from p, res, opts_in {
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
        ns,
        opts,
        syms,
        min_grouping: min_grp,
        primary_group: grp.primary,
        secondary_group: grp.secondary,
        std_dec,
        pct_pat,
        curr_std,
        curr_acct,
        sci_pat,
        range_pat,
    )
}

/// Transliterates ASCII digits `'0'..'9'` in `ascii` into the 10 UTF-8 digits
/// of numbering system `ns` from `Provider.nums` (fast no-op for `"latn"`).
export TransliterateDigits(
    a: &Arena,
    p: &blob.Provider,
    ns: str,
    ascii: str,
): OutOfMemory!str from a {
    if ns == "latn" || ns.Len() == 0 {
        return try a.Dup(ascii)
    }
    dsid := p.KvLookup(p.nums, 0, ns.AsBytes()) else return try a.Dup(ascii)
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
LookupCompact(
    p: &blob.Provider,
    start_idx: int,
    is_long: bool,
    pow10: int,
    cat: u8,
): ?(zeros: int, pat: str) from p {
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
LookupCurrencyDisplay(
    p: &blob.Provider,
    start_idx: int,
    code: str,
    disp: CurrencyDisplay,
    cat: plural.PluralCategory,
): str from p, code {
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
LookupUnitPattern(
    p: &blob.Provider,
    start_idx: int,
    unit_name: str,
    style: UnitDisplay,
    cat: u8,
): str from p {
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

LookupUnitPerPattern(
    p: &blob.Provider,
    start_idx: int,
    unit_name: str,
    style: UnitDisplay,
): str from p {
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
SplitSubpattern(
    pat: str,
    use_neg_sub: bool,
): (prefix: str, suffix: str, has_neg_sub: bool) from pat {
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
