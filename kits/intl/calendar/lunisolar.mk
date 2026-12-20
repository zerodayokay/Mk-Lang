// Why: implements bidirectional lunisolar and lunar calendar conversions
// for the remaining 8 ECMA-402/Temporal calendars: hebrew, islamic-civil,
// islamic-tbla, islamic-umalqura, islamic, islamic-rgsa, chinese, and dangi.
//
// What: internal FromEpoch* / ToEpoch* helpers for Hebrew (Molad + 4 Dechiyot),
// Tabular Islamic (Friday & Thursday epochs), Official KACST Umm al-Qura
// (1300-1500 AH table + fallback), and East Asian Chinese (UTC+8) / Dangi (UTC+9)
// astronomical lunisolar calendars.
//
// How: exact integer arithmetic for Hebrew & Islamic; official 201-year bitmask
// table for Umm al-Qura; Meeus lunar conjunction + solar longitude + Dongzhi
// solstice anchoring for Chinese and Dangi.

import std.math

// =========================================================================
// 1. Hebrew Calendar (Exact Molad Tishrei + All 4 Dechiyot)
// =========================================================================
// Epoch: R.D. -1373427 (1 Tishrei 1 AM = 7 Oct 3761 BCE Julian).

/// Returns true when Hebrew year `y` is a 13-month Metonic leap year.
export IsHebrewLeapYear(y: i32): bool {
    return FloorMod(7 * i64(y) + 1, 19) < 7
}

// Elapsed days from Hebrew epoch to Rosh Hashanah of year `y` (including Molad Zaken & Lo ADU).
HebrewDelay1(y: i64): i64 {
    months := FloorDiv(235 * y - 234, 19)
    parts := 12084 + 13753 * months
    var day := months * 29 + FloorDiv(parts, 25920)
    if FloorMod(3 * (day + 1), 7) < 3 {
        day += 1
    }
    return day
}

// Additional Dechiyot 3 (GaTRaD) and 4 (BeTuTaKPaT).
HebrewDelay2(y: i64): i64 {
    last := HebrewDelay1(y - 1)
    present := HebrewDelay1(y)
    next := HebrewDelay1(y + 1)
    if next - present == 356 {
        return 2
    }
    if present - last == 382 {
        return 1
    }
    return 0
}

// Rata Die of 1 Tishrei of Hebrew year `y`.
HebrewNewYearRd(y: i32): i64 {
    yi := i64(y)
    return -1373427 + HebrewDelay1(yi) + HebrewDelay2(yi)
}

HebrewDaysInYear(y: i32): i64 {
    return HebrewNewYearRd(y + 1) - HebrewNewYearRd(y)
}

// Returns number of days in ordinal month `ord` (1=Tishrei .. 12/13=Elul) of Hebrew year `y`.
HebrewMonthLen(y: i32, ord: u8, diy: i64, leap: bool): u8 {
    // 1=Tishrei(30), 2=Heshvan(29/30), 3=Kislev(29/30), 4=Tevet(29), 5=Shevat(30)
    if ord == 1 { return 30 }
    if ord == 2 {
        // Long Heshvan (30d) in complete years (355 or 385 days).
        return if diy == 355 || diy == 385 { 30 } else { 29 }
    }
    if ord == 3 {
        // Short Kislev (29d) in deficient years (353 or 383 days).
        return if diy == 353 || diy == 383 { 29 } else { 30 }
    }
    if ord == 4 { return 29 }
    if ord == 5 { return 30 }
    if leap {
        // 6=Adar I(30), 7=Adar II(29), 8=Nisan(30), 9=Iyar(29), 10=Sivan(30), 11=Tammuz(29), 12=Av(30), 13=Elul(29)
        if ord == 6 || ord == 8 || ord == 10 || ord == 12 { return 30 }
        return 29
    }
    // Common: 6=Adar(29), 7=Nisan(30), 8=Iyar(29), 9=Sivan(30), 10=Tammuz(29), 11=Av(30), 12=Elul(29)
    if ord == 7 || ord == 9 || ord == 11 { return 30 }
    return 29
}

