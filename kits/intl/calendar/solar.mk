// Why: implements bidirectional solar calendar conversions for 10 of the
// 18 ECMA-402/Temporal calendars: iso8601, gregory, buddhist, roc, japanese,
// indian, coptic, ethiopic, ethioaa, and persian.
//
// What: internal FromEpoch* and ToEpoch* functions dispatched by calendar.mk.
//
// How: closed-form arithmetic for Gregorian-derived, Saka, Coptic/Ethiopic, and
// astronomical Teheran (UTC+3:30) vernal equinox calculation for Persian.

import std.math

IsoDayOfYear(iso: IsoDate): u16 {
    cum: [12]u16 = [0, 31, 59, 90, 120, 151, 181, 212, 243, 273, 304, 334]
    var doy := cum[int(iso.month) - 1] + u16(iso.day)
    if iso.month > 2 && IsIsoLeapYear(iso.year) {
        doy += 1
    }
    return doy
}

FromEpochIso8601(epoch_days: i64): CalendarDate {
    iso := IsoFromEpochDays(epoch_days)
    leap := IsIsoLeapYear(iso.year)
    return CalendarDate(
        cal: CalendarId.Iso8601,
        year: iso.year,
        era: "",
        era_year: iso.year,
        era_idx: 1,
        month: iso.month,
        month_code: MonthCodeStr(iso.month, false),
        is_leap_month: false,
        cldr_month_idx: iso.month - 1,
        day: iso.day,
        day_of_week: WeekdayFromEpochDays(epoch_days),
        day_of_year: IsoDayOfYear(iso),
        days_in_month: IsoDaysInMonth(iso.year, iso.month),
        days_in_year: if leap { 366 } else { 365 },
        months_in_year: 12,
        in_leap_year: leap,
    )
}

FromEpochGregory(epoch_days: i64): CalendarDate {
    iso := IsoFromEpochDays(epoch_days)
    leap := IsIsoLeapYear(iso.year)
    is_ce := iso.year >= 1
    return CalendarDate(
        cal: CalendarId.Gregory,
        year: iso.year,
        era: if is_ce { "ce" } else { "bce" },
        era_year: if is_ce { iso.year } else { 1 - iso.year },
        era_idx: if is_ce { 1 } else { 0 },
        month: iso.month,
        month_code: MonthCodeStr(iso.month, false),
        is_leap_month: false,
        cldr_month_idx: iso.month - 1,
        day: iso.day,
        day_of_week: WeekdayFromEpochDays(epoch_days),
        day_of_year: IsoDayOfYear(iso),
        days_in_month: IsoDaysInMonth(iso.year, iso.month),
        days_in_year: if leap { 366 } else { 365 },
        months_in_year: 12,
        in_leap_year: leap,
    )
}

FromEpochBuddhist(epoch_days: i64): CalendarDate {
    iso := IsoFromEpochDays(epoch_days)
    leap := IsIsoLeapYear(iso.year)
    by := iso.year + 543
    return CalendarDate(
        cal: CalendarId.Buddhist,
        year: by,
        era: "be",
        era_year: EraYear(by),
        era_idx: 0,
        month: iso.month,
        month_code: MonthCodeStr(iso.month, false),
        is_leap_month: false,
        cldr_month_idx: iso.month - 1,
        day: iso.day,
        day_of_week: WeekdayFromEpochDays(epoch_days),
        day_of_year: IsoDayOfYear(iso),
        days_in_month: IsoDaysInMonth(iso.year, iso.month),
        days_in_year: if leap { 366 } else { 365 },
        months_in_year: 12,
        in_leap_year: leap,
    )
}

FromEpochRoc(epoch_days: i64): CalendarDate {
    iso := IsoFromEpochDays(epoch_days)
    leap := IsIsoLeapYear(iso.year)
    is_roc := iso.year >= 1912
    ry := iso.year - 1911
    return CalendarDate(
        cal: CalendarId.Roc,
        year: ry,
        era: if is_roc { "roc" } else { "broc" },
        era_year: if is_roc { ry } else { 1 - ry },
        era_idx: if is_roc { 1 } else { 0 },
        month: iso.month,
        month_code: MonthCodeStr(iso.month, false),
        is_leap_month: false,
        cldr_month_idx: iso.month - 1,
        day: iso.day,
        day_of_week: WeekdayFromEpochDays(epoch_days),
        day_of_year: IsoDayOfYear(iso),
        days_in_month: IsoDaysInMonth(iso.year, iso.month),
        days_in_year: if leap { 366 } else { 365 },
        months_in_year: 12,
        in_leap_year: leap,
    )
}

