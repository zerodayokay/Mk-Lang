// Why: ECMA-402 DateTimeFormat and ECMA-262 Temporal need deterministic
// bidirectional conversions across all 18 canonical Unicode/CLDR
// calendars without C or ICU dependencies.
//
// What: CalendarId (all 18 calendars), ParseCalendarId, IsoDate, CalendarDate,
// EpochDaysFromIso, IsoFromEpochDays, WeekdayFromEpochDays, IsIsoLeapYear,
// IsoDaysInMonth, MonthCodeStr, FromEpochDays, FromIso, ToEpochDays, ToIso,
// ToIsoFromMonthCode.
//
// How: uses Howard Hinnant's proleptic Gregorian civil-from-days / days-from-civil
// equations for ISO/Unix epoch days (1970-01-01 = 0, R.D. = epoch_days + 719163)
// and dispatches to the solar (solar.mk) and lunisolar (lunisolar.mk) engines.

/// All 18 ECMA-402 / Temporal calendar identifiers.
export enum CalendarId {
    Iso8601
    Gregory
    Buddhist
    Chinese
    Coptic
    Dangi
    Ethioaa
    Ethiopic
    Hebrew
    Indian
    IslamicCivil
    IslamicTbla
    IslamicUmalqura
    Japanese
    Persian
    Roc
    Islamic
    IslamicRgsa
}

/// Returns the canonical BCP-47 / Temporal calendar identifier string.
export CalendarId.Str(self): str {
    return match self {
        .Iso8601 { "iso8601" }
        .Gregory { "gregory" }
        .Buddhist { "buddhist" }
        .Chinese { "chinese" }
        .Coptic { "coptic" }
        .Dangi { "dangi" }
        .Ethioaa { "ethioaa" }
        .Ethiopic { "ethiopic" }
        .Hebrew { "hebrew" }
        .Indian { "indian" }
        .IslamicCivil { "islamic-civil" }
        .IslamicTbla { "islamic-tbla" }
        .IslamicUmalqura { "islamic-umalqura" }
        .Japanese { "japanese" }
        .Persian { "persian" }
        .Roc { "roc" }
        .Islamic { "islamic" }
        .IslamicRgsa { "islamic-rgsa" }
    }
}

/// Returns the CLDR calendar key stored inside `Provider.date_sec`.
export CalendarId.CldrKey(self): str {
    return match self {
        .Iso8601 { "gregory" }
        .Gregory { "gregory" }
        .Buddhist { "buddhist" }
        .Chinese { "chinese" }
        .Coptic { "coptic" }
        .Dangi { "dangi" }
        .Ethioaa { "ethiopic" }
        .Ethiopic { "ethiopic" }
        .Hebrew { "hebrew" }
        .Indian { "indian" }
        .IslamicCivil { "islamic" }
        .IslamicTbla { "islamic" }
        .IslamicUmalqura { "islamic" }
        .Japanese { "japanese" }
        .Persian { "persian" }
        .Roc { "roc" }
        .Islamic { "islamic" }
        .IslamicRgsa { "islamic" }
    }
}

/// Parses any canonical or legacy-alias BCP-47 calendar identifier.
export ParseCalendarId(s: str): ?CalendarId {
    if s == "iso8601" { return some(CalendarId.Iso8601) }
    if s == "gregory" || s == "gregorian" { return some(CalendarId.Gregory) }
    if s == "buddhist" { return some(CalendarId.Buddhist) }
    if s == "chinese" { return some(CalendarId.Chinese) }
    if s == "coptic" { return some(CalendarId.Coptic) }
    if s == "dangi" { return some(CalendarId.Dangi) }
    if s == "ethioaa" || s == "ethiopic-amete-alem" { return some(CalendarId.Ethioaa) }
    if s == "ethiopic" { return some(CalendarId.Ethiopic) }
    if s == "hebrew" { return some(CalendarId.Hebrew) }
    if s == "indian" { return some(CalendarId.Indian) }
    if s == "islamic-civil" || s == "islamicc" { return some(CalendarId.IslamicCivil) }
    if s == "islamic-tbla" { return some(CalendarId.IslamicTbla) }
    if s == "islamic-umalqura" { return some(CalendarId.IslamicUmalqura) }
    if s == "japanese" { return some(CalendarId.Japanese) }
    if s == "persian" { return some(CalendarId.Persian) }
    if s == "roc" { return some(CalendarId.Roc) }
    if s == "islamic" { return some(CalendarId.Islamic) }
    if s == "islamic-rgsa" { return some(CalendarId.IslamicRgsa) }
    return none
}