FromEpochHebrew(epoch_days: i64): CalendarDate {
    rd := RdFromEpochDays(epoch_days)
    var y := Trunc[i32](FloorDiv(98496 * (rd + 1373427), 35975351))
    for HebrewNewYearRd(y + 1) <= rd {
        y += 1
    }
    for HebrewNewYearRd(y) > rd {
        y -= 1
    }
    start := HebrewNewYearRd(y)
    diy := HebrewNewYearRd(y + 1) - start
    leap := IsHebrewLeapYear(y)
    miy: u8 = if leap { 13 } else { 12 }
    var rem := int(rd - start)
    var ord: u8 = 1
    var dim: u8 = 30
    for ord <= miy {
        dim = HebrewMonthLen(y, ord, diy, leap)
        if rem < int(dim) {
            break
        }
        rem -= int(dim)
        ord += 1
    }
    day := Trunc[u8](rem + 1)
    // Temporal monthCode and CLDR ca-hebrew month index (0..12):
    // CLDR ca-hebrew has 13 entries: 1=Tishrei..5=Shevat, 6=Adar I, 7=Adar (or Adar II), 8=Nisan..13=Elul.
    var is_leap_m := false
    var mc := MonthCodeStr(ord, false)
    var cldr_m: u8 = ord - 1
    if leap {
        if ord == 6 {
            is_leap_m = true
            mc = "M05L"
            cldr_m = 5
        } else if ord >= 7 {
            mc = MonthCodeStr(ord - 1, false)
            cldr_m = ord - 1
        }
    } else if ord >= 6 {
        // Common year: ord 6 (Adar) -> CLDR index 6 (month "7"), ord 7 (Nisan) -> CLDR index 7 (month "8")...
        cldr_m = ord
    }
    return CalendarDate(
        cal: CalendarId.Hebrew,
        year: y,
        era: "am",
        era_year: EraYear(y),
        era_idx: 0,
        month: ord,
        month_code: mc,
        is_leap_month: is_leap_m,
        cldr_month_idx: cldr_m,
        day,
        day_of_week: WeekdayFromEpochDays(epoch_days),
        day_of_year: Trunc[u16](rd - start + 1),
        days_in_month: dim,
        days_in_year: Trunc[u16](diy),
        months_in_year: miy,
        in_leap_year: leap,
    )
}

ToEpochHebrew(y: i32, ord: u8, day: u8): i64 {
    start := HebrewNewYearRd(y)
    diy := HebrewNewYearRd(y + 1) - start
    leap := IsHebrewLeapYear(y)
    var off: i64 = 0
    var m: u8 = 1
    for m < ord {
        off += i64(HebrewMonthLen(y, m, diy, leap))
        m += 1
    }
    return EpochDaysFromRd(start + off + i64(day) - 1)
}

// =========================================================================
// 2. Islamic Tabular Calendars (`islamic-civil` Friday & `islamic-tbla` Thursday)
// =========================================================================

IsIslamicTabularLeap(y: i32): bool {
    return FloorMod(11 * i64(y) + 14, 30) < 11
}

IslamicTabularToRd(epoch_rd: i64, y: i32, m: u8, d: u8): i64 {
    yi := i64(y)
    mi := i64(m)
    return epoch_rd - 1 + 354 * (yi - 1) + FloorDiv(
        3 + 11 * yi,
        30,
    ) + 29 * (mi - 1) + FloorDiv(mi, 2) + i64(d)
}

