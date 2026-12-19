// Why: daylight-saving transitions are where schedulers go wrong.
//
// What: tests of skipped and repeated local times, half-hour and whole-day
// jumps, an impossible schedule, leap years and the endpoints of time.Time.
//
// How: builds daily specs with Daily and checks Next against known instants.

import std.time
import std.time.tzdata
import src.crontab

/// A spec of one minute and hour on every day.
Daily(hour: int, minute: int): crontab.Spec {
    return crontab.Spec(
        minutes: u64(1) << Cast[u64](minute),
        hours: u64(1) << Cast[u64](hour),
        days: 0xfffffffe,
        months: 0x1ffe,
        weekdays: 0x7f,
        any_day: true,
        any_weekday: true,
    )
}

test "a local time a spring transition skips resolves to the transition" (sys: &System) {
    z := try time.Zone.Load(sys.arena, sys.io, "Europe/Berlin", some(tzdata.Database))
    date := try time.CivilDate.New(2026, 3, 29)
    f := Resolve(&z, date, 2, 30).Must()
    Assert(f.fit == Fit.Skipped)
    Assert(f.at.UnixNanos() == 1_774_746_000_000_000_000)
}

test "a local time an autumn transition repeats resolves to its first occurrence" (sys: &System) {
    z := try time.Zone.Load(sys.arena, sys.io, "Europe/Berlin", some(tzdata.Database))
    date := try time.CivilDate.New(2026, 10, 25)
    f := Resolve(&z, date, 2, 30).Must()
    Assert(f.fit == Fit.Repeated)
    // 02:30 at +02:00 is 00:30 UTC; the second 02:30, at +01:00, is 01:30
    Assert(f.at.Unix() == 1_792_888_200)
}

test "Lord Howe's half-hour transition is found to the second" (sys: &System) {
    z := try time.Zone.Load(sys.arena, sys.io, "Australia/Lord_Howe", some(tzdata.Database))
    date := try time.CivilDate.New(2026, 10, 4)
    f := Resolve(&z, date, 2, 15).Must()
    Assert(f.fit == Fit.Skipped)
    Assert(f.at.Unix() == 1_791_041_400)
}

test "a schedule that never comes round gives none" (sys: &System) {
    z := time.Zone.Utc()
    var spec := Daily(0, 0)
    spec.days = u64(1) << 31
    spec.months = u64(1) << 2
    spec.any_day = false
    Assert(Next(&spec, &z, time.FromUnix(0, 0)).IsNone())
    _ = sys
}

test "an entry fires once when two of its times meet at a transition" (sys: &System) {
    z := try time.Zone.Load(sys.arena, sys.io, "Europe/Berlin", some(tzdata.Database))
    var spec := Daily(2, 0)
    spec.hours = (u64(1) << 2) | (u64(1) << 3)
    start := time.FromUnix(1_774_742_400, 0)
    first := Next(&spec, &z, start).Must()
    second := Next(&spec, &z, first.at).Must()
    Assert(first.fit == Fit.Skipped)
    // 03:00 is the transition itself, so the next fire is the next day's 02:00
    Assert(second.at.Unix() == 1_774_828_800)
}

test "cron calendar finds leap day across 2100" {
    z := time.Zone.Utc()
    var spec := Daily(0, 0)
    spec.days = u64(1) << 29
    spec.months = u64(1) << 2
    spec.any_day = false
    after := try time.ParseRfc3339("2096-02-29T00:00:00Z")
    f := Next(&spec, &z, after).Must()
    Assert(f.at.Unix() == 4_233_686_400)
}

test "cron calendar fires at the transition even when a whole day is skipped" (sys: &System) {
    // At 10:00 UTC, Apia went from December 29 at -10 to December 31 at +14.
    z := try time.Zone.Load(sys.arena, sys.io, "Pacific/Apia", some(tzdata.Database))
    var spec := Daily(23, 30)
    spec.days = u64(1) << 30
    spec.any_day = false
    after := try time.ParseRfc3339("2011-12-30T08:00:00Z")
    f := Next(&spec, &z, after).Must()
    want := try time.ParseRfc3339("2011-12-30T10:00:00Z")
    Assert(f.fit == Fit.Skipped && f.at.Eq(&want))
}

test "cron calendar resolves pre-epoch dates and refuses saturated instants" {
    z := time.Zone.Utc()
    date := try time.CivilDate.New(1969, 12, 31)
    Assert(Resolve(&z, date, 23, 59).Must().at.Unix() == -60)
    Assert(Resolve(&z, date, 24, 0).IsNone())
    Assert(Resolve(&z, date, 0, 60).IsNone())
    early := try time.CivilDate.New(1677, 9, 21)
    late := try time.CivilDate.New(2262, 4, 11)
    Assert(Resolve(&z, early, 0, 12).IsNone())
    Assert(Resolve(&z, early, 0, 13).Must().at.Unix() == -9_223_372_020)
    Assert(Resolve(&z, late, 23, 47).Must().at.Unix() == 9_223_372_020)
    Assert(Resolve(&z, late, 23, 48).IsNone())
}

test "cron calendar never reports a saturated time as a transition" (sys: &System) {
    z := try time.Zone.Load(sys.arena, sys.io, "Europe/Berlin", some(tzdata.Database))
    changes := try Transitions(sys.arena, &z, 2263)
    Assert(changes.Len() == 0)
    // Only the spring change fits before time.Time ends in April.
    last := try Transitions(sys.arena, &z, 2262)
    Assert(last.Len() == 1)
    for change in &last {
        Assert(change.at.UnixNanos() % 1_000_000_000 == 0)
        Assert(change.from_offset == 3600 && change.to_offset == 7200)
    }
}
