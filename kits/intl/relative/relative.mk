// Why: ECMA-402 Intl.RelativeTimeFormat formats localized relative offsets
// ("yesterday", "in 3 days", "2 hr. ago") with auto/always numeric selection,
// CLDR plural rules, and formatToParts with unit attribution.
//
// What: RelativeUnit, RelativeStyle, NumericMode, RelativePart,
// RelativeTimeFormat (New, Format, FormatToParts).
//
// How: looks up CLDR 47 dateFields tables from Provider.relt with parent
// inheritance, formats numeric values via number.NumberFormat, and selects
// past/future plural patterns via plural.PluralRules.

import blob
import locale
import number
import plural

/// Supported ECMA-402 `RelativeTimeFormat` units.
export enum RelativeUnit {
    Year
    Quarter
    Month
    Week
    Day
    Hour
    Minute
    Second
}

/// Returns the canonical singular ECMA-402 unit name string.
export RelativeUnit.Str(self): str {
    return match self {
        .Year { "year" }
        .Quarter { "quarter" }
        .Month { "month" }
        .Week { "week" }
        .Day { "day" }
        .Hour { "hour" }
        .Minute { "minute" }
        .Second { "second" }
    }
}

/// Parses singular or plural ECMA-402 relative unit names (`"day"` / `"days"`, etc.).
export ParseRelativeUnit(s: str): ?RelativeUnit {
    if s == "year" || s == "years" { return some(RelativeUnit.Year) }
    if s == "quarter" || s == "quarters" { return some(RelativeUnit.Quarter) }
    if s == "month" || s == "months" { return some(RelativeUnit.Month) }
    if s == "week" || s == "weeks" { return some(RelativeUnit.Week) }
    if s == "day" || s == "days" { return some(RelativeUnit.Day) }
    if s == "hour" || s == "hours" { return some(RelativeUnit.Hour) }
    if s == "minute" || s == "minutes" { return some(RelativeUnit.Minute) }
    if s == "second" || s == "seconds" { return some(RelativeUnit.Second) }
    return none
}

/// ECMA-402 `RelativeTimeFormat` `style`.
export enum RelativeStyle {
    Long
    Short
    Narrow
}

/// ECMA-402 `RelativeTimeFormat` `numeric`.
export enum NumericMode {
    Always
    Auto
}

/// One part emitted by `RelativeTimeFormat.FormatToParts`.
export plain view struct RelativePart {
    /// ECMA-402 part type (`"literal"`, `"integer"`, `"group"`, `"decimal"`, `"fraction"`).
    export kind: number.PartKind
    export value: str
    /// Singular unit name when the part came from the numeric value, or `""` for literals.
    export unit: str
}

/// Resolved ECMA-402 `Intl.RelativeTimeFormat`.
export plain view struct RelativeTimeFormat {
    prov: &blob.Provider
    locale_idx: int
    lang: str
    style: RelativeStyle
    numeric: NumericMode
    nf: number.NumberFormat
}

/// Constructs a `RelativeTimeFormat` for `res`, `style`, `numeric`, and optional `numbering_system`.
export RelativeTimeFormat.New(
    p: &blob.Provider,
    res: &locale.ResolvedLocale,
    style: RelativeStyle,
    numeric: NumericMode,
    numbering_system: str,
): RelativeTimeFormat from p, res, numbering_system {
    var nopts := number.NumberOptions.Default()
    nopts.numbering_system = numbering_system
    nf := number.NumberFormat.New(p, res, nopts)
    return RelativeTimeFormat(
        prov: p,
        locale_idx: res.locale_idx,
        lang: res.requested.language,
        style,
        numeric,
        nf,
    )
}

UnitIndex(u: RelativeUnit): int {
    return match u {
        .Year { 0 }
        .Quarter { 1 }
        .Month { 2 }
        .Week { 3 }
        .Day { 4 }
        .Hour { 5 }
        .Minute { 6 }
        .Second { 7 }
    }
}

StyleIndex(s: RelativeStyle): int {
    return match s {
        .Long { 0 }
        .Short { 1 }
        .Narrow { 2 }
    }
}