FromEpochIslamicTabular(cal: CalendarId, epoch_days: i64, epoch_rd: i64): CalendarDate {
    rd := RdFromEpochDays(epoch_days)
    y := Trunc[i32](FloorDiv(30 * (rd - epoch_rd) + 10646, 10631))
    y_start := IslamicTabularToRd(epoch_rd, y, 1, 1)
    prior_days := rd - y_start
    var m := Trunc[u8](FloorDiv(11 * prior_days + 330, 325))
    if m < 1 { m = 1 }
    if m > 12 { m = 12 }
    var m_start := IslamicTabularToRd(epoch_rd, y, m, 1)
    if rd < m_start && m > 1 {
        m -= 1
        m_start = IslamicTabularToRd(epoch_rd, y, m, 1)
    }
    day := Trunc[u8](rd - m_start + 1)
    leap := IsIslamicTabularLeap(y)
    dim: u8 = if (m & 1) == 1 || (m == 12 && leap) { 30 } else { 29 }
    is_ah := y >= 1
    return CalendarDate(
        cal,
        year: y,
        era: if is_ah { "ah" } else { "bh" },
        era_year: if is_ah { y } else { 1 - y },
        era_idx: 0,
        month: m,
        month_code: MonthCodeStr(m, false),
        is_leap_month: false,
        cldr_month_idx: m - 1,
        day,
        day_of_week: WeekdayFromEpochDays(epoch_days),
        day_of_year: Trunc[u16](prior_days + 1),
        days_in_month: dim,
        days_in_year: if leap { 355 } else { 354 },
        months_in_year: 12,
        in_leap_year: leap,
    )
}

ToEpochIslamicTabular(y: i32, m: u8, d: u8, epoch_rd: i64): i64 {
    return EpochDaysFromRd(IslamicTabularToRd(epoch_rd, y, m, d))
}

// =========================================================================
// 3. Official KACST Umm al-Qura Calendar (`islamic-umalqura`, `islamic`, `islamic-rgsa`)
// =========================================================================
// Bit (m - 1) set => month m has 30 days, else 29 days.
// Covers 1300 AH (1882-11-12, Unix day -31826) through 1500 AH (2077-11-16).
const UmalquraEpoch1300: i64 = -31826
const UmalquraMinYear: i32 = 1300
const UmalquraMaxYear: i32 = 1500

const UmalquraMasks: [201]u16 = [
    0x555, 0x2ab, 0x937, 0x2b6, 0x576, 0x36c, 0xb55, 0xaaa, 0x956, 0x49e,
    0x95d, 0x2ba, 0x5b5, 0x3aa, 0xb4b, 0xa96, 0x52e, 0x2ad, 0x56d, 0xb5a,
    0x752, 0xf25, 0xe8a, 0xd16, 0xa56, 0xab5, 0x6b4, 0xda9, 0xb92, 0xb25,
    0x64b, 0xa9b, 0x35a, 0x6d9, 0x5d4, 0xda5, 0xd4a, 0xa95, 0x536, 0x975,
    0x2f4, 0x6e9, 0x6d4, 0x6a9, 0x535, 0x25d, 0x4bd, 0x9ba, 0x3b4, 0xb69,
    0xb2a, 0xa55, 0x4ad, 0xa5d, 0x2da, 0x6d9, 0xeaa, 0xe94, 0xd2a, 0xc56,
    0x4ae, 0xa6d, 0x56a, 0xd55, 0xd4a, 0xa93, 0x52b, 0xa5b, 0x53a, 0x6b5,
    0xea9, 0xd52, 0xd29, 0xa55, 0x4ad, 0x56d, 0xaea, 0x6e4, 0xed1, 0xda2,
    0xaaa, 0x95a, 0x2da, 0x5b9, 0xbb2, 0x764, 0x6c9, 0x555, 0x2ab, 0x4db,
    0xaba, 0x5b4, 0xda9, 0xd52, 0xaa5, 0x92d, 0x26d, 0x8ed, 0x2da, 0xad5,
    0xaa5, 0xa4b, 0x497, 0x937, 0x2b6, 0x975, 0xd69, 0xd52, 0xc95, 0x92b,
    0x25b, 0x4db, 0x9d5, 0x5d2, 0xda5, 0xd4a, 0xa95, 0x54d, 0xaad, 0x3aa,
    0xbd2, 0xbc4, 0xb89, 0xa95, 0x52d, 0x5ad, 0xb6a, 0x6d4, 0xdc9, 0xd92,
    0xaa6, 0x956, 0x2ae, 0x56d, 0x36a, 0xb55, 0xaaa, 0x94d, 0x49d, 0x95d,
    0x2ba, 0x5b5, 0x5aa, 0xd55, 0xa9a, 0x92e, 0x26e, 0x55d, 0xada, 0x6d4,
    0x6a5, 0xb27, 0xa4d, 0x4ad, 0x56d, 0xb5a, 0x754, 0xf49, 0xe92, 0xd26,
    0xa56, 0x356, 0x6b5, 0xbaa, 0xb92, 0xb25, 0x68b, 0xa9b, 0x55a, 0xada,
    0x5b4, 0xda9, 0xb52, 0xa9a, 0x536, 0x276, 0x575, 0xaf2, 0x6d4, 0x6a9,
    0x555, 0x2ad, 0x4bd, 0x9ba, 0x574, 0xb69, 0xb52, 0xa95, 0x52d, 0xa5d,
    0x4da, 0xad9, 0x6b2, 0xe95, 0xe2a, 0xc96, 0x92e, 0xaad, 0x56a, 0xd65,
    0xd4a,
]

