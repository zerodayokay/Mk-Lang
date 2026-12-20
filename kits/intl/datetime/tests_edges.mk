// Why: day-period separators, era labels and calendar years interact
// with locale-specific pattern selection.
// What: test localized strings, calendar boundaries and numeric month parts.
// How: compare fixed UTC dates with their expected UTF-8 strings.

import blob
import calendar
import locale

test "Date format edge removes only the separator of a dropped day period" (sys: &System) {
    var a := try Arena.New(sys.heap)
    defer a.Free()
    h := locale.HourCycle.H23
    for input in ["h:mm a", "h:mm\u{a0}aaaa", "h:mm\u{202f}a", "a h:mm", "B\u{2009}h:mm", "h:mma"] {
        Assert(try ApplyHourCycleToPattern(&a, input, h, true) == "H:mm")
    }
    Assert(try ApplyHourCycleToPattern(&a, "h:mm a z", h, true) == "H:mm z")
    Assert(try ApplyHourCycleToPattern(&a, "d 'at' a h:mm", h, true) == "d 'at' H:mm")
    Assert(try ApplyHourCycleToPattern(&a, "h:mm 'a'", h, true) == "H:mm 'a'")
    Assert(try ApplyHourCycleToPattern(&a, "h:mm a", h, false) == "h:mm a")
    Assert(try ApplyHourCycleToPattern(&a, "h:mm a", locale.HourCycle.H24, true) == "k:mm")
    Assert(try ApplyHourCycleToPattern(&a, "h:mm a", locale.HourCycle.H11, true) == "K:mm a")
}

test "Date format edge Japanese dates before Meiji use localized Gregorian names" (sys: &System) {
    var a := try Arena.New(sys.heap)
    defer a.Free()
    req: [1]str = ["en"]
    for p in [blob.BakedFull(), blob.BakedMinimal()] {
        en := try locale.LookupMatcher(&a, &p, &req, "en")
        var opts := DateTimeOptions.Default()
        opts.calendar = "japanese"
        opts.year = FieldWidth.Numeric
        opts.era = FieldWidth.Short
        fmt := try DateTimeFormat.New(&a, &p, &en, opts)
        Assert(try fmt.FormatEpochMs(&a, -37_005 * 86_400_000) == "1868 AD")
        before := calendar.EpochDaysFromIso(calendar.IsoDate(year: -44, month: 3, day: 15))
        Assert(try fmt.FormatEpochMs(&a, before * 86_400_000) == "45 BC")
    }
    p := blob.BakedFull()
    en := try locale.LookupMatcher(&a, &p, &req, "en")
    jp := FindCalRecord(&p, en.locale_idx, "japanese")
    greg := FindCalRecord(&p, en.locale_idx, "gregory")
    for width in 0..3 {
        Assert(CalEraName(&p, jp, 5, width) == CalEraName(&p, greg, 0, width))
        Assert(CalEraName(&p, jp, 6, width) == CalEraName(&p, greg, 1, width))
    }
    Assert(CalEraName(&p, jp, 0, 0) == "Meiji")
    Assert(CalEraName(&p, jp, 4, 0) == "Reiwa")
}

test "Date format edge decomposes the entire millisecond range in every calendar" (sys: &System) {
    var a := try Arena.New(sys.heap)
    defer a.Free()
    p := blob.BakedFull()
    req: [1]str = ["en"]
    en := try locale.LookupMatcher(&a, &p, &req, "en")
    low: i64 = -9_223_372_036_854_775_807 - 1
    high: i64 = 9_223_372_036_854_775_807
    for name in ["iso8601", "gregory", "buddhist", "chinese", "coptic", "dangi",
        "ethioaa", "ethiopic", "hebrew", "indian", "islamic-civil", "islamic-tbla",
        "islamic-umalqura", "japanese", "persian", "roc", "islamic", "islamic-rgsa"] {
        var opts := DateTimeOptions.Default()
        opts.calendar = name
        fmt := try DateTimeFormat.New(&a, &p, &en, opts)
        Assert(fmt.cal.Str() == name)
        for ms in [low, -8_640_000_000_000_000, 8_640_000_000_000_000, high] {
            inst := fmt.DecomposeEpochMs(ms)
            cd := inst.cd
            Assert(cd.month >= 1 && cd.month <= cd.months_in_year)
            Assert(cd.day >= 1 && cd.day <= cd.days_in_month)
            Assert(cd.day_of_year >= 1 && cd.day_of_year <= cd.days_in_year)
            epoch := calendar.ToEpochDays(cd.cal, cd.year, cd.month, cd.day)
            expected := ms / 86_400_000 - (if ms % 86_400_000 < 0 { 1 } else { 0 })
            Assert(epoch == expected)
            if ms == low { Assert(inst.ms == 192) }
            if ms == high { Assert(inst.ms == 807) }
            output := try fmt.FormatEpochMs(&a, ms)
            Assert(output.Len() > 0)
        }
    }
}

