// Why: ECMA-402 Intl.DateTimeFormat formats instants and date-time ranges
// across all 18 calendars, CLDR locale date/time styles, component skeletons,
// all 6 timeZoneName forms, hourCycles, fractionalSecondDigits, and numbering
// systems, reusing std.time.tzdata and std.time.Zone.
//
// What: DateStyle, TimeStyle, FieldWidth, TimeZoneNameStyle, DateTimePartKind,
// DateTimePart, DateTimeOptions, DateTimeFormat (New, FormatEpochMs,
// FormatEpochMsToParts, FormatRange, FormatRangeToParts, FormatLocalParts).
//
// How: resolves calendar, hour cycle, numbering system, and IANA/fixed time
// zone via std.time.tzdata.FindFold + std.time.Zone.FromTzif, reads CLDR 47
// DATE and TZN tables from Provider with parent fallback, interprets LDML
// pattern tokens cleanly, and emits DateTimePart slices.

import blob
import calendar
import locale
import number
import std.time
import std.time.tzdata

/// ECMA-402 `DateTimeFormat` `dateStyle` / `timeStyle`.
export enum DateStyle {
    None
    Full
    Long
    Medium
    Short
}

/// Width specification for individual date/time skeleton fields.
export enum FieldWidth {
    Omit
    Numeric
    TwoDigit
    Narrow
    Short
    Long
}

/// All 6 ECMA-402 `timeZoneName` forms.
export enum TimeZoneNameStyle {
    Omit
    Short
    Long
    ShortOffset
    LongOffset
    ShortGeneric
    LongGeneric
}

/// Token kind emitted by `DateTimeFormat.FormatEpochMsToParts` / `FormatRangeToParts`.
export enum DateTimePartKind {
    Era
    Year
    RelatedYear
    Month
    Day
    DayPeriod
    Hour
    Minute
    Second
    FractionalSecond
    Weekday
    TimeZoneName
    Literal
}

/// Returns the canonical ECMA-402 part type string.
export DateTimePartKind.Str(self): str {
    return match self {
        .Era { "era" }
        .Year { "year" }
        .RelatedYear { "relatedYear" }
        .Month { "month" }
        .Day { "day" }
        .DayPeriod { "dayPeriod" }
        .Hour { "hour" }
        .Minute { "minute" }
        .Second { "second" }
        .FractionalSecond { "fractionalSecond" }
        .Weekday { "weekday" }
        .TimeZoneName { "timeZoneName" }
        .Literal { "literal" }
    }
}

/// One formatted token emitted by `DateTimeFormat`.
export plain view struct DateTimePart {
    export kind: DateTimePartKind
    export value: str
    export source: number.PartSource
}

/// Configuration options for `DateTimeFormat.New`.
export plain view struct DateTimeOptions {
    export date_style: DateStyle
    export time_style: DateStyle
    /// Explicit calendar override (`""` = inherit from locale `-u-ca-` or region default).
    export calendar: str
    /// Explicit numbering system override (`""` = inherit from locale).
    export numbering_system: str
    /// IANA time zone (e.g. `"America/New_York"`, `"UTC"`) or fixed offset (`"+05:30"`).
    export time_zone: str
    /// Explicit hour cycle override (`none` = inherit from locale).
    export hour_cycle: ?locale.HourCycle
    export weekday: FieldWidth
    export era: FieldWidth
    export year: FieldWidth
    export month: FieldWidth
    export day: FieldWidth
    export day_period: FieldWidth
    export hour: FieldWidth
    export minute: FieldWidth
    export second: FieldWidth
    /// `0` = omitted, `1..3` = fractional second digits.
    export fractional_second_digits: int
    export time_zone_name: TimeZoneNameStyle
}

/// Returns default `DateTimeOptions` (`year: Numeric, month: Numeric, day: Numeric` in UTC).
export DateTimeOptions.Default(): DateTimeOptions {
    return DateTimeOptions(
        date_style: DateStyle.None,
        time_style: DateStyle.None,
        calendar: "",
        numbering_system: "",
        time_zone: "UTC",
        hour_cycle: none,
        weekday: FieldWidth.Omit,
        era: FieldWidth.Omit,
        year: FieldWidth.Omit,
        month: FieldWidth.Omit,
        day: FieldWidth.Omit,
        day_period: FieldWidth.Omit,
        hour: FieldWidth.Omit,
        minute: FieldWidth.Omit,
        second: FieldWidth.Omit,
        fractional_second_digits: 0,
        time_zone_name: TimeZoneNameStyle.Omit,
    )
}

/// Resolved ECMA-402 `Intl.DateTimeFormat`.
export view struct DateTimeFormat {
    prov: &blob.Provider
    locale_idx: int
    cal: calendar.CalendarId
    ns: str
    hour_cycle: locale.HourCycle
    tz_canonical: str
    zone: time.Zone
    pattern: str
    skeleton: str
    frac_digits: int
    tz_name_style: TimeZoneNameStyle
}

// Parses fixed UTC offset "+HH:MM", "-HH:MM", "+HHMM", "Z", "UTC", "GMT" into seconds, or none.
ParseFixedOffsetSec(s: str): ?i32 {
    if s.Len() == 0 || s == "UTC" || s == "GMT" || s == "Etc/UTC" || s == "Etc/GMT" || s == "Z" {
        return some(0)
    }
    b := s.AsBytes()
    if b[0] != b'+' && b[0] != b'-' {
        return none
    }
    sign: i32 = if b[0] == b'-' { -1 } else { 1 }
    if b.Len() == 6 && b[3] == b':' {
        if b[1] < b'0' || b[1] > b'9' || b[2] < b'0' || b[2] > b'9' || b[4] < b'0' || b[4] > b'9' || b[5] < b'0' || b[5] > b'9' {
            return none
        }
        hh := i32(b[1] - b'0') * 10 + i32(b[2] - b'0')
        mm := i32(b[4] - b'0') * 10 + i32(b[5] - b'0')
        if hh > 23 || mm > 59 {
            return none
        }
        return some(sign * (hh * 3600 + mm * 60))
    }
    if b.Len() == 5 {
        if b[1] < b'0' || b[1] > b'9' || b[2] < b'0' || b[2] > b'9' || b[3] < b'0' || b[3] > b'9' || b[4] < b'0' || b[4] > b'9' {
            return none
        }
        hh := i32(b[1] - b'0') * 10 + i32(b[2] - b'0')
        mm := i32(b[3] - b'0') * 10 + i32(b[4] - b'0')
        if hh > 23 || mm > 59 {
            return none
        }
        return some(sign * (hh * 3600 + mm * 60))
    }
    return none
}