UmalquraYearDays(idx: int): i64 {
    mask := UmalquraMasks[idx]
    var total: i64 = 12 * 29
    for m in 0..12 {
        if (mask & (u16(1) << Trunc[u16](m))) != 0 {
            total += 1
        }
    }
    return total
}

FromEpochIslamicUmalqura(cal: CalendarId, epoch_days: i64): CalendarDate {
    if epoch_days < UmalquraEpoch1300 {
        return FromEpochIslamicTabular(cal, epoch_days, 227015)
    }
    var cur := UmalquraEpoch1300
    for idx in 0..201 {
        ydays := UmalquraYearDays(idx)
        if epoch_days < cur + ydays {
            y := UmalquraMinYear + Trunc[i32](idx)
            mask := UmalquraMasks[idx]
            var rem := int(epoch_days - cur)
            var m: u8 = 1
            var dim: u8 = 29
            for m <= 12 {
                dim = if (mask & (u16(1) << u16(m - 1))) != 0 { 30 } else { 29 }
                if rem < int(dim) {
                    break
                }
                rem -= int(dim)
                m += 1
            }
            return CalendarDate(
                cal,
                year: y,
                era: "ah",
                era_year: y,
                era_idx: 0,
                month: m,
                month_code: MonthCodeStr(m, false),
                is_leap_month: false,
                cldr_month_idx: m - 1,
                day: Trunc[u8](rem + 1),
                day_of_week: WeekdayFromEpochDays(epoch_days),
                day_of_year: Trunc[u16](epoch_days - cur + 1),
                days_in_month: dim,
                days_in_year: Trunc[u16](ydays),
                months_in_year: 12,
                in_leap_year: ydays == 355,
            )
        }
        cur += ydays
    }
    return FromEpochIslamicTabular(cal, epoch_days, 227015)
}

ToEpochIslamicUmalqura(y: i32, m: u8, d: u8): i64 {
    if y < UmalquraMinYear || y > UmalquraMaxYear {
        return ToEpochIslamicTabular(y, m, d, 227015)
    }
    var cur := UmalquraEpoch1300
    target_idx := int(y - UmalquraMinYear)
    for idx in 0..target_idx {
        cur += UmalquraYearDays(idx)
    }
    mask := UmalquraMasks[target_idx]
    var k: u8 = 1
    for k < m {
        cur += if (mask & (u16(1) << u16(k - 1))) != 0 { 30 } else { 29 }
        k += 1
    }
    return cur + i64(d) - 1
}

// =========================================================================
// 4. East Asian Astronomical Lunisolar Calendars (`chinese` UTC+8 & `dangi` UTC+9)
// =========================================================================
// Meeus Astronomical Algorithms Ch. 49 (true new moon JDE accurate to ~2 minutes)
// paired with apparent solar longitude from solar.mk.