// Japanese calendar eras matching CLDR/ICU/Temporal:
// 236 (idx 4) Reiwa:  2019-05-01 (epoch_days 18017)
// 235 (idx 3) Heisei: 1989-01-08 (epoch_days 6947)
// 234 (idx 2) Showa:  1926-12-25 (epoch_days -15713)
// 233 (idx 1) Taisho: 1912-07-30 (epoch_days -20974)
// 232 (idx 0) Meiji:  1868-09-08 (epoch_days -37004)
FromEpochJapanese(epoch_days: i64): CalendarDate {
    iso := IsoFromEpochDays(epoch_days)
    leap := IsIsoLeapYear(iso.year)
    var era := "ce"
    var era_year := iso.year
    var era_idx: u8 = 4
    if epoch_days >= 18017 {
        era = "reiwa"
        era_year = iso.year - 2018
        era_idx = 4
    } else if epoch_days >= 6947 {
        era = "heisei"
        era_year = iso.year - 1988
        era_idx = 3
    } else if epoch_days >= -15713 {
        era = "showa"
        era_year = iso.year - 1925
        era_idx = 2
    } else if epoch_days >= -20974 {
        era = "taisho"
        era_year = iso.year - 1911
        era_idx = 1
    } else if epoch_days >= -37004 {
        era = "meiji"
        era_year = iso.year - 1867
        era_idx = 0
    } else if iso.year >= 1 {
        era = "ce"
        era_year = iso.year
        // cldrgen appends the local BCE and CE labels after Reiwa.
        era_idx = 6
    } else {
        era = "bce"
        era_year = 1 - iso.year
        era_idx = 5
    }
    return CalendarDate(
        cal: CalendarId.Japanese,
        year: iso.year,
        era,
        era_year,
        era_idx,
        month: iso.month,
        month_code: MonthCodeStr(iso.month, false),
        is_leap_month: false,
        cldr_month_idx: iso.month - 1,
        day: iso.day,
        day_of_week: WeekdayFromEpochDays(epoch_days),
        day_of_year: IsoDayOfYear(iso),
        days_in_month: IsoDaysInMonth(iso.year, iso.month),
        days_in_year: if leap { 366 } else { 365 },
        months_in_year: 12,
        in_leap_year: leap,
    )
}

// Indian National (Saka) Calendar:
// Chaitra 1 = Gregorian March 22 (common) or March 21 (leap); Saka year = g_year - 78.
IndianNewYearEpoch(saka_year: i32): i64 {
    g_year := saka_year + 78
    day: u8 = if IsIsoLeapYear(g_year) { 21 } else { 22 }
    return EpochDaysFromIso(IsoDate(year: g_year, month: 3, day))
}

FromEpochIndian(epoch_days: i64): CalendarDate {
    iso := IsoFromEpochDays(epoch_days)
    var sy := iso.year - 78
    var start := IndianNewYearEpoch(sy)
    if epoch_days < start {
        sy -= 1
        start = IndianNewYearEpoch(sy)
    }
    leap := IsIsoLeapYear(sy + 78)
    doy0 := int(epoch_days - start) // 0-based
    m1_len := if leap { 31 } else { 30 }
    var month: u8 = 1
    var day: u8 = 1
    var dim: u8 = 30
    if doy0 < m1_len {
        month = 1
        day = Trunc[u8](doy0 + 1)
        dim = Trunc[u8](m1_len)
    } else {
        rem := doy0 - m1_len
        if rem < 5 * 31 {
            month = Trunc[u8](2 + rem / 31)
            day = Trunc[u8](1 + rem % 31)
            dim = 31
        } else {
            rem2 := rem - 5 * 31
            month = Trunc[u8](7 + rem2 / 30)
            day = Trunc[u8](1 + rem2 % 30)
            dim = 30
        }
    }
    return CalendarDate(
        cal: CalendarId.Indian,
        year: sy,
        era: "shaka",
        era_year: EraYear(sy),
        era_idx: 0,
        month,
        month_code: MonthCodeStr(month, false),
        is_leap_month: false,
        cldr_month_idx: month - 1,
        day,
        day_of_week: WeekdayFromEpochDays(epoch_days),
        day_of_year: Trunc[u16](doy0 + 1),
        days_in_month: dim,
        days_in_year: if leap { 366 } else { 365 },
        months_in_year: 12,
        in_leap_year: leap,
    )
}