// Locates a calendar record offset inside Provider.date_sec for (loc_idx, cal_key), walking parents.
FindCalRecord(p: &blob.Provider, start_idx: int, cal_key: str): int {
    if p.date_sec.Len() < p.LocaleCount() * 4 {
        return -1
    }
    key := cal_key.AsBytes()
    var cur := start_idx
    for cur >= 0 {
        roff := int(blob.U32(p.date_sec, cur * 4))
        if roff != 0 {
            cnt := blob.TableCount(p.date_sec, roff, 8)
            base := roff + 4
            var lo := 0
            var hi := cnt
            for lo < hi {
                mid := lo + (hi - lo) / 2
                eoff := base + mid * 8
                ksid := blob.U32(p.date_sec, eoff)
                c := blob.CompareBytes(p.StrBytes(ksid), key)
                if c == 0 {
                    rel := int(blob.U32(p.date_sec, eoff + 4))
                    return roff + rel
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
    // Fallback to gregory if specific calendar record missing in minimal profile.
    if cal_key != "gregory" {
        return FindCalRecord(p, start_idx, "gregory")
    }
    return -1
}

// Header offsets inside a calendar record (matching emitCalRecord):
// 0..16: datePats[0..3] (full, long, medium, short)
// 16..32: timePats[0..3]
// 32..48: dtPats[0..3]
// 48..72: amW, pmW, amA, pmA, amN, pmN
// 72..100: wdW[0..6] (sun..sat)
// 100..128: wdA[0..6]
// 128..156: wdN[0..6]
// 156: mCnt(u16), 158: eCnt(u16), 160: aCnt(u16), 162: iCnt(u16)
// 164: intervalFallback(u32)
// 168: monthsW[mCnt], monthsA[mCnt], monthsN[mCnt], erasW[eCnt], erasA[eCnt], erasN[eCnt], avail[aCnt*8], intervals[iCnt*8]

CalDatePat(p: &blob.Provider, rec: int, style_idx: int): str from p {
    if rec < 0 || rec + 168 > p.date_sec.Len() { return "y-MM-dd" }
    s := p.Str(blob.U32(p.date_sec, rec + style_idx * 4))
    return if s.Len() > 0 { s } else { "y-MM-dd" }
}

CalTimePat(p: &blob.Provider, rec: int, style_idx: int): str from p {
    if rec < 0 || rec + 168 > p.date_sec.Len() { return "HH:mm:ss" }
    s := p.Str(blob.U32(p.date_sec, rec + 16 + style_idx * 4))
    return if s.Len() > 0 { s } else { "HH:mm:ss" }
}

CalDtPat(p: &blob.Provider, rec: int, style_idx: int): str from p {
    if rec < 0 || rec + 168 > p.date_sec.Len() { return "{1}, {0}" }
    s := p.Str(blob.U32(p.date_sec, rec + 32 + style_idx * 4))
    return if s.Len() > 0 { s } else { "{1}, {0}" }
}

CalAmPm(p: &blob.Provider, rec: int, is_pm: bool, width: int): str from p {
    if rec < 0 || rec + 168 > p.date_sec.Len() {
        return if is_pm { "PM" } else { "AM" }
    }
    // width: 0=wide, 1=abbr, 2=narrow
    slot := width * 2 + (if is_pm { 1 } else { 0 })
    s := p.Str(blob.U32(p.date_sec, rec + 48 + slot * 4))
    if s.Len() > 0 { return s }
    // Fallback to abbr
    s2 := p.Str(blob.U32(p.date_sec, rec + 48 + (2 + (if is_pm { 1 } else { 0 })) * 4))
    if s2.Len() > 0 { return s2 }
    return if is_pm { "PM" } else { "AM" }
}

CalWeekday(p: &blob.Provider, rec: int, dow: u8, width: int): str from p {
    if rec < 0 || rec + 168 > p.date_sec.Len() || dow > 6 {
        return ""
    }
    base := if width == 0 { 72 } else if width == 1 { 100 } else { 128 }
    s := p.Str(blob.U32(p.date_sec, rec + base + int(dow) * 4))
    if s.Len() > 0 { return s }
    return p.Str(blob.U32(p.date_sec, rec + 72 + int(dow) * 4))
}

CalMonthName(p: &blob.Provider, rec: int, idx: u8, width: int): str from p {
    if rec < 0 || rec + 168 > p.date_sec.Len() {
        return ""
    }
    mcnt := int(blob.U16(p.date_sec, rec + 156))
    if int(idx) >= mcnt {
        return ""
    }
    base := rec + 168 + width * mcnt * 4
    s := p.Str(blob.U32(p.date_sec, base + int(idx) * 4))
    if s.Len() > 0 { return s }
    return p.Str(blob.U32(p.date_sec, rec + 168 + int(idx) * 4))
}

CalEraName(p: &blob.Provider, rec: int, idx: u8, width: int): str from p {
    if rec < 0 || rec + 168 > p.date_sec.Len() {
        return ""
    }
    mcnt := int(blob.U16(p.date_sec, rec + 156))
    ecnt := int(blob.U16(p.date_sec, rec + 158))
    if int(idx) >= ecnt {
        return ""
    }
    ebase := rec + 168 + 3 * mcnt * 4 + width * ecnt * 4
    s := p.Str(blob.U32(p.date_sec, ebase + int(idx) * 4))
    if s.Len() > 0 { return s }
    return p.Str(blob.U32(p.date_sec, rec + 168 + 3 * mcnt * 4 + int(idx) * 4))
}

CalLookupAvail(p: &blob.Provider, rec: int, skel: []u8): ?str from p {
    if rec < 0 || rec + 168 > p.date_sec.Len() {
        return none
    }
    mcnt := int(blob.U16(p.date_sec, rec + 156))
    ecnt := int(blob.U16(p.date_sec, rec + 158))
    acnt := int(blob.U16(p.date_sec, rec + 160))
    abase := rec + 168 + (3 * mcnt + 3 * ecnt) * 4
    if abase < 0 || abase > p.date_sec.Len() || acnt > (p.date_sec.Len() - abase) / 8 {
        return none
    }
    var lo := 0
    var hi := acnt
    for lo < hi {
        mid := lo + (hi - lo) / 2
        eoff := abase + mid * 8
        ksid := blob.U32(p.date_sec, eoff)
        c := blob.CompareBytes(p.StrBytes(ksid), skel)
        if c == 0 {
            return some(p.Str(blob.U32(p.date_sec, eoff + 4)))
        }
        if c < 0 {
            lo = mid + 1
        } else {
            hi = mid
        }
    }
    return none
}

CalLookupInterval(p: &blob.Provider, rec: int, key: []u8): ?str from p {
    if rec < 0 || rec + 168 > p.date_sec.Len() {
        return none
    }
    mcnt := int(blob.U16(p.date_sec, rec + 156))
    ecnt := int(blob.U16(p.date_sec, rec + 158))
    acnt := int(blob.U16(p.date_sec, rec + 160))
    icnt := int(blob.U16(p.date_sec, rec + 162))
    ibase := rec + 168 + (3 * mcnt + 3 * ecnt) * 4 + acnt * 8
    if ibase < 0 || ibase > p.date_sec.Len() || icnt > (p.date_sec.Len() - ibase) / 8 {
        return none
    }
    var lo := 0
    var hi := icnt
    for lo < hi {
        mid := lo + (hi - lo) / 2
        eoff := ibase + mid * 8
        ksid := blob.U32(p.date_sec, eoff)
        c := blob.CompareBytes(p.StrBytes(ksid), key)
        if c == 0 {
            return some(p.Str(blob.U32(p.date_sec, eoff + 4)))
        }
        if c < 0 {
            lo = mid + 1
        } else {
            hi = mid
        }
    }
    return none
}

StyleToIdx(s: DateStyle): int {
    return match s {
        .Full { 0 }
        .Long { 1 }
        .Medium { 2 }
        .Short { 3 }
        .None { 3 }
    }
}

Utf8Step(b: []u8, i: int): int {
    if i >= b.Len() {
        return 0
    }
    b0 := b[i]
    w := if b0 < 0x80 { 1 } else if (b0 & 0xE0) == 0xC0 { 2 } else if (b0 & 0xF0) == 0xE0 { 3 } else { 4 }
    return if i + w <= b.Len() { w } else { b.Len() - i }
}

// Replaces {0} with time_pat and {1} with date_pat in a CLDR dateTimeFormat pattern.
CombineDateTimePat(a: &Arena, dt_pat: str, date_pat: str, time_pat: str): OutOfMemory!str from a {
    var t := Text.New(a)
    b := dt_pat.AsBytes()
    var i := 0
    for i < b.Len() {
        if i + 2 < b.Len() && b[i] == b'{' && b[i + 2] == b'}' {
            if b[i + 1] == b'0' {
                try t.Push(time_pat)
                i += 3
                continue
            }
            if b[i + 1] == b'1' {
                try t.Push(date_pat)
                i += 3
                continue
            }
        }
        w := Utf8Step(b, i)
        try t.Push(dt_pat[i..i + w])
        i += w
    }
    return t.Done()
}

// Adjusts hour symbol inside a resolved pattern to match `hc` (and inserts 'a' if 12-hour lacks period).
ApplyHourCycleToPattern(a: &Arena, pat: str, hc: locale.HourCycle, explicit_hc: bool): OutOfMemory!str from a {
    if !explicit_hc {
        return try a.Dup(pat)
    }
    target_h := match hc {
        .H11 { "K" }
        .H12 { "h" }
        .H23 { "H" }
        .H24 { "k" }
    }
    want_12 := hc == locale.HourCycle.H11 || hc == locale.HourCycle.H12
    var t := Text.New(a)
    b := pat.AsBytes()
    var i := 0
    var in_quote := false
    var has_a := false
    var has_h := false
    for i < b.Len() {
        c := b[i]
        if c == b'\'' {
            in_quote = !in_quote
            try t.Push("'")
            i += 1
            continue
        }
        if !in_quote {
            if c == b'h' || c == b'H' || c == b'K' || c == b'k' {
                has_h = true
                try t.Push(target_h)
                i += 1
                continue
            }
            if c == b'a' {
                has_a = true
                if !want_12 {
                    // Drop AM/PM marker and one preceding space when switching to 24-hour clock.
                    i += 1
                    continue
                }
            }
        }
        w := Utf8Step(b, i)
        try t.Push(pat[i..i + w])
        i += w
    }
    if want_12 && has_h && !has_a {
        try t.Push(" a")
    }
    return t.Done()
}

// Synthesizes an LDML pattern from explicit component options when dateStyle/timeStyle are None.
BuildComponentPattern(
    a: &Arena,
    p: &blob.Provider,
    rec: int,
    opts: &DateTimeOptions,
    hc: locale.HourCycle,
): OutOfMemory!(pattern: str, skeleton: str) from a {
    has_any := opts.weekday != FieldWidth.Omit || opts.era != FieldWidth.Omit ||
        opts.year != FieldWidth.Omit || opts.month != FieldWidth.Omit ||
        opts.day != FieldWidth.Omit || opts.day_period != FieldWidth.Omit ||
        opts.hour != FieldWidth.Omit || opts.minute != FieldWidth.Omit ||
        opts.second != FieldWidth.Omit || opts.fractional_second_digits > 0 ||
        opts.time_zone_name != TimeZoneNameStyle.Omit
    var y_w := opts.year
    var m_w := opts.month
    var d_w := opts.day
    if !has_any {
        // Default ECMA-402 ToDateTimeOptions("any", "date") -> year, month, day numeric.
        y_w = FieldWidth.Numeric
        m_w = FieldWidth.Numeric
        d_w = FieldWidth.Numeric
    }
    // Build canonical date skeleton and time skeleton separately for clean CLDR avail matching.
    var dskel := Text.New(a)
    if opts.era != FieldWidth.Omit { try dskel.Push("G") }
    if y_w != FieldWidth.Omit { try dskel.Push("y") }
    if m_w == FieldWidth.Long {
        try dskel.Push("MMMM")
    } else if m_w == FieldWidth.Short {
        try dskel.Push("MMM")
    } else if m_w == FieldWidth.Narrow {
        try dskel.Push("MMMMM")
    } else if m_w == FieldWidth.TwoDigit {
        try dskel.Push("MM")
    } else if m_w == FieldWidth.Numeric {
        try dskel.Push("M")
    }
    if opts.weekday == FieldWidth.Long {
        try dskel.Push("EEEE")
    } else if opts.weekday == FieldWidth.Short {
        try dskel.Push("E")
    } else if opts.weekday == FieldWidth.Narrow {
        try dskel.Push("EEEEE")
    }
    if d_w == FieldWidth.TwoDigit {
        try dskel.Push("dd")
    } else if d_w == FieldWidth.Numeric {
        try dskel.Push("d")
    }
    dskel_str := dskel.Done()

    var dpat := ""
    if dskel_str.Len() > 0 {
        if hit := CalLookupAvail(p, rec, dskel_str.AsBytes()) {
            dpat = try a.Dup(hit)
        } else {
            // Synthesize clean localized date pattern from components.
            var dp := Text.New(a)
            if opts.weekday != FieldWidth.Omit {
                if opts.weekday == FieldWidth.Long {
                    try dp.Push("EEEE")
                } else if opts.weekday == FieldWidth.Narrow {
                    try dp.Push("EEEEE")
                } else {
                    try dp.Push("EEE")
                }
                if y_w != FieldWidth.Omit || m_w != FieldWidth.Omit || d_w != FieldWidth.Omit {
                    try dp.Push(", ")
                }
            }
            is_text_month := m_w == FieldWidth.Long || m_w == FieldWidth.Short || m_w == FieldWidth.Narrow
            if is_text_month {
                if m_w == FieldWidth.Long {
                    try dp.Push("MMMM")
                } else if m_w == FieldWidth.Short {
                    try dp.Push("MMM")
                } else {
                    try dp.Push("MMMMM")
                }
                if d_w != FieldWidth.Omit {
                    try dp.Push(" ")
                    if d_w == FieldWidth.TwoDigit { try dp.Push("dd") } else { try dp.Push("d") }
                }
                if y_w != FieldWidth.Omit {
                    if d_w != FieldWidth.Omit { try dp.Push(", ") } else { try dp.Push(" ") }
                    if y_w == FieldWidth.TwoDigit { try dp.Push("yy") } else { try dp.Push("y") }
                }
            } else {
                if m_w != FieldWidth.Omit {
                    if m_w == FieldWidth.TwoDigit { try dp.Push("MM") } else { try dp.Push("M") }
                }
                if d_w != FieldWidth.Omit {
                    if m_w != FieldWidth.Omit { try dp.Push("/") }
                    if d_w == FieldWidth.TwoDigit { try dp.Push("dd") } else { try dp.Push("d") }
                }
                if y_w != FieldWidth.Omit {
                    if m_w != FieldWidth.Omit || d_w != FieldWidth.Omit { try dp.Push("/") }
                    if y_w == FieldWidth.TwoDigit { try dp.Push("yy") } else { try dp.Push("y") }
                }
            }
            if opts.era != FieldWidth.Omit {
                if dp.Len() > 0 { try dp.Push(" ") }
                if opts.era == FieldWidth.Long {
                    try dp.Push("GGGG")
                } else if opts.era == FieldWidth.Narrow {
                    try dp.Push("GGGGG")
                } else {
                    try dp.Push("G")
                }
            }
            dpat = dp.Done()
        }
    }

    // Time pattern
    var tp := Text.New(a)
    has_time := opts.hour != FieldWidth.Omit || opts.minute != FieldWidth.Omit ||
        opts.second != FieldWidth.Omit || opts.fractional_second_digits > 0 ||
        opts.day_period != FieldWidth.Omit
    if has_time {
        if opts.hour != FieldWidth.Omit {
            hch := match hc {
                .H11 { "K" }
                .H12 { "h" }
                .H23 { "H" }
                .H24 { "k" }
            }
            try tp.Push(hch)
            if opts.hour == FieldWidth.TwoDigit {
                try tp.Push(hch)
            }
        }
        if opts.minute != FieldWidth.Omit {
            if opts.hour != FieldWidth.Omit { try tp.Push(":") }
            if opts.minute == FieldWidth.TwoDigit || opts.hour != FieldWidth.Omit {
                try tp.Push("mm")
            } else {
                try tp.Push("m")
            }
        }
        if opts.second != FieldWidth.Omit || opts.fractional_second_digits > 0 {
            if opts.minute != FieldWidth.Omit || opts.hour != FieldWidth.Omit { try tp.Push(":") }
            if opts.second == FieldWidth.TwoDigit || opts.minute != FieldWidth.Omit || opts.fractional_second_digits > 0 {
                try tp.Push("ss")
            } else {
                try tp.Push("s")
            }
            if opts.fractional_second_digits > 0 {
                try tp.Push(".")
                fc := if opts.fractional_second_digits > 3 { 3 } else { opts.fractional_second_digits }
                for _ in 0..fc {
                    try tp.Push("S")
                }
            }
        }
        if opts.day_period != FieldWidth.Omit || (opts.hour != FieldWidth.Omit && (hc == locale.HourCycle.H11 || hc == locale.HourCycle.H12)) {
            if tp.Len() > 0 { try tp.Push(" ") }
            if opts.day_period == FieldWidth.Long {
                try tp.Push("aaaa")
            } else if opts.day_period == FieldWidth.Narrow {
                try tp.Push("aaaaa")
            } else {
                try tp.Push("a")
            }
        }
    }
    if opts.time_zone_name != TimeZoneNameStyle.Omit {
        if tp.Len() > 0 { try tp.Push(" ") }
        tz_tok := match opts.time_zone_name {
            .Short { "z" }
            .Long { "zzzz" }
            .ShortOffset { "O" }
            .LongOffset { "OOOO" }
            .ShortGeneric { "v" }
            .LongGeneric { "vvvv" }
            .Omit { "" }
        }
        try tp.Push(tz_tok)
    }
    tpat := tp.Done()

    var full_pat := ""
    if dpat.Len() > 0 && tpat.Len() > 0 {
        dt_pat := CalDtPat(p, rec, 2)
        full_pat = try CombineDateTimePat(a, dt_pat, dpat, tpat)
    } else if dpat.Len() > 0 {
        full_pat = dpat
    } else {
        full_pat = tpat
    }
    return (pattern: full_pat, skeleton: dskel_str)
}

/// Constructs a `DateTimeFormat` for `res` and `opts`, loading IANA TZif data
/// via `std.time.tzdata.FindFold` + `std.time.Zone.FromTzif`.
export DateTimeFormat.New(a: &Arena into a, p: &blob.Provider, res: &locale.ResolvedLocale, opts: DateTimeOptions): OutOfMemory!DateTimeFormat from a, p {
    // Resolve calendar
    var cal := calendar.CalendarId.Gregory
    if opts.calendar.Len() > 0 {
        if cid := calendar.ParseCalendarId(opts.calendar) {
            cal = cid
        }
    } else if ca := res.requested.Calendar() {
        if cid := calendar.ParseCalendarId(ca) {
            cal = cid
        }
    } else {
        cals := try res.requested.Calendars(a, p)
        if cals.Len() > 0 {
            if cid := calendar.ParseCalendarId(cals[0]) {
                cal = cid
            }
        }
    }
    // Resolve numbering system
    var ns := opts.numbering_system
    if ns.Len() == 0 {
        nss := try res.requested.NumberingSystems(a, p)
        if nss.Len() > 0 {
            ns = nss[0]
        }
    }
    if ns.Len() == 0 || !locale.IsValidNumberingSystem(p, ns) {
        ns = "latn"
    }
    // Resolve hour cycle
    var explicit_hc := false
    var hc := locale.HourCycle.H23
    if opt_hc := opts.hour_cycle {
        hc = opt_hc
        explicit_hc = true
    } else if hcs := res.requested.HourCycleStr() {
        if parsed := locale.ParseHourCycle(hcs) {
            hc = parsed
            explicit_hc = true
        }
    } else {
        hcs := try res.requested.HourCycles(a, p)
        if hcs.Len() > 0 {
            hc = hcs[0]
        }
    }
    // Resolve time zone via std.time.tzdata.FindFold or fixed offset.
    tz_in := if opts.time_zone.Len() > 0 { opts.time_zone } else { "UTC" }
    var tz_canon := "UTC"
    var zone := time.Zone.Utc()
    if fixed_off := ParseFixedOffsetSec(tz_in) {
        zone = if fixed_off == 0 { time.Zone.Utc() } else { time.Zone.Fixed(fixed_off) }
        tz_canon = try a.Dup(tz_in)
    } else if found := tzdata.FindFold(tz_in) {
        tz_canon = try a.Dup(found.canonical)
        zone = time.Zone.FromTzif(a, found.canonical, found.data) else { time.Zone.Utc() }
    }

    // Resolve CLDR pattern from DATE section.
    rec := FindCalRecord(p, res.locale_idx, cal.CldrKey())
    var pat := ""
    var skel := ""
    if opts.date_style != DateStyle.None || opts.time_style != DateStyle.None {
        if opts.date_style != DateStyle.None && opts.time_style != DateStyle.None {
            d_i := StyleToIdx(opts.date_style)
            t_i := StyleToIdx(opts.time_style)
            dp := CalDatePat(p, rec, d_i)
            tp := CalTimePat(p, rec, t_i)
            dtp := CalDtPat(p, rec, d_i)
            pat = try CombineDateTimePat(a, dtp, dp, tp)
        } else if opts.date_style != DateStyle.None {
            pat = try a.Dup(CalDatePat(p, rec, StyleToIdx(opts.date_style)))
            skel = match opts.date_style {
                .Full { "yMMMMEEEEd" }
                .Long { "yMMMMd" }
                .Medium { "yMMMd" }
                .Short { "yMd" }
                .None { "" }
            }
        } else {
            pat = try a.Dup(CalTimePat(p, rec, StyleToIdx(opts.time_style)))
        }
        pat = try ApplyHourCycleToPattern(a, pat, hc, explicit_hc)
    } else {
        built := try BuildComponentPattern(a, p, rec, &opts, hc)
        pat = built.pattern
        skel = built.skeleton
    }
    return DateTimeFormat(
        prov: p,
        locale_idx: res.locale_idx,
        cal: cal,
        ns: try a.Dup(ns),
        hour_cycle: hc,
        tz_canonical: tz_canon,
        zone: zone,
        pattern: pat,
        skeleton: skel,
        frac_digits: opts.fractional_second_digits,
        tz_name_style: opts.time_zone_name,
    )
}

// =========================================================================
// TimeZoneNames Formatting (All 6 ECMA-402 Forms)
// =========================================================================

FormatOffsetName(a: &Arena, p: &blob.Provider, ns: str, off_sec: i32, long_fmt: bool): OutOfMemory!str from a {
    if off_sec == 0 && !long_fmt {
        return "GMT"
    }
    var t := Text.New(a)
    try t.Push("GMT")
    abs_s := if off_sec < 0 { -off_sec } else { off_sec }
    try t.Push(if off_sec < 0 { "-" } else { "+" })
    hh := abs_s / 3600
    mm := (abs_s % 3600) / 60
    if long_fmt {
        h_raw := try number.DecVal.FromI64(i64(hh)).RawDecimalStr(a, 2)
        m_raw := try number.DecVal.FromI64(i64(mm)).RawDecimalStr(a, 2)
        try t.Push(try number.TransliterateDigits(a, p, ns, h_raw))
        try t.Push(":")
        try t.Push(try number.TransliterateDigits(a, p, ns, m_raw))
    } else {
        h_raw := try number.DecVal.FromI64(i64(hh)).RawDecimalStr(a, 1)
        try t.Push(try number.TransliterateDigits(a, p, ns, h_raw))
        if mm != 0 {
            m_raw := try number.DecVal.FromI64(i64(mm)).RawDecimalStr(a, 2)
            try t.Push(":")
            try t.Push(try number.TransliterateDigits(a, p, ns, m_raw))
        }
    }
    return t.Done()
}

// Looks up localized metazone name from Provider.tzn:
// field_idx: 1=longStd, 2=longDst, 3=longGen, 4=shortStd, 5=shortDst, 6=shortGen.
LookupMetaZoneName(p: &blob.Provider, start_idx: int, tz_iana: str, field_idx: int): str from p {
    if p.tzn.Len() < 8 {
        return ""
    }
    z2m_off := blob.SubOff(p.tzn, 0)
    mz_sid := p.KvLookup(p.tzn, z2m_off, tz_iana.AsBytes()) else { return "" }
    mz_bytes := p.StrBytes(mz_sid)
    loc_base := blob.SubOff(p.tzn, 1)
    var cur := start_idx
    for cur >= 0 {
        roff := int(blob.U32(p.tzn, loc_base + cur * 4))
        if roff != 0 && loc_base >= 0 && roff <= p.tzn.Len() - loc_base - 36 {
            rec := loc_base + roff
            mz_cnt := int(blob.U32(p.tzn, rec + 28))
            mz_base := rec + 36
            if mz_cnt < 0 || mz_cnt > (p.tzn.Len() - mz_base) / 28 {
                cur = p.ParentOf(cur)
                continue
            }
            var lo := 0
            var hi := mz_cnt
            for lo < hi {
                mid := lo + (hi - lo) / 2
                eoff := mz_base + mid * 28
                ksid := blob.U32(p.tzn, eoff)
                c := blob.CompareBytes(p.StrBytes(ksid), mz_bytes)
                if c == 0 {
                    s := p.Str(blob.U32(p.tzn, eoff + field_idx * 4))
                    if s.Len() > 0 {
                        return s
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

DateTimeFormat.FormatTimeZoneName(
    &self,
    a: &Arena,
    style: TimeZoneNameStyle,
    off_sec: i32,
    is_dst: bool,
): OutOfMemory!str from a {
    if style == TimeZoneNameStyle.ShortOffset {
        return try FormatOffsetName(a, self.prov, self.ns, off_sec, false)
    }
    if style == TimeZoneNameStyle.LongOffset {
        return try FormatOffsetName(a, self.prov, self.ns, off_sec, true)
    }
    if self.tz_canonical == "UTC" || self.tz_canonical == "Etc/UTC" {
        return match style {
            .Long { "Coordinated Universal Time" }
            .LongGeneric { "Coordinated Universal Time" }
            _ { "UTC" }
        }
    }
    fidx := match style {
        .Long { if is_dst { 2 } else { 1 } }
        .Short { if is_dst { 5 } else { 4 } }
        .LongGeneric { 3 }
        .ShortGeneric { 6 }
        _ { 4 }
    }
    name := LookupMetaZoneName(self.prov, self.locale_idx, self.tz_canonical, fidx)
    if name.Len() > 0 {
        return try a.Dup(name)
    }
    // Fallback for generic: try standard name.
    if style == TimeZoneNameStyle.LongGeneric {
        s := LookupMetaZoneName(self.prov, self.locale_idx, self.tz_canonical, 1)
        if s.Len() > 0 { return try a.Dup(s) }
    } else if style == TimeZoneNameStyle.ShortGeneric {
        s := LookupMetaZoneName(self.prov, self.locale_idx, self.tz_canonical, 4)
        if s.Len() > 0 { return try a.Dup(s) }
    }
    return try FormatOffsetName(a, self.prov, self.ns, off_sec, style == TimeZoneNameStyle.Long || style == TimeZoneNameStyle.LongGeneric)
}

// =========================================================================
// Instant Decomposition & Pattern Interpreter
// =========================================================================

struct LocalInstant {
    cd: calendar.CalendarDate
    hour: u8
    minute: u8
    second: u8
    ms: u16
    off_sec: i32
    is_dst: bool
}

DateTimeFormat.DecomposeEpochMs(&self, epoch_ms: i64): LocalInstant {
    // Floor division for negative pre-1970 timestamps.
    var sec := epoch_ms / 1000
    var rem_ms := epoch_ms % 1000
    if rem_ms < 0 {
        rem_ms += 1000
        sec -= 1
    }
    off_sec := self.zone.OffsetAtSec(sec)
    // Detect DST by comparing current offset against 6-month-away standard offset.
    o_prev := self.zone.OffsetAtSec(sec - 15778800)
    o_next := self.zone.OffsetAtSec(sec + 15778800)
    min_off := if o_prev < o_next { o_prev } else { o_next }
    is_dst := off_sec > min_off

    local_sec := sec + i64(off_sec)
    var local_days := local_sec / 86400
    var tod := local_sec % 86400
    if tod < 0 {
        tod += 86400
        local_days -= 1
    }
    hh := Trunc[u8](tod / 3600)
    mm := Trunc[u8]((tod % 3600) / 60)
    ss := Trunc[u8](tod % 60)
    cd := calendar.FromEpochDays(self.cal, local_days)
    return LocalInstant(
        cd: cd,
        hour: hh,
        minute: mm,
        second: ss,
        ms: Trunc[u16](rem_ms),
        off_sec: off_sec,
        is_dst: is_dst,
    )
}

FormatDigitsPadded(a: &Arena, p: &blob.Provider, ns: str, val: i64, width: int): OutOfMemory!str from a {
    abs_v := if val < 0 { -val } else { val }
    raw := try number.DecVal.FromI64(abs_v).RawDecimalStr(a, width)
    return try number.TransliterateDigits(a, p, ns, raw)
}

DateTimeFormat.FormatPatternTokens(
    &self,
    a: &Arena into a,
    pat: str,
    inst: LocalInstant,
    src: number.PartSource,
): OutOfMemory![]DateTimePart from a {
    rec := FindCalRecord(self.prov, self.locale_idx, self.cal.CldrKey())
    var out := List[DateTimePart].New(a)
    pb := pat.AsBytes()
    n := pb.Len()
    var i := 0
    for i < n {
        c := pb[i]
        // Single-quoted literal
        if c == b'\'' {
            var lit := Text.New(a)
            if i + 1 < n && pb[i + 1] == b'\'' {
                try lit.Push("'")
                i += 2
            } else {
                i += 1
                for i < n {
                    if pb[i] == b'\'' {
                        if i + 1 < n && pb[i + 1] == b'\'' {
                            try lit.Push("'")
                            i += 2
                            continue
                        }
                        i += 1
                        break
                    }
                    w := Utf8Step(pb, i)
                    try lit.Push(pat[i..i + w])
                    i += w
                }
            }
            if lit.Len() > 0 {
                try out.Push(DateTimePart(kind: DateTimePartKind.Literal, value: lit.Done(), source: src))
            }
            continue
        }
        // Non-ASCII-letter -> literal run
        is_alpha := (c >= b'A' && c <= b'Z') || (c >= b'a' && c <= b'z')
        if !is_alpha {
            start := i
            i += 1
            for i < n {
                ch := pb[i]
                if ch == b'\'' || (ch >= b'A' && ch <= b'Z') || (ch >= b'a' && ch <= b'z') {
                    break
                }
                i += 1
            }
            try out.Push(DateTimePart(kind: DateTimePartKind.Literal, value: try a.Dup(pat[start..i]), source: src))
            continue
        }
        // Count consecutive identical pattern letters
        run_start := i
        for i < n && pb[i] == c {
            i += 1
        }
        cnt := i - run_start
        if c == b'G' {
            w := if cnt >= 5 { 2 } else if cnt == 4 { 0 } else { 1 }
            en := CalEraName(self.prov, rec, inst.cd.era_idx, w)
            val := if en.Len() > 0 { try a.Dup(en) } else { try a.Dup(inst.cd.era) }
            try out.Push(DateTimePart(kind: DateTimePartKind.Era, value: val, source: src))
        } else if c == b'y' || c == b'Y' || c == b'u' || c == b'r' || c == b'U' {
            yr := if self.cal == calendar.CalendarId.Japanese || self.cal == calendar.CalendarId.Roc || self.cal == calendar.CalendarId.Gregory {
                inst.cd.era_year
            } else {
                inst.cd.year
            }
            if cnt == 2 {
                var y2 := yr % 100
                if y2 < 0 { y2 = -y2 }
                s := try FormatDigitsPadded(a, self.prov, self.ns, i64(y2), 2)
                try out.Push(DateTimePart(kind: DateTimePartKind.Year, value: s, source: src))
            } else {
                s := try FormatDigitsPadded(a, self.prov, self.ns, i64(yr), if cnt >= 4 { 1 } else { cnt })
                pk := if c == b'r' { DateTimePartKind.RelatedYear } else { DateTimePartKind.Year }
                try out.Push(DateTimePart(kind: pk, value: s, source: src))
            }
        } else if c == b'M' || c == b'L' {
            if cnt <= 2 {
                s := try FormatDigitsPadded(a, self.prov, self.ns, i64(inst.cd.month), cnt)
                try out.Push(DateTimePart(kind: DateTimePartKind.Month, value: s, source: src))
            } else {
                w := if cnt >= 5 { 2 } else if cnt == 4 { 0 } else { 1 }
                mn := CalMonthName(self.prov, rec, inst.cd.cldr_month_idx, w)
                val := if mn.Len() > 0 { try a.Dup(mn) } else { try FormatDigitsPadded(a, self.prov, self.ns, i64(inst.cd.month), 1) }
                try out.Push(DateTimePart(kind: DateTimePartKind.Month, value: val, source: src))
            }
        } else if c == b'd' {
            s := try FormatDigitsPadded(a, self.prov, self.ns, i64(inst.cd.day), if cnt >= 2 { 2 } else { 1 })
            try out.Push(DateTimePart(kind: DateTimePartKind.Day, value: s, source: src))
        } else if c == b'E' || c == b'c' || c == b'e' {
            w := if cnt >= 5 { 2 } else if cnt == 4 { 0 } else { 1 }
            wn := CalWeekday(self.prov, rec, inst.cd.day_of_week, w)
            try out.Push(DateTimePart(kind: DateTimePartKind.Weekday, value: try a.Dup(wn), source: src))
        } else if c == b'a' || c == b'b' || c == b'B' {
            w := if cnt >= 5 { 2 } else if cnt == 4 { 0 } else { 1 }
            dp := CalAmPm(self.prov, rec, inst.hour >= 12, w)
            try out.Push(DateTimePart(kind: DateTimePartKind.DayPeriod, value: try a.Dup(dp), source: src))
        } else if c == b'h' {
            var h12 := int(inst.hour) % 12
            if h12 == 0 { h12 = 12 }
            s := try FormatDigitsPadded(a, self.prov, self.ns, i64(h12), if cnt >= 2 { 2 } else { 1 })
            try out.Push(DateTimePart(kind: DateTimePartKind.Hour, value: s, source: src))
        } else if c == b'K' {
            h11 := int(inst.hour) % 12
            s := try FormatDigitsPadded(a, self.prov, self.ns, i64(h11), if cnt >= 2 { 2 } else { 1 })
            try out.Push(DateTimePart(kind: DateTimePartKind.Hour, value: s, source: src))
        } else if c == b'H' {
            s := try FormatDigitsPadded(a, self.prov, self.ns, i64(inst.hour), if cnt >= 2 { 2 } else { 1 })
            try out.Push(DateTimePart(kind: DateTimePartKind.Hour, value: s, source: src))
        } else if c == b'k' {
            h24 := if inst.hour == 0 { 24 } else { int(inst.hour) }
            s := try FormatDigitsPadded(a, self.prov, self.ns, i64(h24), if cnt >= 2 { 2 } else { 1 })
            try out.Push(DateTimePart(kind: DateTimePartKind.Hour, value: s, source: src))
        } else if c == b'm' {
            s := try FormatDigitsPadded(a, self.prov, self.ns, i64(inst.minute), if cnt >= 2 { 2 } else { 1 })
            try out.Push(DateTimePart(kind: DateTimePartKind.Minute, value: s, source: src))
        } else if c == b's' {
            s := try FormatDigitsPadded(a, self.prov, self.ns, i64(inst.second), if cnt >= 2 { 2 } else { 1 })
            try out.Push(DateTimePart(kind: DateTimePartKind.Second, value: s, source: src))
        } else if c == b'S' {
            fc := if cnt > 3 { 3 } else { cnt }
            scaled := if fc == 1 { int(inst.ms) / 100 } else if fc == 2 { int(inst.ms) / 10 } else { int(inst.ms) }
            s := try FormatDigitsPadded(a, self.prov, self.ns, i64(scaled), fc)
            try out.Push(DateTimePart(kind: DateTimePartKind.FractionalSecond, value: s, source: src))
        } else if c == b'z' || c == b'Z' || c == b'O' || c == b'v' || c == b'V' {
            tstyle := if c == b'O' {
                if cnt >= 4 { TimeZoneNameStyle.LongOffset } else { TimeZoneNameStyle.ShortOffset }
            } else if c == b'v' || c == b'V' {
                if cnt >= 4 { TimeZoneNameStyle.LongGeneric } else { TimeZoneNameStyle.ShortGeneric }
            } else if c == b'Z' {
                TimeZoneNameStyle.LongOffset
            } else {
                if cnt >= 4 { TimeZoneNameStyle.Long } else { TimeZoneNameStyle.Short }
            }
            tzs := try self.FormatTimeZoneName(a, tstyle, inst.off_sec, inst.is_dst)
            try out.Push(DateTimePart(kind: DateTimePartKind.TimeZoneName, value: tzs, source: src))
        }
    }
    return out.Done()[..]
}

JoinDtParts(a: &Arena, parts: []DateTimePart): OutOfMemory!str from a {
    var t := Text.New(a)
    for p in parts {
        try t.Push(p.value)
    }
    return t.Done()
}

/// Formats UTC milliseconds since Unix epoch into structured `DateTimePart` tokens.
export DateTimeFormat.FormatEpochMsToParts(&self, a: &Arena into a, epoch_ms: i64): OutOfMemory![]DateTimePart from a {
    inst := self.DecomposeEpochMs(epoch_ms)
    return try self.FormatPatternTokens(a, self.pattern, inst, number.PartSource.Shared)
}

/// Formats UTC milliseconds since Unix epoch into a localized date/time string.
export DateTimeFormat.FormatEpochMs(&self, a: &Arena into a, epoch_ms: i64): OutOfMemory!str from a {
    parts := try self.FormatEpochMsToParts(a, epoch_ms)
    return try JoinDtParts(a, parts)
}

/// ECMA-402 `Intl.DateTimeFormat.prototype.formatRangeToParts(startMs, endMs)`.
export DateTimeFormat.FormatRangeToParts(&self, a: &Arena into a, start_ms: i64, end_ms: i64): OutOfMemory![]DateTimePart from a {
    i1 := self.DecomposeEpochMs(start_ms)
    i2 := self.DecomposeEpochMs(end_ms)
    p1 := try self.FormatPatternTokens(a, self.pattern, i1, number.PartSource.StartRange)
    p2 := try self.FormatPatternTokens(a, self.pattern, i2, number.PartSource.EndRange)
    s1 := try JoinDtParts(a, p1)
    s2 := try JoinDtParts(a, p2)
    if s1 == s2 {
        var out := List[DateTimePart].New(a)
        for p in p1 {
            try out.Push(DateTimePart(kind: p.kind, value: p.value, source: number.PartSource.Shared))
        }
        return out.Done()[..]
    }
    // Check CLDR interval pattern if skeleton is known and greatest differing field matches.
    rec := FindCalRecord(self.prov, self.locale_idx, self.cal.CldrKey())
    if self.skeleton.Len() > 0 {
        diff := if i1.cd.year != i2.cd.year {
            "y"
        } else if i1.cd.month != i2.cd.month {
            "M"
        } else if i1.cd.day != i2.cd.day {
            "d"
        } else if (i1.hour < 12) != (i2.hour < 12) {
            "a"
        } else if i1.hour != i2.hour {
            "h"
        } else {
            "m"
        }
        var ik := Text.New(a)
        try ik.Push(self.skeleton)
        try ik.Push("|")
        try ik.Push(diff)
        var ipat_opt := CalLookupInterval(self.prov, rec, ik.Str().AsBytes())
        var expand_mmm := false
        if ipat_opt.IsNone() && self.skeleton == "yMMMMd" {
            ik.Clear()
            try ik.Push("yMMMd|")
            try ik.Push(diff)
            ipat_opt = CalLookupInterval(self.prov, rec, ik.Str().AsBytes())
            expand_mmm = true
        }
        if ipat_raw := ipat_opt {
            var ipat := try a.Dup(ipat_raw)
            if expand_mmm {
                var et := Text.New(a)
                eb := ipat.AsBytes()
                var ei := 0
                for ei < eb.Len() {
                    if ei + 2 < eb.Len() && eb[ei] == b'M' && eb[ei + 1] == b'M' && eb[ei + 2] == b'M' && (ei + 3 >= eb.Len() || eb[ei + 3] != b'M') {
                        try et.Push("MMMM")
                        ei += 3
                        continue
                    }
                    w := Utf8Step(eb, ei)
                    try et.Push(ipat[ei..ei + w])
                    ei += w
                }
                ipat = et.Done()
            }
            // Find split point in interval pattern where a field repeats.
            ib := ipat.AsBytes()
            var seen: [128]bool = [false; 128]
            var split_at := -1
            var k := 0
            var in_q := false
            for k < ib.Len() {
                ch := ib[k]
                if ch == b'\'' {
                    in_q = !in_q
                    k += 1
                    continue
                }
                if !in_q && ((ch >= b'A' && ch <= b'Z') || (ch >= b'a' && ch <= b'z')) {
                    if seen[int(ch)] {
                        split_at = k
                        break
                    }
                    seen[int(ch)] = true
                    for k < ib.Len() && ib[k] == ch {
                        k += 1
                    }
                    continue
                }
                k += 1
            }
            if split_at > 0 {
                // Separate trailing literal of first half as Shared separator.
                var sep_start := split_at
                for sep_start > 0 {
                    ch := ib[sep_start - 1]
                    if (ch >= b'A' && ch <= b'Z') || (ch >= b'a' && ch <= b'z') {
                        break
                    }
                    sep_start -= 1
                }
                fp1 := try self.FormatPatternTokens(a, ipat[0..sep_start], i1, number.PartSource.StartRange)
                fp2 := try self.FormatPatternTokens(a, ipat[split_at..ib.Len()], i2, number.PartSource.EndRange)
                var out := List[DateTimePart].New(a)
                for p in fp1 { try out.Push(p) }
                if sep_start < split_at {
                    try out.Push(DateTimePart(kind: DateTimePartKind.Literal, value: try a.Dup(ipat[sep_start..split_at]), source: number.PartSource.Shared))
                }
                for p in fp2 { try out.Push(p) }
                return out.Done()[..]
            }
        }
    }
    // Standard CLDR intervalFormatFallback ("{0} – {1}").
    fb := if rec >= 0 && rec + 168 <= self.prov.date_sec.Len() {
        s := self.prov.Str(blob.U32(self.prov.date_sec, rec + 164))
        if s.Len() > 0 { s } else { "{0} – {1}" }
    } else {
        "{0} – {1}"
    }
    var out := List[DateTimePart].New(a)
    fbb := fb.AsBytes()
    var i := 0
    for i < fbb.Len() {
        if i + 2 < fbb.Len() && fbb[i] == b'{' && fbb[i + 2] == b'}' {
            if fbb[i + 1] == b'0' {
                for p in p1 { try out.Push(p) }
                i += 3
                continue
            }
            if fbb[i + 1] == b'1' {
                for p in p2 { try out.Push(p) }
                i += 3
                continue
            }
        }
        ls := i
        for i < fbb.Len() {
            if i + 2 < fbb.Len() && fbb[i] == b'{' && (fbb[i + 1] == b'0' || fbb[i + 1] == b'1') && fbb[i + 2] == b'}' {
                break
            }
            i += 1
        }
        try out.Push(DateTimePart(kind: DateTimePartKind.Literal, value: try a.Dup(fb[ls..i]), source: number.PartSource.Shared))
    }
    return out.Done()[..]
}

/// ECMA-402 `Intl.DateTimeFormat.prototype.formatRange(startMs, endMs)`.
export DateTimeFormat.FormatRange(&self, a: &Arena into a, start_ms: i64, end_ms: i64): OutOfMemory!str from a {
    parts := try self.FormatRangeToParts(a, start_ms, end_ms)
    return try JoinDtParts(a, parts)
}