NewMoonJde(k_int: i64): f64 {
    k := Cast[f64](k_int)
    t := CorrectionCenturies(k / 1236.85)
    t2 := t * t
    t3 := t2 * t
    t4 := t3 * t
    jde := 2451550.09766 + 29.530588861 * k + 0.00015437 * t2 - 0.000000150 * t3 + 0.00000000073 * t4
    e := 1.0 - 0.002516 * t - 0.0000074 * t2
    m := NormDeg360(2.5534 + 29.10535670 * k - 0.0000014 * t2 - 0.00000011 * t3) * Deg2Rad
    mp := NormDeg360(201.5643 + 385.81693528 * k + 0.0107582 * t2 + 0.00001238 * t3 - 0.000000058 * t4) * Deg2Rad
    f := NormDeg360(160.7108 + 390.67050284 * k - 0.0016118 * t2 - 0.00000227 * t3 + 0.000000011 * t4) * Deg2Rad
    om := NormDeg360(124.7746 - 1.56375588 * k + 0.0020672 * t2 + 0.00000215 * t3) * Deg2Rad
    corr := -0.40720 * math.Sin(mp) +
        0.17241 * e * math.Sin(m) +
        0.01608 * math.Sin(2.0 * mp) +
        0.01039 * math.Sin(2.0 * f) +
        0.00739 * e * math.Sin(mp - m) -
        0.00514 * e * math.Sin(mp + m) +
        0.00208 * e * e * math.Sin(2.0 * m) -
        0.00111 * math.Sin(mp - 2.0 * f) -
        0.00057 * math.Sin(mp + 2.0 * f) +
        0.00056 * e * math.Sin(2.0 * mp + m) -
        0.00042 * math.Sin(3.0 * mp) +
        0.00042 * e * math.Sin(m + 2.0 * f) +
        0.00038 * e * math.Sin(m - 2.0 * f) -
        0.00024 * e * math.Sin(2.0 * mp - m) -
        0.00017 * math.Sin(om) -
        0.00007 * math.Sin(mp + 2.0 * m) +
        0.00004 * math.Sin(2.0 * mp - 2.0 * f) +
        0.00004 * math.Sin(3.0 * m) +
        0.00003 * math.Sin(mp + m - 2.0 * f) +
        0.00003 * math.Sin(2.0 * mp + 2.0 * f) -
        0.00003 * math.Sin(mp + m + 2.0 * f) +
        0.00003 * math.Sin(mp - m + 2.0 * f) -
        0.00002 * math.Sin(mp - m - 2.0 * f) -
        0.00002 * math.Sin(3.0 * mp + m) +
        0.00002 * math.Sin(4.0 * mp)
    return jde + corr
}

// Local calendar Unix day of a JDE instant in Chinese (UTC+8) or Korean (UTC+9) standard time.
EastAsianDayFromJde(jde: f64, is_korea: bool): i64 {
    approx_gy := 2000.0 + (jde - 2451545.0) / 365.2422
    ut_days := jde - 2440587.5 - DeltaTSec(approx_gy) / 86400.0
    tz_hours := if is_korea { 9.0 } else { 8.0 }
    return Cast[i64](math.Floor(ut_days + tz_hours / 24.0))
}

// Local Unix day of the winter solstice (Dongzhi, solar longitude 270 deg) in Gregorian year `gy`.
DongzhiDay(gy: i32, is_korea: bool): i64 {
    approx_epoch := EpochDaysFromIso(IsoDate(year: gy, month: 12, day: 21))
    jde := FindSolarLongitudeJde(Cast[f64](approx_epoch) + 2440587.5 + 0.5, 270.0)
    return EastAsianDayFromJde(jde, is_korea)
}

