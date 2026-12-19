// Why: Gregorian day arithmetic must work outside the wall clock's range
// and report an error for every invalid field, day count or delta.
//
// What: CivilDate tests for the epoch, leap days, bounds, ordering and the
// separation between calendar days and zone transitions.
//
// How: pin known day numbers and transition instants, including a leap day
// computed at compile time. Exercise both directions at both endpoints.

const CivilLeapDay = CivilDate.New(2000, 3, 1).Must().AddDays(-1).Must()

RefusesCivilDate(y: i32, m: int, d: int): bool {
    _ = CivilDate.New(y, m, d) else return true
    return false
}

RefusesCivilDays(days: i64): bool {
    _ = CivilDate.FromDays(days) else return true
    return false
}

RefusesCivilDelta(d: CivilDate, delta: i64): bool {
    _ = d.AddDays(delta) else return true
    return false
}

test "CivilDate counts days on both sides of the epoch and year zero" (sys: &System) {
    epoch := Zero[CivilDate]()
    Assert(epoch.Days() == 0 && epoch.Weekday() == 4)
    before := try CivilDate.New(1969, 12, 31)
    Assert(before.Days() == -1 && before.Weekday() == 3)
    Assert(before.Less(&epoch) && !epoch.Less(&before) && !epoch.Less(&epoch))
    Assert(before.AddDays(1).Must().Eq(&epoch))
    Assert(CivilDate.FromDays(-4).Must().Weekday() == 0)
    Assert(CivilDate.FromDays(-5).Must().Weekday() == 6)
    Assert(CivilDate.New(2026, 3, 29).Must().Weekday() == 0)

    bce := try CivilDate.New(-1, 12, 31)
    Assert(bce.Days() == -719_529)
    (year, month, day) := bce.AddDays(1).Must().Fields()
    Assert(year == 0 && month == 1 && day == 1)
    Assert(CivilDate.New(0, 2, 29).Must().Days() == -719_469)
    var dates := Set[CivilDate].New(sys.arena)
    Assert(try dates.Add(bce))
    Assert(dates.Has(&CivilDate.FromDays(-719_529).Must()))
    Assert(!dates.Has(&before))
}

test "CivilDate checks month lengths and leap centuries without carrying fields" {
    Assert(CivilLeapDay.Days() == 11_016 && CivilLeapDay.DaysInMonth() == 29)
    Assert(CivilDate.New(-400, 2, 29).Must().DaysInMonth() == 29)
    Assert(CivilDate.New(2028, 2, 29).Must().DaysInMonth() == 29)
    Assert(CivilDate.New(2100, 2, 1).Must().DaysInMonth() == 28)
    for y in [-100, 1900, 2023, 2100] {
        Assert(RefusesCivilDate(Cast[i32](y), 2, 29))
    }
    for n in [-9_223_372_036_854_775_807 - 1, -1, 0, 32, 9_223_372_036_854_775_807] {
        Assert(RefusesCivilDate(2000, n, 1))
        Assert(RefusesCivilDate(2000, 1, n))
    }
    Assert(RefusesCivilDate(2000, 13, 1))
    Assert(RefusesCivilDate(2000, 2, 30))
    Assert(RefusesCivilDate(2000, 4, 31))
}

test "CivilDate rejects overflow at both ends even for extreme i64 deltas" {
    lo := try CivilDate.New(-2_147_483_648, 1, 1)
    hi := try CivilDate.New(2_147_483_647, 12, 31)
    Assert(lo.Days() == MinCivilDay && hi.Days() == MaxCivilDay)
    Assert(lo.Less(&hi) && !lo.Eq(&hi))
    span := MaxCivilDay - MinCivilDay
    Assert(lo.AddDays(span).Must().Eq(&hi))
    Assert(hi.AddDays(-span).Must().Eq(&lo))
    Assert(RefusesCivilDelta(lo, -1) && RefusesCivilDelta(hi, 1))
    Assert(RefusesCivilDelta(lo, span + 1) && RefusesCivilDelta(hi, -span - 1))
    Assert(RefusesCivilDays(MinCivilDay - 1) && RefusesCivilDays(MaxCivilDay + 1))
    for n in [MinNanos, MaxNanos] {
        Assert(RefusesCivilDays(n))
        Assert(RefusesCivilDelta(lo, n) && RefusesCivilDelta(hi, n))
    }
    Assert(lo.AddDays(0).Must().Eq(&lo) && hi.AddDays(0).Must().Eq(&hi))
}

test "CivilDate leaves gaps and both occurrences of a fold to the zone" {
    z := ZoneOf(ParseRule("EST5EDT,M3.2.0,M11.1.0".AsBytes()).Must())
    spring := try CivilDate.New(2024, 3, 10)
    autumn := try CivilDate.New(2024, 11, 3)
    Assert(z.ResolveAllSec(spring.Days() * SecondsPerDay + 2 * 3600 + 1800).count == 0)
    both := z.ResolveAllSec(autumn.Days() * SecondsPerDay + 3600 + 1800)
    Assert(both.count == 2 && both.t0 == 1_730_611_800 && both.t1 == 1_730_615_400)
    for date in [spring, autumn] {
        tomorrow := try date.AddDays(1)
        start := try z.ResolveSec(date.Days() * SecondsPerDay)
        end := try z.ResolveSec(tomorrow.Days() * SecondsPerDay)
        hours := if date.Eq(&spring) { 23 } else { 25 }
        Assert(end - start == i64(hours) * 3600)
    }
}
