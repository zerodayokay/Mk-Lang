// Why: ECMA-402 Intl.DurationFormat formats durations spanning years through
// nanoseconds across long, short, narrow, and digital styles (including
// fractional seconds in digital/numeric mode and locale list joining).
//
// What: Duration, DurationStyle, FieldStyle, DisplayMode, DurationOptions,
// DurationPart, DurationFormat (New, Format, FormatToParts).
//
// How: formats each displayed unit via number.NumberFormat (unit or decimal
// style), merges sub-second fields when styled as numeric/fractional, joins
// digital h:m:s with the locale's digital time separator from UNIT, and joins
// non-digital units with list.ListFormat(Unit, ...).

import blob
import list
import locale
import number

/// ECMA-402 `Duration` record (all 10 Temporal duration fields).
export struct Duration {
    export years: i64
    export months: i64
    export weeks: i64
    export days: i64
    export hours: i64
    export minutes: i64
    export seconds: i64
    export milliseconds: i64
    export microseconds: i64
    export nanoseconds: i64
}

/// Returns an all-zero `Duration`.
export Duration.Zero(): Duration {
    return Zero[Duration]()
}

/// Top-level `Intl.DurationFormat` `style`.
export enum DurationStyle {
    Long
    Short
    Narrow
    Digital
}

/// Per-unit field style (`Long`, `Short`, `Narrow`, `Numeric`, `TwoDigit`).
export enum FieldStyle {
    Default
    Long
    Short
    Narrow
    Numeric
    TwoDigit
}

/// Per-unit display policy (`Auto` hides zero fields, `Always` shows them).
export enum DisplayMode {
    Default
    Auto
    Always
}

/// Full options configuring `Intl.DurationFormat`.
export plain view struct DurationOptions {
    export style: DurationStyle
    export numbering_system: str
    export fractional_digits: int // -1 = omitted (auto), 0..9 = explicit
    export years: FieldStyle
    export years_display: DisplayMode
    export months: FieldStyle
    export months_display: DisplayMode
    export weeks: FieldStyle
    export weeks_display: DisplayMode
    export days: FieldStyle
    export days_display: DisplayMode
    export hours: FieldStyle
    export hours_display: DisplayMode
    export minutes: FieldStyle
    export minutes_display: DisplayMode
    export seconds: FieldStyle
    export seconds_display: DisplayMode
    export milliseconds: FieldStyle
    export milliseconds_display: DisplayMode
    export microseconds: FieldStyle
    export microseconds_display: DisplayMode
    export nanoseconds: FieldStyle
    export nanoseconds_display: DisplayMode
}

/// Returns default `DurationOptions` (`Short` style, auto field display).
export DurationOptions.Default(): DurationOptions {
    return DurationOptions(
        style: DurationStyle.Short,
        numbering_system: "",
        fractional_digits: -1,
        ..zero
    )
}

/// One part emitted by `DurationFormat.FormatToParts`.
export plain view struct DurationPart {
    export kind: number.PartKind
    export value: str
    /// Singular unit name (e.g. `"hour"`, `"minute"`, `"second"`) or `""` for separator literals.
    export unit: str
}

/// Resolved ECMA-402 `Intl.DurationFormat`.
export plain view struct DurationFormat {
    prov: &blob.Provider
    res: locale.ResolvedLocale
    opts: DurationOptions
    digital_sep: str
}

LookupDigitalSep(p: &blob.Provider, start_idx: int): str from p {
    if p.unit_sec.Len() < p.LocaleCount() * 4 {
        return ":"
    }
    var cur := start_idx
    for cur >= 0 {
        roff := int(blob.U32(p.unit_sec, cur * 4))
        if roff != 0 && roff + 8 <= p.unit_sec.Len() {
            sep := p.Str(blob.U32(p.unit_sec, roff + 4))
            if sep.Len() > 0 {
                return sep
            }
        }
        cur = p.ParentOf(cur)
    }
    return ":"
}

