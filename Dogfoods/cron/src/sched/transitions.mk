// Why: `cron zone` lists a zone's transitions in a year, which std.time does
// not enumerate.
//
// What: Transitions, Change and FormatOffset.
//
// How: walk the zone periods that meet the UTC year. Keep a change only
// when its exact second fits in time.Time.

import std.time

/// One change of a zone's offset.
export struct Change {
    export at: time.Time
    export from_offset: i64
    export to_offset: i64
}

/// The representable offset changes of `z` in UTC year `year`, in order.
/// One lookup per zone period, plus the period immediately before the
/// start of the year. The list lives in `a`.
export Transitions(a: &Arena, z: &time.Zone, year: i32): OutOfMemory!List[Change] from a {
    var out := List[Change].New(a)
    start := time.CivilDate.New(year, 1, 1).Must().Days() * 86_400
    end := (time.CivilDate.New(year, 12, 31).Must().Days() + 1) * 86_400
    var before := z.PeriodAtSec(start - 1)
    for before.end < end {
        next := z.PeriodAtSec(before.end)
        if before.off != next.off {
            if at := WholeSecond(before.end) {
                try out.Push(Change(at, from_offset: i64(before.off), to_offset: i64(next.off)))
            }
        }
        before = next
    }
    return out
}

/// Writes an offset as `+02:00` or `-03:30`.
export FormatOffset(a: &Arena, seconds: i64): OutOfMemory!str from a {
    sign := if seconds < 0 { "-" } else { "+" }
    abs := if seconds < 0 { -seconds } else { seconds }
    hours := abs / 3600
    minutes := abs % 3600 / 60
    return try a.Fmt("{sign}{hours:02}:{minutes:02}", (sign, hours, minutes))
}