ToEpochIndian(saka_year: i32, month: u8, day: u8): i64 {
    start := IndianNewYearEpoch(saka_year)
    leap := IsIsoLeapYear(saka_year + 78)
    m1_len: i64 = if leap { 31 } else { 30 }
    var off: i64 = 0
    if month == 1 {
        off = i64(day) - 1
    } else if month <= 6 {
        off = m1_len + i64(month - 2) * 31 + i64(day) - 1
    } else {
        off = m1_len + 5 * 31 + i64(month - 7) * 30 + i64(day) - 1
    }
    return start + off
}

// Coptic & Ethiopic shared 13-month Alexandrian engine:
// 12 months of 30 days + month 13 of 5 days (6 when year mod 4 == 3).
// Coptic epoch: R.D. 103605 (0284-08-29 Julian)
// Ethiopic AM epoch: R.D. 2796 (0008-08-29 Julian)
// Ethiopic AA epoch: R.D. -2006054 (5493 BCE-08-29 Julian)
AlexandrianToRd(epoch_rd: i64, year: i32, month: u8, day: u8): i64 {
    y := i64(year)
    return epoch_rd - 1 + 365 * (y - 1) + FloorDiv(y, 4) + 30 * i64(month - 1) + i64(day)
}

AlexandrianFromRd(epoch_rd: i64, rd: i64): (year: i32, month: u8, day: u8, doy: u16, leap: bool) {
    y := FloorDiv(4 * (rd - epoch_rd) + 1463, 1461)
    y_start := AlexandrianToRd(epoch_rd, Trunc[i32](y), 1, 1)
    doy0 := rd - y_start
    month := Trunc[u8](doy0 / 30 + 1)
    day := Trunc[u8](doy0 % 30 + 1)
    leap := FloorMod(y, 4) == 3
    return (year: Trunc[i32](y), month, day, doy: Trunc[u16](doy0 + 1), leap)
}

FromEpochCoptic(epoch_days: i64): CalendarDate {
    rd := RdFromEpochDays(epoch_days)
    r := AlexandrianFromRd(103605, rd)
    dim: u8 = if r.month < 13 { 30 } else if r.leap { 6 } else { 5 }
    return CalendarDate(
        cal: CalendarId.Coptic,
        year: r.year,
        era: "am",
        era_year: EraYear(r.year),
        era_idx: 0,
        month: r.month,
        month_code: MonthCodeStr(r.month, false),
        is_leap_month: false,
        cldr_month_idx: r.month - 1,
        day: r.day,
        day_of_week: WeekdayFromEpochDays(epoch_days),
        day_of_year: r.doy,
        days_in_month: dim,
        days_in_year: if r.leap { 366 } else { 365 },
        months_in_year: 13,
        in_leap_year: r.leap,
    )
}

ToEpochCoptic(year: i32, month: u8, day: u8): i64 {
    return EpochDaysFromRd(AlexandrianToRd(103605, year, month, day))
}

FromEpochEthiopic(epoch_days: i64, amete_alem: bool): CalendarDate {
    rd := RdFromEpochDays(epoch_days)
    epoch: i64 = if amete_alem { -2006079 } else { 2796 }
    r := AlexandrianFromRd(epoch, rd)
    dim: u8 = if r.month < 13 { 30 } else if r.leap { 6 } else { 5 }
    var era := "am"
    var era_year := r.year
    var era_idx: u8 = 1
    if amete_alem {
        era = "aa"
        era_year = r.year
        era_idx = 0
    } else if r.year <= 0 {
        era = "aa"
        era_year = r.year + 5500
        era_idx = 0
    }
    return CalendarDate(
        cal: if amete_alem { CalendarId.Ethioaa } else { CalendarId.Ethiopic },
        year: r.year,
        era,
        era_year: EraYear(era_year),
        era_idx,
        month: r.month,
        month_code: MonthCodeStr(r.month, false),
        is_leap_month: false,
        cldr_month_idx: r.month - 1,
        day: r.day,
        day_of_week: WeekdayFromEpochDays(epoch_days),
        day_of_year: r.doy,
        days_in_month: dim,
        days_in_year: if r.leap { 366 } else { 365 },
        months_in_year: 13,
        in_leap_year: r.leap,
    )
}