// Returns lunation index `k` of the new moon on or immediately before local Unix day `day`.
NewMoonOnOrBeforeK(day: i64, is_korea: bool): i64 {
    jde_approx := Cast[f64](day) + 2440587.5
    var k := Cast[i64](math.Floor((jde_approx - 2451550.09766) / 29.530588861))
    for EastAsianDayFromJde(NewMoonJde(k + 1), is_korea) <= day {
        k += 1
    }
    for EastAsianDayFromJde(NewMoonJde(k), is_korea) > day {
        k -= 1
    }
    return k
}

// Returns true when lunar month [m_start, m_end) contains NO major solar term (multiple of 30 deg).
HasNoMajorSolarTerm(m_start: i64, m_end: i64, is_korea: bool): bool {
    tz_hours := if is_korea { 9.0 } else { 8.0 }
    // Evaluate apparent solar longitude at start-of-day (00:00 local) for m_start and m_end.
    approx_gy := 1970.0 + Cast[f64](m_start) / 365.2422
    dt_days := DeltaTSec(approx_gy) / 86400.0
    jde0 := Cast[f64](m_start) - tz_hours / 24.0 + 2440587.5 + dt_days
    jde1 := Cast[f64](m_end) - tz_hours / 24.0 + 2440587.5 + dt_days
    z0 := Cast[i64](math.Floor(SolarLongitudeDeg(jde0) / 30.0))
    z1 := Cast[i64](math.Floor(SolarLongitudeDeg(jde1) / 30.0))
    return z0 == z1
}

struct EastAsianYearLayout {
    new_year_day: i64
    next_year_day: i64
    month_starts: [14]i64
    month_nums: [13]u8
    month_leaps: [13]bool
    month_count: u8
    leap_month_ord: u8 // 0 if no leap month, else 1..13
}

// Computes the full lunar year layout whose Chinese/Dangi New Year falls in Gregorian year `gy`.
ComputeEastAsianYear(gy: i32, is_korea: bool): EastAsianYearLayout {
    // Sui spans from Month 11 (containing Dongzhi of gy-1) through Month 11 (containing Dongzhi of gy),
    // and we also check the next Sui (gy -> gy+1) in case a leap month falls in month 11/12 after gy's Dongzhi.
    dz_prev := DongzhiDay(gy - 1, is_korea)
    dz_cur := DongzhiDay(gy, is_korea)
    dz_next := DongzhiDay(gy + 1, is_korea)

    k_m11_prev := NewMoonOnOrBeforeK(dz_prev, is_korea)
    k_m11_cur := NewMoonOnOrBeforeK(dz_cur, is_korea)
    k_m11_next := NewMoonOnOrBeforeK(dz_next, is_korea)

    // Find leap lunation k in Sui 1 (between k_m11_prev and k_m11_cur).
    // The prior winter's month 11 lies before every month of this
    // lunar year. A fixed negative sentinel could be a real lunation.
    var leap_k1 := k_m11_prev
    if k_m11_cur - k_m11_prev == 13 {
        var k := k_m11_prev + 1
        for k < k_m11_cur {
            ms := EastAsianDayFromJde(NewMoonJde(k), is_korea)
            me := EastAsianDayFromJde(NewMoonJde(k + 1), is_korea)
            if HasNoMajorSolarTerm(ms, me, is_korea) {
                leap_k1 = k
                break
            }
            k += 1
        }
    }
    // Find leap lunation k in Sui 2 (between k_m11_cur and k_m11_next).
    var leap_k2 := k_m11_prev
    if k_m11_next - k_m11_cur == 13 {
        var k := k_m11_cur + 1
        for k < k_m11_next {
            ms := EastAsianDayFromJde(NewMoonJde(k), is_korea)
            me := EastAsianDayFromJde(NewMoonJde(k + 1), is_korea)
            if HasNoMajorSolarTerm(ms, me, is_korea) {
                leap_k2 = k
                break
            }
            k += 1
        }
    }

    // Lunar New Year (Month 1 of year gy):
    // k_m11_prev is Month 11. Advance past Month 11, optional Leap 11, Month 12, optional Leap 12.
    var k_ny := k_m11_prev + 2
    if leap_k1 == k_m11_prev + 1 || leap_k1 == k_m11_prev + 2 {
        k_ny = k_m11_prev + 3
    }
    var k_next_ny := k_m11_cur + 2
    if leap_k2 == k_m11_cur + 1 || leap_k2 == k_m11_cur + 2 {
        k_next_ny = k_m11_cur + 3
    }

    var lay := EastAsianYearLayout(
        new_year_day: EastAsianDayFromJde(NewMoonJde(k_ny), is_korea),
        next_year_day: EastAsianDayFromJde(NewMoonJde(k_next_ny), is_korea),
        month_starts: [0; 14],
        month_nums: [0; 13],
        month_leaps: [false; 13],
        month_count: Trunc[u8](k_next_ny - k_ny),
        leap_month_ord: 0,
    )
    var mnum: u8 = 0
    for idx in 0..int(lay.month_count) {
        k := k_ny + i64(idx)
        lay.month_starts[idx] = EastAsianDayFromJde(NewMoonJde(k), is_korea)
        is_lp := (k == leap_k1) || (k == leap_k2)
        if is_lp {
            lay.month_nums[idx] = mnum
            lay.month_leaps[idx] = true
            lay.leap_month_ord = Trunc[u8](idx + 1)
        } else {
            mnum += 1
            lay.month_nums[idx] = mnum
            lay.month_leaps[idx] = false
        }
    }
    lay.month_starts[int(lay.month_count)] = lay.next_year_day
    return lay
}