/// Proleptic Gregorian ISO 8601 calendar date.
export struct IsoDate {
    export year: i32
    export month: u8
    export day: u8
}

/// Calendar-projected date with Temporal monthCode, era, and CLDR lookup indices.
export plain view struct CalendarDate {
    export cal: CalendarId
    /// Extended/arithmetic calendar year (for Chinese/Dangi: related Gregorian/Dangi year).
    export year: i32
    /// Canonical Temporal era identifier (`"ce"`, `"bce"`, `"reiwa"`, `"be"`, `"am"`, `"ah"`, or `""`).
    export era: str
    /// Year within the era. A single era starts at 1 even when the arithmetic
    /// year is earlier. With no era this is the signed year.
    export era_year: i32
    /// Index into CLDR `eras` array for `cal.CldrKey()`.
    export era_idx: u8
    /// 1-based ordinal month within the calendar year (`1..13`).
    export month: u8
    /// Canonical Temporal `monthCode` (`"M01"`..`"M12"`, or `"M01L"`..`"M12L"` for leap months).
    export month_code: str
    /// True when this month is an intercalary leap month (Hebrew Adar I, Chinese/Dangi leap month).
    export is_leap_month: bool
    /// 0-based month index into CLDR `months` array for `cal.CldrKey()`.
    export cldr_month_idx: u8
    /// 1-based day of month (`1..31`).
    export day: u8
    /// Day of week: `0 = Sunday .. 6 = Saturday`.
    export day_of_week: u8
    /// 1-based day of year.
    export day_of_year: u16
    /// Number of days in this calendar month.
    export days_in_month: u8
    /// Number of days in this calendar year.
    export days_in_year: u16
    /// Number of months in this calendar year (`12` or `13`).
    export months_in_year: u8
    /// True if this calendar year is a leap year.
    export in_leap_year: bool
}

// An earlier date can have a nonpositive arithmetic year without a
// preceding named era. Clamp only the display year, retaining the signed
// year for arithmetic and round trips.
EraYear(year: i32): i32 {
    return if year < 1 { 1 } else { year }
}

/// Returns true if proleptic Gregorian `year` is a leap year.
export IsIsoLeapYear(year: i32): bool {
    return (year % 4 == 0 && year % 100 != 0) || (year % 400 == 0)
}

/// Returns the number of days in proleptic Gregorian `(year, month)`.
export IsoDaysInMonth(year: i32, month: u8): u8 {
    if month == 2 {
        return if IsIsoLeapYear(year) { 29 } else { 28 }
    }
    if month == 4 || month == 6 || month == 9 || month == 11 {
        return 30
    }
    return 31
}

/// Converts a proleptic Gregorian `IsoDate` to Unix epoch days (`1970-01-01 == 0`).
export EpochDaysFromIso(d: IsoDate): i64 {
    y0: i64 = i64(d.year) - (if d.month <= 2 { 1 } else { 0 })
    era: i64 = (if y0 >= 0 { y0 } else { y0 - 399 }) / 400
    yoe: i64 = y0 - era * 400
    mp: i64 = i64(d.month) + (if d.month > 2 { -3 } else { 9 })
    doy: i64 = (153 * mp + 2) / 5 + i64(d.day) - 1
    doe: i64 = yoe * 365 + yoe / 4 - yoe / 100 + doy
    return era * 146097 + doe - 719468
}