/// Constructs a `DurationFormat` for `res` and `opts`.
export DurationFormat.New(
    p: &blob.Provider,
    res: &locale.ResolvedLocale,
    opts: DurationOptions,
): DurationFormat from p, res, opts {
    sep := LookupDigitalSep(p, res.locale_idx)
    return DurationFormat(prov: p, res: *res, opts, digital_sep: sep)
}

ResolveFieldStyle(base: DurationStyle, fs: FieldStyle, is_hms: bool, is_subsec: bool): FieldStyle {
    if fs != FieldStyle.Default {
        return fs
    }
    return match base {
        .Long { FieldStyle.Long }
        .Short { FieldStyle.Short }
        .Narrow { FieldStyle.Narrow }
        .Digital {
            if is_hms {
                FieldStyle.Numeric
            } else if is_subsec {
                FieldStyle.Numeric
            } else {
                FieldStyle.Short
            }
        }
    }
}

ResolveDisplay(base: DurationStyle, dm: DisplayMode, is_hms: bool): bool {
    // Returns true when display is Always.
    if dm == DisplayMode.Always {
        return true
    }
    if dm == DisplayMode.Auto {
        return false
    }
    return base == DurationStyle.Digital && is_hms
}

FieldToUnitDisplay(fs: FieldStyle): number.UnitDisplay {
    return match fs {
        .Long { number.UnitDisplay.Long }
        .Narrow { number.UnitDisplay.Narrow }
        _ { number.UnitDisplay.Short }
    }
}

FormatUnitFieldParts(
    df: &DurationFormat,
    a: &Arena into a,
    val: number.DecVal,
    unit_name: str,
    fs: FieldStyle,
): OutOfMemory![]DurationPart from a {
    var nopts := number.NumberOptions.Default()
    nopts.style = number.NumberStyle.Unit
    nopts.unit = unit_name
    nopts.unit_display = FieldToUnitDisplay(fs)
    nopts.numbering_system = df.opts.numbering_system
    nf := number.NumberFormat.New(df.prov, &df.res, nopts)
    nparts := try nf.FormatToParts(a, val)
    u_copy := try a.Dup(unit_name)
    var out := List[DurationPart].New(a)
    for p in nparts {
        try out.Push(DurationPart(kind: p.kind, value: p.value, unit: u_copy))
    }
    return out.Done()[..]
}

FormatNumericFieldParts(
    df: &DurationFormat,
    a: &Arena into a,
    val: number.DecVal,
    unit_name: str,
    two_digit: bool,
    min_frac: int,
    max_frac: int,
): OutOfMemory![]DurationPart from a {
    var nopts := number.NumberOptions.Default()
    nopts.style = number.NumberStyle.Decimal
    nopts.numbering_system = df.opts.numbering_system
    nopts.use_grouping = number.UseGrouping.False
    nopts.min_int_digits = if two_digit { 2 } else { 1 }
    nopts.use_frac_digits = true
    nopts.min_frac_digits = min_frac
    nopts.max_frac_digits = max_frac
    nopts.rounding_mode = number.RoundingMode.Trunc
    nf := number.NumberFormat.New(df.prov, &df.res, nopts)
    nparts := try nf.FormatToParts(a, val)
    u_copy := try a.Dup(unit_name)
    var out := List[DurationPart].New(a)
    for p in nparts {
        try out.Push(DurationPart(kind: p.kind, value: p.value, unit: u_copy))
    }
    return out.Done()[..]
}

// A signed minimum has no positive i64 counterpart.
Magnitude(v: i64): u64 {
    return if v < 0 { u64(0) -% Trunc[u64](v) } else { Trunc[u64](v) }
}

// Carry groups of a thousand before combining units. Each carry adds at
// most 1/999 of 2^63 to the next field, so even four minimum i64 fields
// fit in u64 at every step. The remaining nine digits fit in one word.
DecimalSeconds(d: Duration): number.DecVal {
    ns := Magnitude(d.nanoseconds)
    us := Magnitude(d.microseconds) + ns / 1000
    ms := Magnitude(d.milliseconds) + us / 1000
    sec := Magnitude(d.seconds) + ms / 1000
    var tail := (ms % 1000) * 1_000_000 + (us % 1000) * 1000 + ns % 1000
    if sec == 0 {
        var f := number.DecVal.FromU64(tail)
        f.ScalePow10(-9)
        return f
    }
    var val := number.DecVal.FromU64(sec)
    if tail != 0 {
        // FromU64 leaves zeros past the last significant digit. Keep the
        // full integer width even for a value such as 10.000000001.
        val.len = val.dec_pos + 9
        for i in 0..9 {
            val.digits[val.len - 1 - i] = Trunc[u8](tail % 10)
            tail /= 10
        }
        val.TrimTrailing()
    }
    return val
}

