// Why: signed years cross multiple calendar epochs and a single ordinal
// month can be a repeat of its predecessor.
// What: era, Persian new year and month-code boundaries.
// How: round-trip the first and last days and check adjacent signed years.

test "Calendar edge maps the day before Meiji to the Gregorian era" {
    old := FromIso(CalendarId.Japanese, IsoDate(year: 1868, month: 9, day: 7))
    first := FromIso(CalendarId.Japanese, IsoDate(year: 1868, month: 9, day: 8))
    bce := FromIso(CalendarId.Japanese, IsoDate(year: 0, month: 12, day: 31))
    Assert(old.year == 1868 && old.era == "ce" && old.era_year == 1868 && old.era_idx == 6)
    Assert(first.era == "meiji" && first.era_year == 1 && first.era_idx == 0)
    Assert(bce.era == "bce" && bce.era_year == 1 && bce.era_idx == 5)
}

test "Calendar edge skips Persian year zero in both directions" {
    cal := CalendarId.Persian
    start := ToEpochDays(cal, 1, 1, 1)
    last := FromEpochDays(cal, start - 1)
    Assert(last.year == -1 && last.month == 12 && last.day == last.days_in_month)
    Assert(ToEpochDays(cal, -1, 12, last.day) == start - 1)
    first := FromEpochDays(cal, start)
    Assert(first.year == 1 && first.month == 1 && first.day == 1)
    Assert(ToIsoFromMonthCode(cal, 0, "M01", 1).IsNone())
    for y in [-4096, -1234, -622, -621, -600, -100, -3, -2, -1, 1, 2, 3, 1399, 1403] {
        year := Cast[i32](y)
        first_day := ToEpochDays(cal, year, 1, 1)
        next_year := if year == -1 { 1 } else { year + 1 }
        past := ToEpochDays(cal, next_year, 1, 1)
        Assert(past - first_day == 365 || past - first_day == 366)
        for offset in 0..int(past - first_day) {
            day := first_day + i64(offset)
            d := FromEpochDays(cal, day)
            Assert(d.year == year && d.month >= 1 && d.month <= 12)
            Assert(d.day >= 1 && d.day <= d.days_in_month)
            Assert(i64(d.days_in_year) == past - first_day && int(d.day_of_year) == offset + 1)
            Assert(ToEpochDays(cal, d.year, d.month, d.day) == day)
        }
    }
}

test "Calendar edge Persian dates at the ends of the millisecond range" {
    days: [6]i64 = [
        -106_751_991_168,
        -100_000_000,
        -20_000_000,
        20_000_000,
        100_000_000,
        106_751_991_167,
    ]
    for epoch in days {
        cd := FromEpochDays(CalendarId.Persian, epoch)
        Assert(cd.year != 0 && cd.month >= 1 && cd.month <= 12)
        Assert(cd.day > 0 && cd.day <= cd.days_in_month)
        Assert(cd.days_in_year == 365 || cd.days_in_year == 366)
        Assert(ToEpochDays(cd.cal, cd.year, cd.month, cd.day) == epoch)
    }
}

test "Calendar edge neighboring lunar years agree across the correction bounds" {
    for y in [-292_270_000, -8001, -8000, -7999, 11999, 12000, 12001, 292_270_000] {
        year := Cast[i32](y)
        for korean in [false, true] {
            lay := ComputeEastAsianYear(year, korean)
            next := ComputeEastAsianYear(year + 1, korean)
            Assert(lay.next_year_day == next.new_year_day)
            Assert(lay.month_count == 12 || lay.month_count == 13)
            Assert((lay.month_count == 13) == (lay.leap_month_ord > 0))
            for j in 0..int(lay.month_count) {
                len := lay.month_starts[j + 1] - lay.month_starts[j]
                Assert(len == 29 || len == 30)
            }
        }
    }
}

test "Calendar edge negative dates keep single era years positive" {
    for cal in [CalendarId.Persian, CalendarId.Indian, CalendarId.Coptic, CalendarId.Buddhist,
        CalendarId.Ethioaa, CalendarId.Hebrew] {
        epoch := ToEpochDays(cal, -42, 1, 1)
        projected := FromEpochDays(cal, epoch)
        Assert(projected.year == -42 && projected.era_year == 1)
        Assert(projected.month == 1 && projected.day == 1)
    }
    ancient := FromIso(CalendarId.Ethiopic, IsoDate(year: -6000, month: 1, day: 1))
    Assert(ancient.year < -5500 && ancient.era_year == 1)
    before := FromIso(CalendarId.Gregory, IsoDate(year: -44, month: 3, day: 15))
    Assert(before.year == -44 && before.era_year == 45 && before.era == "bce")
}

test "Calendar edge negative January and March dates preserve the month and day" {
    for y in [-5000, -1000, -622, -400, -100, -44, -1, 0, 1, 620, 621, 622, 623] {
        for m in [1, 2, 3, 4, 12] {
            iso := IsoDate(year: Cast[i32](y), month: Cast[u8](m), day: 1)
            d := FromIso(CalendarId.Persian, iso)
            Assert(d.year != 0 && d.month >= 1 && d.month <= 12)
            Assert(d.day >= 1 && d.day <= d.days_in_month)
            back := ToIso(d.cal, d.year, d.month, d.day)
            Assert(back.year == iso.year && back.month == iso.month && back.day == iso.day)
        }
    }
}