FromEpochEastAsian(cal: CalendarId, epoch_days: i64, is_korea: bool): CalendarDate {
    iso := IsoFromEpochDays(epoch_days)
    var gy := iso.year
    var lay := ComputeEastAsianYear(gy, is_korea)
    if epoch_days < lay.new_year_day {
        gy -= 1
        lay = ComputeEastAsianYear(gy, is_korea)
    } else if epoch_days >= lay.next_year_day {
        gy += 1
        lay = ComputeEastAsianYear(gy, is_korea)
    }
    var ord: u8 = 1
    for i in 0..int(lay.month_count) {
        if epoch_days >= lay.month_starts[i] && epoch_days < lay.month_starts[i + 1] {
            ord = Trunc[u8](i + 1)
            break
        }
    }
    idx := int(ord) - 1
    mnum := lay.month_nums[idx]
    mle := lay.month_leaps[idx]
    day := Trunc[u8](epoch_days - lay.month_starts[idx] + 1)
    dim := Trunc[u8](lay.month_starts[idx + 1] - lay.month_starts[idx])
    diy := Trunc[u16](lay.next_year_day - lay.new_year_day)
    // Both Chinese and Dangi use related ISO/Gregorian year per Temporal / ECMA-402 / ICU4X.
    return CalendarDate(
        cal,
        year: gy,
        era: "",
        era_year: gy,
        era_idx: 0,
        month: ord,
        month_code: MonthCodeStr(mnum, mle),
        is_leap_month: mle,
        cldr_month_idx: if mnum >= 1 { mnum - 1 } else { 0 },
        day,
        day_of_week: WeekdayFromEpochDays(epoch_days),
        day_of_year: Trunc[u16](epoch_days - lay.new_year_day + 1),
        days_in_month: dim,
        days_in_year: diy,
        months_in_year: lay.month_count,
        in_leap_year: lay.month_count == 13,
    )
}

ToEpochEastAsian(year: i32, ord: u8, day: u8, is_korea: bool): i64 {
    lay := ComputeEastAsianYear(year, is_korea)
    idx := if ord >= 1 && ord <= lay.month_count { int(ord) - 1 } else { 0 }
    return lay.month_starts[idx] + i64(day) - 1
}

EastAsianMonthFromCode(year: i32, num: u8, leap: bool, is_korea: bool): ?u8 {
    lay := ComputeEastAsianYear(year, is_korea)
    for i in 0..int(lay.month_count) {
        if lay.month_nums[i] == num && lay.month_leaps[i] == leap {
            return some(Trunc[u8](i + 1))
        }
    }
    return none
}
