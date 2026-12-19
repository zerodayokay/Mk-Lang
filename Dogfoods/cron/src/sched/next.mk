// Why: the daemon needs the next instant each schedule fires in its zone,
// across daylight-saving transitions.
//
// What: Next, Fire, Fit, DayMatches and Resolve.
//
// How: as in cronie and Vixie cron, a local time a transition skipped runs
// once, at the transition; a local time a transition repeated runs once, at
// its first occurrence. An entry fires at most once at any instant, so
// `0 2 * * *` and `0 3 * * *` landing on one transition are two entries
// firing together, never one twice.

import src.crontab
import std.time

/// How a fire's local time sat against the zone's transitions.
export enum Fit {
    Exact
    Skipped
    Repeated
}

/// One fire: the instant, and how its local time was resolved.
export struct Fire {
    export at: time.Time
    export fit: Fit
}

/// How far ahead a schedule is searched: eight years and a day, so a
/// schedule of February 29 is found across a century year.
const SearchDays: i64 = 8 * 366 + 1

/// The first fire of `spec` in `z` strictly after `after`; none when it
/// never fires within SearchDays (`0 0 30 2 *`). O(days searched) day
/// tests, then O(1440) local times on a matching day.
export Next(spec: &crontab.Spec, z: &time.Zone, after: time.Time): ?Fire {
    local := after.In(z)
    first := time.CivilDate.New(local.year, local.month, local.day).Must()
    // a repeated hour can put an earlier wall time after `after`, so the
    // first day is searched from three hours before its wall time
    from := local.hour * 60 + local.minute - 180
    for k in 0..SearchDays {
        date := first.AddDays(k) else return none
        if !DayMatches(spec, date) {
            continue
        }
        for h in 0..24 {
            if spec.hours & (u64(1) << Cast[u64](h)) == 0 {
                continue
            }
            for m in 0..60 {
                if spec.minutes & (u64(1) << Cast[u64](m)) == 0 {
                    continue
                }
                if k == 0 && h * 60 + m < from {
                    continue
                }
                f := Resolve(z, date, h, m) else continue
                if f.at.UnixNanos() > after.UnixNanos() {
                    return some(f)
                }
            }
        }
    }
    return none
}

/// crontab(5): when both day fields are restricted, a day matches either;
/// otherwise it matches the restricted one.
DayMatches(spec: &crontab.Spec, date: time.CivilDate): bool {
    day := date.Fields()
    if spec.months & (u64(1) << Cast[u64](day.month)) == 0 {
        return false
    }
    by_day := spec.days & (u64(1) << Cast[u64](day.day)) != 0
    by_weekday := spec.weekdays & (u64(1) << Cast[u64](date.Weekday())) != 0
    if spec.any_day && spec.any_weekday {
        return true
    }
    if spec.any_day {
        return by_weekday
    }
    if spec.any_weekday {
        return by_day
    }
    return by_day || by_weekday
}

/// The instant of a local time in `z`, by the rules above; none when the
/// date is outside `time.Time`'s range.
Resolve(z: &time.Zone, date: time.CivilDate, hour: int, minute: int): ?Fire {
    if hour < 0 || hour > 23 || minute < 0 || minute > 59 {
        return none
    }
    wall := date.Days() * 86_400 + i64(hour) * 3600 + i64(minute) * 60
    times := z.ResolveAllSec(wall)
    fit := match times.count {
        0 { Fit.Skipped }
        1 { Fit.Exact }
        _ { Fit.Repeated }
    }
    utc := if times.count == 0 { Transition(z, wall) else return none } else { times.t0 }
    at := WholeSecond(utc) else return none
    return some(Fire(at, fit))
}

WholeSecond(utc: i64): ?time.Time {
    at := time.FromUnix(utc, 0)
    // FromUnix saturates. Neither endpoint is a whole second.
    if at.UnixNanos() % 1_000_000_000 != 0 {
        return none
    }
    return some(at)
}

// At a forward jump, [t + old offset, t + new offset) is the gap. Search
// two days on either side as ResolveAllSec does, covering even a date-line
// change that skips a whole local day.
Transition(z: &time.Zone, wall: i64): ?i64 {
    var before := z.PeriodAtSec(wall - 2 * 86_400)
    for before.end <= wall + 2 * 86_400 {
        t := before.end
        after := z.PeriodAtSec(t)
        if t + i64(before.off) <= wall && wall < t + i64(after.off) {
            return some(t)
        }
        before = after
    }
    return none
}