/// Formats `dur` into structured `DurationPart` tokens (`formatToParts`).
/// Every field can span the full i64 range. Digital seconds carry excess
/// subsecond units before truncating to the requested number of digits.
export DurationFormat.FormatToParts(
    &self,
    a: &Arena into a,
    dur: Duration,
): OutOfMemory![]DurationPart from a {
    // Detect overall sign: ECMA-402 prints a single leading minus sign on the first displayed field.
    is_neg := dur.years < 0 || dur.months < 0 || dur.weeks < 0 || dur.days < 0 ||
        dur.hours < 0 || dur.minutes < 0 || dur.seconds < 0 ||
        dur.milliseconds < 0 || dur.microseconds < 0 || dur.nanoseconds < 0

    vals: [10]i64 = [
        dur.years, dur.months, dur.weeks, dur.days, dur.hours,
        dur.minutes, dur.seconds, dur.milliseconds, dur.microseconds, dur.nanoseconds,
    ]
    names: [10]str = [
        "year", "month", "week", "day", "hour",
        "minute", "second", "millisecond", "microsecond", "nanosecond",
    ]
    raw_fs: [10]FieldStyle = [
        self.opts.years, self.opts.months, self.opts.weeks, self.opts.days, self.opts.hours,
        self.opts.minutes, self.opts.seconds, self.opts.milliseconds, self.opts.microseconds, self.opts.nanoseconds,
    ]
    raw_dm: [10]DisplayMode = [
        self.opts.years_display, self.opts.months_display, self.opts.weeks_display, self.opts.days_display,
        self.opts.hours_display, self.opts.minutes_display, self.opts.seconds_display,
        self.opts.milliseconds_display, self.opts.microseconds_display, self.opts.nanoseconds_display,
    ]

    var fstyles: [10]FieldStyle = [FieldStyle.Short; 10]
    var always: [10]bool = [false; 10]
    for i in 0..10 {
        fstyles[i] = ResolveFieldStyle(self.opts.style, raw_fs[i], i >= 4 && i <= 6, i >= 7)
        always[i] = ResolveDisplay(self.opts.style, raw_dm[i], i >= 4 && i <= 6)
    }
    // Digital style shows hours if non-zero or always, minutes & seconds always in digital mode.
    if self.opts.style == DurationStyle.Digital {
        if raw_dm[4] == DisplayMode.Default && dur.hours == 0 {
            always[4] = false
        }
        if raw_dm[5] == DisplayMode.Default {
            always[5] = true
        }
        if raw_dm[6] == DisplayMode.Default {
            always[6] = true
        }
    }

    // Collect rendered unit groups (each group becomes one element for ListFormat, with digital h:m:s fused into one group).
    var groups := List[[]DurationPart].New(a)
    var digital_buf := List[DurationPart].New(a)
    var in_digital := false
    var sign_emitted := false

    var i := 0
    for i < 10 {
        fs := fstyles[i]
        is_num_style := fs == FieldStyle.Numeric || fs == FieldStyle.TwoDigit

        // Check if sub-second fields merge as fractional digits onto seconds (i == 6) or ms/us.
        if i == 6 && (fstyles[7] == FieldStyle.Numeric || fstyles[7] == FieldStyle.TwoDigit) {
            var dec := DecimalSeconds(dur)
            if !dec.IsZero() || always[6] || in_digital {
                if is_neg && !sign_emitted {
                    dec.neg = true
                    sign_emitted = true
                }
                min_f := if self.opts.fractional_digits >= 0 { self.opts.fractional_digits } else { 0 }
                max_f := if self.opts.fractional_digits >= 0 { self.opts.fractional_digits } else { 9 }
                two_d := fs == FieldStyle.TwoDigit || (in_digital && self.opts.style == DurationStyle.Digital)
                sec_parts := try FormatNumericFieldParts(
                    self,
                    a,
                    dec,
                    "second",
                    two_d,
                    min_f,
                    max_f,
                )
                if in_digital {
                    try digital_buf.Push(DurationPart(
                        kind: number.PartKind.Literal,
                        value: try a.Dup(self.digital_sep),
                        unit: "",
                    ))
                    for p in sec_parts {
                        try digital_buf.Push(p)
                    }
                    try groups.Push(digital_buf.Done()[..])
                    digital_buf = List[DurationPart].New(a)
                    in_digital = false
                } else {
                    try groups.Push(sec_parts)
                }
            } else if in_digital {
                try groups.Push(digital_buf.Done()[..])
                digital_buf = List[DurationPart].New(a)
                in_digital = false
            }
            i = 10
            break
        }

        v := vals[i]
        show := v != 0 || always[i] || (in_digital && i <= 6 && is_num_style)
        if !show {
            i += 1
            continue
        }

        var sv := number.DecVal.FromI64(v)
        sv.neg = is_neg && !sign_emitted
        sign_emitted = true
        if is_num_style && i >= 4 && i <= 6 {
            two_d := fs == FieldStyle.TwoDigit || (in_digital && (i == 5 || i == 6))
            parts := try FormatNumericFieldParts(
                self,
                a,
                sv,
                names[i],
                two_d,
                0,
                0,
            )
            if in_digital {
                try digital_buf.Push(DurationPart(
                    kind: number.PartKind.Literal,
                    value: try a.Dup(self.digital_sep),
                    unit: "",
                ))
            }
            for p in parts {
                try digital_buf.Push(p)
            }
            in_digital = true
            if i == 6 {
                try groups.Push(digital_buf.Done()[..])
                digital_buf = List[DurationPart].New(a)
                in_digital = false
            }
        } else {
            if in_digital {
                try groups.Push(digital_buf.Done()[..])
                digital_buf = List[DurationPart].New(a)
                in_digital = false
            }
            parts := try FormatUnitFieldParts(self, a, sv, names[i], fs)
            try groups.Push(parts)
        }
        i += 1
    }

    if in_digital {
        try groups.Push(digital_buf.Done()[..])
    }

    gslice := groups.Done()[..]
    if gslice.Len() == 0 {
        // Fallback: format 0 of the smallest non-hidden unit (seconds by default).
        parts := try FormatUnitFieldParts(self, a, number.DecVal.FromI64(0), "second", fstyles[6])
        return parts
    }
    if gslice.Len() == 1 {
        return gslice[0]
    }

    // Join rendered unit groups using CLDR ListFormat(Unit, listStyle).
    lstyle := match self.opts.style {
        .Long { list.ListStyle.Long }
        .Narrow { list.ListStyle.Narrow }
        _ { list.ListStyle.Short }
    }
    lf := list.ListFormat.New(self.prov, &self.res, list.ListType.Unit, lstyle)
    var placeholders := List[str].New(a)
    for _ in 0..gslice.Len() {
        try placeholders.Push("X")
    }
    lparts := try lf.FormatToParts(a, placeholders.Done()[..])
    var final_parts := List[DurationPart].New(a)
    var gidx := 0
    for lp in lparts {
        if lp.kind == list.ListPartKind.Element {
            if gidx < gslice.Len() {
                for dp in gslice[gidx] {
                    try final_parts.Push(dp)
                }
                gidx += 1
            }
        } else {
            try final_parts.Push(DurationPart(
                kind: number.PartKind.Literal,
                value: lp.value,
                unit: "",
            ))
        }
    }
    return final_parts.Done()[..]
}

/// Formats `dur` into a single localized string.
export DurationFormat.Format(&self, a: &Arena into a, dur: Duration): OutOfMemory!str from a {
    parts := try self.FormatToParts(a, dur)
    var t := Text.New(a)
    for p in parts {
        try t.Push(p.value)
    }
    return t.Done()
}