LookupRelSlot(
    p: &blob.Provider,
    start_idx: int,
    unit: RelativeUnit,
    style: RelativeStyle,
    field_idx: int,
): str from p {
    if p.relt.Len() < p.LocaleCount() * 4 {
        return ""
    }
    u_i := UnitIndex(unit)
    s_i := StyleIndex(style)
    // Try requested style, then fall back to Long within same locale before walking parent.
    var cur := start_idx
    for cur >= 0 {
        roff := int(blob.U32(p.relt, cur * 4))
        if roff != 0 && roff + 24 * 72 <= p.relt.Len() {
            off := roff + (u_i * 3 + s_i) * 72 + field_idx * 4
            s := p.Str(blob.U32(p.relt, off))
            if s.Len() > 0 {
                return s
            }
            if s_i != 0 {
                off_long := roff + (u_i * 3) * 72 + field_idx * 4
                sl := p.Str(blob.U32(p.relt, off_long))
                if sl.Len() > 0 {
                    return sl
                }
            }
        }
        cur = p.ParentOf(cur)
    }
    return ""
}

/// Formats relative offset `value` in `unit` into structured `RelativePart` tokens.
export RelativeTimeFormat.FormatToParts(
    &self,
    a: &Arena into a,
    value: f64,
    unit: RelativeUnit,
): OutOfMemory![]RelativePart from a {
    var out := List[RelativePart].New(a)
    // Check `numeric: "auto"` special relative words (-2, -1, 0, +1, +2).
    if self.numeric == NumericMode.Auto {
        var auto_field := -1
        if value == -2.0 {
            auto_field = 1
        } else if value == -1.0 {
            auto_field = 2
        } else if value == 0.0 {
            auto_field = 3
        } else if value == 1.0 {
            auto_field = 4
        } else if value == 2.0 {
            auto_field = 5
        }
        if auto_field >= 0 {
            word := LookupRelSlot(self.prov, self.locale_idx, unit, self.style, auto_field)
            if word.Len() > 0 {
                try out.Push(RelativePart(
                    kind: number.PartKind.Literal,
                    value: try a.Dup(word),
                    unit: "",
                ))
                return out.Done()[..]
            }
        }
    }
    // Determine past vs future (note: -0.0 is past per ECMA-402!).
    is_past := (value.Bits() >> 63) != 0
    abs_val := if value < 0.0 { -value } else { value }
    dec := number.DecVal.FromF64(abs_val)
    rounded := dec.ApplyRounding(
        true,
        0,
        3,
        false,
        1,
        21,
        1,
        number.RoundingMode.HalfExpand,
        number.RoundingPriority.Auto,
        number.TrailingZeroDisplay.Auto,
    )
    raw_dec := try rounded.RawDecimalStr(a, 1)
    pr := plural.PluralRules.New(self.prov, self.lang, plural.PluralType.Cardinal)
    cat := pr.SelectDecimal(raw_dec)

    base_slot := if is_past { 12 } else { 6 }
    var pat := LookupRelSlot(
        self.prov,
        self.locale_idx,
        unit,
        self.style,
        base_slot + int(cat.Code()),
    )
    if pat.Len() == 0 {
        pat = LookupRelSlot(self.prov, self.locale_idx, unit, self.style, base_slot + 5)
    }
    if pat.Len() == 0 {
        pat = if is_past { "{0} ago" } else { "in {0}" }
    }
    num_parts := try self.nf.FormatF64ToParts(a, abs_val)
    uname := unit.Str()
    pb := pat.AsBytes()
    var ph := -1
    for i in 0..pb.Len() - 2 {
        if pb[i] == b'{' && pb[i + 1] == b'0' && pb[i + 2] == b'}' {
            ph = i
            break
        }
    }
    if ph < 0 {
        try out.Push(RelativePart(kind: number.PartKind.Literal, value: try a.Dup(pat), unit: ""))
        return out.Done()[..]
    }
    if ph > 0 {
        try out.Push(RelativePart(
            kind: number.PartKind.Literal,
            value: try a.Dup(pat[0..ph]),
            unit: "",
        ))
    }
    for p in num_parts {
        try out.Push(RelativePart(kind: p.kind, value: p.value, unit: uname))
    }
    if ph + 3 < pb.Len() {
        try out.Push(RelativePart(
            kind: number.PartKind.Literal,
            value: try a.Dup(pat[ph + 3..pb.Len()]),
            unit: "",
        ))
    }
    return out.Done()[..]
}

/// Formats relative offset `value` in `unit` into a localized string.
export RelativeTimeFormat.Format(
    &self,
    a: &Arena into a,
    value: f64,
    unit: RelativeUnit,
): OutOfMemory!str from a {
    parts := try self.FormatToParts(a, value, unit)
    var t := Text.New(a)
    for p in parts {
        try t.Push(p.value)
    }
    return t.Done()
}