test "Date format edge Asmera uses Asmara history and the local metazone name" (sys: &System) {
    var a := try Arena.New(sys.heap)
    defer a.Free()
    p := blob.BakedFull()
    req: [1]str = ["en"]
    en := try locale.LookupMatcher(&a, &p, &req, "en")
    for id in ["Africa/Asmera", "aFRICA/ASmara"] {
        var opts := DateTimeOptions.Default()
        opts.time_zone = id
        opts.hour = FieldWidth.Numeric
        opts.time_zone_name = TimeZoneNameStyle.Long
        fmt := try DateTimeFormat.New(&a, &p, &en, opts)
        Assert(fmt.tz_canonical == "Africa/Asmara")
        local := fmt.DecomposeEpochMs(-2_208_988_800_000)
        Assert(local.hour == 2 && local.minute == 35 && local.second == 20)
        parts := try fmt.FormatEpochMsToParts(&a, 1_705_320_000_000)
        var found := false
        for part in parts {
            if part.kind == DateTimePartKind.TimeZoneName {
                Assert(part.value == "East Africa Time")
                found = true
            }
        }
        Assert(found)
    }
}

test "Date format edge ISO years preserve sign and year zero" (sys: &System) {
    var a := try Arena.New(sys.heap)
    defer a.Free()
    p := blob.BakedFull()
    req: [1]str = ["en"]
    en := try locale.LookupMatcher(&a, &p, &req, "en")
    var opts := DateTimeOptions.Default()
    opts.calendar = "iso8601"
    opts.year = FieldWidth.Numeric
    fmt := try DateTimeFormat.New(&a, &p, &en, opts)
    years: [5]i32 = [-44, -1, 0, 1, 1999]
    expected: [5]str = ["-44", "-1", "0", "1", "1999"]
    for i in 0..5 {
        epoch := calendar.EpochDaysFromIso(calendar.IsoDate(year: years[i], month: 1, day: 1))
        parts := try fmt.FormatEpochMsToParts(&a, epoch * 86_400_000)
        Assert(parts.Len() == 1 && parts[0].kind == DateTimePartKind.Year)
        Assert(parts[0].value == expected[i])
    }
}

CheckMonthParts(
    a: &Arena,
    fmt: &DateTimeFormat,
    ms: i64,
    expected: str,
): OutOfMemory!void {
    var found := false
    for part in try fmt.FormatEpochMsToParts(a, ms) {
        if part.kind == DateTimePartKind.Month {
            Assert(!found && part.value == expected)
            found = true
        }
    }
    Assert(found)
}

test "Date format edge Chinese and Dangi use the numbered month across a leap" (sys: &System) {
    var a := try Arena.New(sys.heap)
    defer a.Free()
    p := blob.BakedFull()
    for cal in ["chinese", "dangi"] {
        for tag in ["en", "zh", "ko", "ja"] {
            req: [1]str = [tag]
            loc := try locale.LookupMatcher(&a, &p, &req, "en")
            var opts := DateTimeOptions.Default()
            opts.calendar = cal
            opts.month = FieldWidth.Numeric
            opts.day = FieldWidth.Numeric
            fmt := try DateTimeFormat.New(&a, &p, &loc, opts)
            leap := if tag == "en" { "4bis" } else if tag == "zh" { "闰4" } else if tag == "ko" { "윤4" } else { "閏4" }
            try CheckMonthParts(&a, &fmt, 1_587_600_000_000, "4")
            try CheckMonthParts(&a, &fmt, 1_590_192_000_000, leap)
            try CheckMonthParts(&a, &fmt, 1_592_697_600_000, "5")
            if tag == "en" {
                opts.month = FieldWidth.TwoDigit
                opts.day = FieldWidth.Omit
                two := try DateTimeFormat.New(&a, &p, &loc, opts)
                Assert(try two.FormatEpochMs(&a, 1_590_192_000_000) == "04bis")
                opts.month = FieldWidth.Narrow
                narrow := try DateTimeFormat.New(&a, &p, &loc, opts)
                try CheckMonthParts(&a, &narrow, 1_590_192_000_000, "4b")
                opts.month = FieldWidth.Long
                full := try DateTimeFormat.New(&a, &p, &loc, opts)
                try CheckMonthParts(&a, &full, 1_590_192_000_000, "Fourth Monthbis")
            }
        }
    }
}
