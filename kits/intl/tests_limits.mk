// Why: a valid duration can exceed i64 when scaled to nanoseconds.
// What: exact digital, unit and timestamp output at integer boundaries.
// How: exercise both baked providers with independently calculated values.

import datetime
import duration
import locale

const LowI64: i64 = -9_223_372_036_854_775_807 - 1
const HighI64: i64 = 9_223_372_036_854_775_807

test "Intl limits in digital seconds and subsecond carries" (sys: &System) {
    var a := try Arena.New(sys.heap)
    defer a.Free()
    req: [1]str = ["en"]
    for p in [BakedFull(), BakedMinimal()] {
        en := try locale.LookupMatcher(&a, &p, &req, "en")
        var opts := duration.DurationOptions.Default()
        opts.style = duration.DurationStyle.Digital
        fmt := duration.DurationFormat.New(&p, &en, opts)
        edge := duration.Duration(seconds: 9_223_372_036, nanoseconds: 854_775_808, ..zero)
        Assert(try fmt.Format(&a, edge) == "0:9223372036.854775808")
        big := duration.Duration(
            seconds: 10_000_000_000,
            milliseconds: 999,
            microseconds: 999,
            nanoseconds: 1001,
            ..zero
        )
        Assert(try fmt.Format(&a, big) == "0:10000000001.000000001")
        high := duration.Duration(
            seconds: HighI64, milliseconds: HighI64, microseconds: HighI64, nanoseconds: HighI64, ..zero
        )
        Assert(try fmt.Format(&a, high) == "0:9232604641487039474.437582807")
        low := duration.Duration(
            seconds: LowI64, milliseconds: LowI64, microseconds: LowI64, nanoseconds: LowI64, ..zero
        )
        Assert(try fmt.Format(&a, low) == "-0:9232604641487039475.438583808")
        Assert(try fmt.Format(&a, duration.Duration(nanoseconds: -1, ..zero)) == "-0:00.000000001")
        Assert(try fmt.Format(
            &a,
            duration.Duration(minutes: LowI64, ..zero),
        ) == "-9223372036854775808:00")
    }
}

test "Intl limits preserve one sign in unit fields" (sys: &System) {
    var a := try Arena.New(sys.heap)
    defer a.Free()
    req: [1]str = ["en"]
    p := BakedFull()
    en := try locale.LookupMatcher(&a, &p, &req, "en")
    var opts := duration.DurationOptions.Default()
    opts.style = duration.DurationStyle.Long
    fmt := duration.DurationFormat.New(&p, &en, opts)
    d := duration.Duration(hours: -1, seconds: LowI64, ..zero)
    Assert(try fmt.Format(&a, d) == "-1 hour, 9,223,372,036,854,775,808 seconds")
}

test "Intl limits decompose both i64 millisecond endpoints" (sys: &System) {
    var a := try Arena.New(sys.heap)
    defer a.Free()
    req: [1]str = ["en"]
    for p in [BakedFull(), BakedMinimal()] {
        en := try locale.LookupMatcher(&a, &p, &req, "en")
        var opts := datetime.DateTimeOptions.Default()
        opts.time_zone = "UTC"
        opts.hour_cycle = some(locale.HourCycle.H23)
        opts.hour = datetime.FieldWidth.TwoDigit
        opts.minute = datetime.FieldWidth.TwoDigit
        opts.second = datetime.FieldWidth.TwoDigit
        opts.fractional_second_digits = 3
        fmt := try datetime.DateTimeFormat.New(&a, &p, &en, opts)
        Assert(try fmt.FormatEpochMs(&a, LowI64) == "16:47:04.192")
        Assert(try fmt.FormatEpochMs(&a, HighI64) == "07:12:55.807")
        Assert(try fmt.FormatEpochMs(&a, -1) == "23:59:59.999")
    }
}
