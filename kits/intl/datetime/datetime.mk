// Why: ECMA-402 Intl.DateTimeFormat formats instants and date-time ranges
// across all 18 calendars, CLDR locale date/time styles, component skeletons,
// all 6 timeZoneName forms, hourCycles, fractionalSecondDigits, and numbering
// systems, reusing std.time.tzdata and std.time.Zone.
//
// What: DateStyle, FieldWidth, TimeZoneNameStyle, DateTimePartKind,
// DateTimePart, DateTimeOptions, DateTimeFormat.New, and CLDR DATE table
// resolution helpers (formatting methods live in datetime_fmt.mk).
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
        calendar: "",
        numbering_system: "",
        time_zone: "UTC",
        ..zero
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

// Day-period fields can precede or follow the clock. Match separators
// outside quoted text, including the narrow nonbreaking space in CLDR.
ClockSpaceEnd(pat: str, start: int): int {
    b := pat.AsBytes()
    var i := start
    for i < b.Len() {
        end := i + Utf8Step(b, i)
        ch := pat[i..end]
        if ch != " " && ch != "\u{a0}" && ch != "\u{202f}" && ch != "\u{2009}" {
            break
        }
        i = end
    }
    return i
}

IsPeriodField(c: u8): bool {
    return c == b'a' || c == b'b' || c == b'B'
}

// Adjusts hour symbol inside a resolved pattern to match `hc` (and inserts 'a' if 12-hour lacks period).
ApplyHourCycleToPattern(
    a: &Arena,
    pat: str,
    hc: locale.HourCycle,
    explicit_hc: bool,
): OutOfMemory!str from a {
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
            if !want_12 && has_h {
                end := ClockSpaceEnd(pat, i)
                if end > i {
                    if end == b.Len() || !IsPeriodField(b[end]) {
                        try t.Push(pat[i..end])
                    }
                    i = end
                    continue
                }
            }
            if IsPeriodField(c) {
                has_a = true
                if !want_12 {
                    for i < b.Len() && b[i] == c {
                        i += 1
                    }
                    if !has_h {
                        i = ClockSpaceEnd(pat, i)
                    }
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
export DateTimeFormat.New(
    a: &Arena into a,
    p: &blob.Provider,
    res: &locale.ResolvedLocale,
    opts: DateTimeOptions,
): OutOfMemory!DateTimeFormat from a, p {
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
        cal,
        ns: try a.Dup(ns),
        hour_cycle: hc,
        tz_canonical: tz_canon,
        zone,
        pattern: pat,
        skeleton: skel,
        frac_digits: opts.fractional_second_digits,
        tz_name_style: opts.time_zone_name,
    )
}