/// Converts Unix epoch days (`1970-01-01 == 0`) to a proleptic Gregorian `IsoDate`.
export IsoFromEpochDays(z_in: i64): IsoDate {
    z := z_in + 719468
    era := (if z >= 0 { z } else { z - 146096 }) / 146097
    doe := z - era * 146097
    yoe := (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365
    y := yoe + era * 400
    doy := doe - (365 * yoe + yoe / 4 - yoe / 100)
    mp := (5 * doy + 2) / 153
    day := doy - (153 * mp + 2) / 5 + 1
    month := mp + (if mp < 10 { 3 } else { -9 })
    year := y + (if month <= 2 { 1 } else { 0 })
    return IsoDate(year: Trunc[i32](year), month: Trunc[u8](month), day: Trunc[u8](day))
}

/// Converts Unix epoch days to Reingold-Dershowitz Rata Die (R.D. 1 = 0001-01-01 Gregorian).
export RdFromEpochDays(epoch_days: i64): i64 {
    return epoch_days + 719163
}

/// Converts Rata Die to Unix epoch days.
export EpochDaysFromRd(rd: i64): i64 {
    return rd - 719163
}

/// Returns day of week (`0 = Sunday .. 6 = Saturday`) for Unix epoch days.
/// 1970-01-01 (day 0) was Thursday (4).
export WeekdayFromEpochDays(epoch_days: i64): u8 {
    var r := (epoch_days % 7 + 4) % 7
    if r < 0 {
        r += 7
    }
    return Trunc[u8](r)
}

/// Floor integer division `floor(a / b)` for positive `b`.
FloorDiv(a: i64, b: i64): i64 {
    q := a / b
    r := a % b
    if r < 0 {
        return q - 1
    }
    return q
}

/// Euclidean modulo `a mod b` in `0..b-1` for positive `b`.
FloorMod(a: i64, b: i64): i64 {
    r := a % b
    return if r < 0 { r + b } else { r }
}

/// Returns the static canonical Temporal `monthCode` string for month number `1..13` and `leap`.
export MonthCodeStr(num: u8, leap: bool): str {
    if leap {
        if num == 1 { return "M01L" }
        if num == 2 { return "M02L" }
        if num == 3 { return "M03L" }
        if num == 4 { return "M04L" }
        if num == 5 { return "M05L" }
        if num == 6 { return "M06L" }
        if num == 7 { return "M07L" }
        if num == 8 { return "M08L" }
        if num == 9 { return "M09L" }
        if num == 10 { return "M10L" }
        if num == 11 { return "M11L" }
        if num == 12 { return "M12L" }
        return "M13L"
    }
    if num == 1 { return "M01" }
    if num == 2 { return "M02" }
    if num == 3 { return "M03" }
    if num == 4 { return "M04" }
    if num == 5 { return "M05" }
    if num == 6 { return "M06" }
    if num == 7 { return "M07" }
    if num == 8 { return "M08" }
    if num == 9 { return "M09" }
    if num == 10 { return "M10" }
    if num == 11 { return "M11" }
    if num == 12 { return "M12" }
    return "M13"
}

/// Parses a Temporal `monthCode` (`"M01"`..`"M13"`, `"M01L"`..`"M12L"`) into `(num, is_leap)`.
export ParseMonthCode(mc: str): ?(num: u8, leap: bool) {
    b := mc.AsBytes()
    if (b.Len() != 3 && b.Len() != 4) || b[0] != b'M' {
        return none
    }
    if b[1] < b'0' || b[1] > b'9' || b[2] < b'0' || b[2] > b'9' {
        return none
    }
    num := (b[1] - b'0') * 10 + (b[2] - b'0')
    if num < 1 || num > 13 {
        return none
    }
    if b.Len() == 4 {
        if b[3] != b'L' {
            return none
        }
        return some((num, leap: true))
    }
    return some((num, leap: false))
}

/// Converts Unix epoch days into a `CalendarDate` in any of the 18 ECMA-402 calendars.
/// Pass days in the range of an i64 millisecond timestamp. For Persian,
/// Chinese and Dangi, dates over 100 centuries from J2000 extrapolate
/// mean motion with the astronomical corrections held at the boundary.
export FromEpochDays(cal: CalendarId, epoch_days: i64): CalendarDate {
    return match cal {
        .Iso8601 { FromEpochIso8601(epoch_days) }
        .Gregory { FromEpochGregory(epoch_days) }
        .Buddhist { FromEpochBuddhist(epoch_days) }
        .Roc { FromEpochRoc(epoch_days) }
        .Japanese { FromEpochJapanese(epoch_days) }
        .Indian { FromEpochIndian(epoch_days) }
        .Coptic { FromEpochCoptic(epoch_days) }
        .Ethiopic { FromEpochEthiopic(epoch_days, false) }
        .Ethioaa { FromEpochEthiopic(epoch_days, true) }
        .Persian { FromEpochPersian(epoch_days) }
        .Hebrew { FromEpochHebrew(epoch_days) }
        .IslamicCivil { FromEpochIslamicTabular(cal, epoch_days, 227015) }
        .IslamicTbla { FromEpochIslamicTabular(cal, epoch_days, 227014) }
        .IslamicUmalqura { FromEpochIslamicUmalqura(cal, epoch_days) }
        .Islamic { FromEpochIslamicUmalqura(cal, epoch_days) }
        .IslamicRgsa { FromEpochIslamicUmalqura(cal, epoch_days) }
        .Chinese { FromEpochEastAsian(cal, epoch_days, false) }
        .Dangi { FromEpochEastAsian(cal, epoch_days, true) }
    }
}

/// Converts an `IsoDate` into a `CalendarDate` in `cal`.
export FromIso(cal: CalendarId, iso: IsoDate): CalendarDate {
    return FromEpochDays(cal, EpochDaysFromIso(iso))
}

/// Converts a valid `(year, ordinal_month, day)` in `cal` to Unix epoch days.
/// The Persian years on either side of the epoch are -1 and 1. This
/// unchecked conversion keeps the legacy alias of year 0 for year 1.
/// ToIsoFromMonthCode rejects year 0 for Persian.
export ToEpochDays(cal: CalendarId, year: i32, month: u8, day: u8): i64 {
    return match cal {
        .Iso8601 { EpochDaysFromIso(IsoDate(year, month, day)) }
        .Gregory { EpochDaysFromIso(IsoDate(year, month, day)) }
        .Buddhist { EpochDaysFromIso(IsoDate(year: year - 543, month, day)) }
        .Roc { EpochDaysFromIso(IsoDate(year: year + 1911, month, day)) }
        .Japanese { EpochDaysFromIso(IsoDate(year, month, day)) }
        .Indian { ToEpochIndian(year, month, day) }
        .Coptic { ToEpochCoptic(year, month, day) }
        .Ethiopic { ToEpochEthiopic(year, month, day, false) }
        .Ethioaa { ToEpochEthiopic(year, month, day, true) }
        .Persian { ToEpochPersian(year, month, day) }
        .Hebrew { ToEpochHebrew(year, month, day) }
        .IslamicCivil { ToEpochIslamicTabular(year, month, day, 227015) }
        .IslamicTbla { ToEpochIslamicTabular(year, month, day, 227014) }
        .IslamicUmalqura { ToEpochIslamicUmalqura(year, month, day) }
        .Islamic { ToEpochIslamicUmalqura(year, month, day) }
        .IslamicRgsa { ToEpochIslamicUmalqura(year, month, day) }
        .Chinese { ToEpochEastAsian(year, month, day, false) }
        .Dangi { ToEpochEastAsian(year, month, day, true) }
    }
}

/// Converts `(year, ordinal_month, day)` in `cal` to a proleptic Gregorian `IsoDate`.
export ToIso(cal: CalendarId, year: i32, month: u8, day: u8): IsoDate {
    return IsoFromEpochDays(ToEpochDays(cal, year, month, day))
}

/// Converts `(year, month_code, day)` in `cal` to an `IsoDate`, resolving leap
/// month codes (`"M05L"` in Hebrew, `"M01L"`..`"M12L"` in Chinese/Dangi).
export ToIsoFromMonthCode(cal: CalendarId, year: i32, month_code: str, day: u8): ?IsoDate {
    if cal == CalendarId.Persian && year == 0 {
        return none
    }
    mc := ParseMonthCode(month_code) else return none
    return match cal {
        .Hebrew {
            leap := IsHebrewLeapYear(year)
            if mc.leap {
                if !leap || mc.num != 5 {
                    return none
                }
                return some(IsoFromEpochDays(ToEpochHebrew(year, 6, day)))
            }
            ord := if leap && mc.num >= 6 { mc.num + 1 } else { mc.num }
            return some(IsoFromEpochDays(ToEpochHebrew(year, ord, day)))
        }
        .Chinese {
            ord := EastAsianMonthFromCode(year, mc.num, mc.leap, false) else return none
            return some(IsoFromEpochDays(ToEpochEastAsian(year, ord, day, false)))
        }
        .Dangi {
            ord := EastAsianMonthFromCode(year, mc.num, mc.leap, true) else return none
            return some(IsoFromEpochDays(ToEpochEastAsian(year, ord, day, true)))
        }
        _ {
            if mc.leap {
                return none
            }
            return some(ToIso(cal, year, mc.num, day))
        }
    }
}