ToEpochEthiopic(year: i32, month: u8, day: u8, amete_alem: bool): i64 {
    epoch: i64 = if amete_alem { -2006079 } else { 2796 }
    return EpochDaysFromRd(AlexandrianToRd(epoch, year, month, day))
}

// =========================================================================
// Astronomical Solar Longitude + Persian (Solar Hijri) Calendar
// =========================================================================
// Computes apparent solar longitude in degrees [0, 360) for a Julian Ephemeris Day (JDE).
// The equinox day and Chinese solar terms share this calculation.
const Deg2Rad: f64 = 0.017453292519943295

NormDeg360(deg: f64): f64 {
    var d := deg - math.Floor(deg / 360.0) * 360.0
    if d < 0.0 {
        d += 360.0
    }
    return d
}

// Keep the slow astronomical corrections within 100 centuries of J2000.
// At that bound Delta T stays below four days and the lunar polynomial
// stays within two days of the mean new moon. Extrapolating the higher
// powers to the ends of an i64 timestamp loses entire years. Continue
// the mean motions there so the dates remain invertible approximations.
CorrectionCenturies(t: f64): f64 {
    return if t < -100.0 { -100.0 } else if t > 100.0 { 100.0 } else { t }
}

// DeltaT (TT - UT) in seconds using Meeus/Espenak polynomial approximation.
DeltaTSec(greg_year: f64): f64 {
    if greg_year >= 2005.0 && greg_year <= 2050.0 {
        t := greg_year - 2000.0
        return 62.92 + 0.32217 * t + 0.005589 * t * t
    }
    if greg_year >= 1986.0 && greg_year < 2005.0 {
        t := greg_year - 2000.0
        return 63.86 + 0.3345 * t - 0.060374 * t * t + 0.0017275 * t * t * t + 0.000651814 * t * t * t * t
    }
    if greg_year >= 1900.0 && greg_year < 1986.0 {
        t := (greg_year - 1900.0) / 100.0
        return -2.79 + 1.494119 * (greg_year - 1900.0) - 0.0598939 * t * t * 100.0 + 0.0061966 * t * t * t * 100.0
    }
    u := CorrectionCenturies((greg_year - 2000.0) / 100.0) + 1.8
    return -20.0 + 32.0 * u * u
}

// Apparent solar longitude in degrees [0, 360) at Julian Ephemeris Day `jde`.
SolarLongitudeDeg(jde: f64): f64 {
    centuries := (jde - 2451545.0) / 36525.0
    t := CorrectionCenturies(centuries)
    // Outside the model, advance one orbit per mean Gregorian year.
    extra := (centuries - t) * (360.0 * 36525.0 / 365.2425)
    l0 := NormDeg360(280.46646 + 36000.76983 * t + 0.0003032 * t * t + extra)
    m := NormDeg360(357.52911 + 35999.05029 * t - 0.0001537 * t * t + extra)
    mrad := m * Deg2Rad
    c := (1.914602 - 0.004817 * t - 0.000014 * t * t) * math.Sin(mrad) +
        (0.019993 - 0.000101 * t) * math.Sin(2.0 * mrad) +
        0.000289 * math.Sin(3.0 * mrad)
    true_lon := l0 + c
    omega := (125.04 - 1934.136 * t) * Deg2Rad
    app := true_lon - 0.00569 - 0.00478 * math.Sin(omega)
    return NormDeg360(app)
}

// Finds JDE when solar longitude equals `target_deg` near `approx_jde` via Newton-Raphson.
FindSolarLongitudeJde(approx_jde: f64, target_deg: f64): f64 {
    var jde := approx_jde
    for _ in 0..8 {
        lon := SolarLongitudeDeg(jde)
        var diff := target_deg - lon
        for diff > 180.0 { diff -= 360.0 }
        for diff < -180.0 { diff += 360.0 }
        if diff > -0.00001 && diff < 0.00001 {
            break
        }
        // Sun moves ~0.985647 deg/day; exact step = 58.0 * sin(diff)
        jde += 58.0 * math.Sin(diff * Deg2Rad)
    }
    return jde
}

// Persian Nowruz (Farvardin 1) as Unix epoch days for continuous Persian year `index` (astronomical Teheran UTC+3:30).
// Matches ICU4X / Reingold-Dershowitz astronomical Persian calendar:
// Farvardin 1 is the day in Iran Standard Time (UTC+3:30) containing the vernal equinox,
// or the following day if the vernal equinox occurs at or after 12:00 apparent solar noon (UTC+3:30).
PersianNewYearEpoch(index: i32): i64 {
    gy := i64(index) + 621
    // Approximate JDE of vernal equinox (March 20.5 of Gregorian year gy).
    approx_epoch := EpochDaysFromIso(IsoDate(year: Trunc[i32](gy), month: 3, day: 20))
    approx_jde := Cast[f64](approx_epoch) + 2440587.5 + 0.5
    eq_jde := FindSolarLongitudeJde(approx_jde, 0.0)
    // Convert JDE (TT) to UT Unix days (midnight UT = .0), then to Iran Standard Time (UTC + 3.5h = 52.5°E).
    ut_days := eq_jde - 2440587.5 - DeltaTSec(Cast[f64](gy)) / 86400.0
    // Equation of time at vernal equinox is ~ -7.5 minutes; apparent solar noon at 52.5°E is ~08:37:30 UT.
    // Reingold-Dershowitz / ICU4X rule: compare equinox instant against Teheran midday (12:00 UTC+3:30 = 08:30 UT).
    iran_days := ut_days + 3.5 / 24.0
    day_floor := Cast[i64](math.Floor(iran_days))
    frac := iran_days - Cast[f64](day_floor)
    // If equinox occurs at or after Teheran midday (12:00 local, adjusted for equation of time ~12:07),
    // Nowruz starts the next calendar day.
    return if frac >= 0.5052 { day_floor + 1 } else { day_floor }
}

PersianDaysInMonth(py: i32, month: u8, leap: bool): u8 {
    if month <= 6 {
        return 31
    }
    if month <= 11 {
        return 30
    }
    return if leap { 30 } else { 29 }
}

FromEpochPersian(epoch_days: i64): CalendarDate {
    // Year i begins in ISO year i + 621, with i = 0 denoting the
    // Persian year immediately before 1. Use a continuous index until
    // the final conversion so neither neighboring year is counted twice.
    iso := IsoFromEpochDays(epoch_days)
    var index := iso.year - 621
    var start := PersianNewYearEpoch(index)
    if epoch_days < start {
        index -= 1
        start = PersianNewYearEpoch(index)
    }
    next_start := PersianNewYearEpoch(index + 1)
    py := if index <= 0 { index - 1 } else { index }
    diy := int(next_start - start)
    leap := diy == 366
    doy0 := int(epoch_days - start)
    var month: u8 = 1
    var day: u8 = 1
    if doy0 < 6 * 31 {
        month = Trunc[u8](doy0 / 31 + 1)
        day = Trunc[u8](doy0 % 31 + 1)
    } else {
        rem := doy0 - 6 * 31
        month = Trunc[u8](rem / 30 + 7)
        day = Trunc[u8](rem % 30 + 1)
    }
    return CalendarDate(
        cal: CalendarId.Persian,
        year: py,
        era: "ap",
        era_year: EraYear(py),
        era_idx: 0,
        month,
        month_code: MonthCodeStr(month, false),
        is_leap_month: false,
        cldr_month_idx: month - 1,
        day,
        day_of_week: WeekdayFromEpochDays(epoch_days),
        day_of_year: Trunc[u16](doy0 + 1),
        days_in_month: PersianDaysInMonth(py, month, leap),
        days_in_year: Trunc[u16](diy),
        months_in_year: 12,
        in_leap_year: leap,
    )
}

ToEpochPersian(py: i32, month: u8, day: u8): i64 {
    index := if py < 0 { py + 1 } else if py == 0 { 1 } else { py }
    start := PersianNewYearEpoch(index)
    var off: i64 = 0
    if month <= 6 {
        off = i64(month - 1) * 31 + i64(day) - 1
    } else {
        off = 6 * 31 + i64(month - 7) * 30 + i64(day) - 1
    }
    return start + off
}
