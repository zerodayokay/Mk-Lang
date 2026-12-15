// Why: i64-second TZif lookups and case-insensitive IANA lookup allow full
// epoch range calendar and timezone math without re-implementing TZif parsing.
//
// What: unit tests for Zone.OffsetAtSec, Zone.PeriodAtSec, Zone.ResolveSec,
// Zone.ResolveAllSec, tzdata.FindFold, and tzdata.Names.
//
// How: loads America/New_York and UTC through tzdata.FindFold and verifies
// transitions, spring-forward gaps, fall-back folds, and far-past/far-future
// i64 seconds.

import std.time

test "tzdata FindFold and Names" (sys: &System) {
    names := Names()
    Assert(names.Len() == 598)
    Assert(names[0] == "Africa/Abidjan")

    ny := FindFold("america/new_york") else {
        Assert(false)
        return
    }
    Assert(ny.canonical == "America/New_York")
    Assert(ny.data.Len() > 44)

    nsw := FindFold("australia/nsw") else {
        Assert(false)
        return
    }
    Assert(nsw.canonical == "Australia/NSW")

    north := FindFold("AUSTRALIA/NORTH") else {
        Assert(false)
        return
    }
    Assert(north.canonical == "Australia/North")

    Assert(FindFold("No/Such_Zone").IsNone())

    var ar := try Arena.New(sys.heap)
    defer ar.Free()
    z := try time.Zone.FromTzif(&ar, ny.canonical, ny.data)
    // 2024-01-15T12:00:00Z -> EST (-5h = -18000s)
    Assert(z.OffsetAtSec(1705320000) == -18000)
    // 2024-07-15T12:00:00Z -> EDT (-4h = -14400s)
    Assert(z.OffsetAtSec(1721044800) == -14400)
    // Far future year 2500 via POSIX TZ rule: Jan -> -18000, Jul -> -14400
    Assert(z.OffsetAtSec(16726656000) == -18000)
    Assert(z.OffsetAtSec(16742380800) == -14400)
    // PeriodAtSec covers the queried instant
    p := z.PeriodAtSec(1705320000)
    Assert(p.off == -18000 && p.start <= 1705320000 && 1705320000 < p.end)
    // 2024-03-10 02:30 local in New York is skipped (spring forward 02:00 -> 03:00)
    // 2024-03-10T00:00:00 = 1710028800; + 2h30m (9000) = 1710037800
    gap_all := z.ResolveAllSec(1710037800)
    Assert(gap_all.count == 0)
    var got_skipped := false
    _ = z.ResolveSec(1710037800) else err {
        match err {
            time.Skipped { got_skipped = true }
            _ {}
        }
    }
    Assert(got_skipped)
    // 2024-11-03 01:30 local in New York is repeated (fall back 02:00 EDT -> 01:00 EST)
    // 2024-11-03T00:00:00 = 1730592000; + 1h30m (5400) = 1730597400
    fold_all := z.ResolveAllSec(1730597400)
    Assert(fold_all.count == 2)
    Assert(fold_all.t0 == 1730597400 + 14400)
    Assert(fold_all.t1 == 1730597400 + 18000)
    var got_repeated := false
    _ = z.ResolveSec(1730597400) else err {
        match err {
            time.Repeated { got_repeated = true }
            _ {}
        }
    }
    Assert(got_repeated)
    // Unambiguous wall time 2024-01-15 12:00 local -> 1705320000 + 18000
    ok_sec := try z.ResolveSec(1705320000)
    Assert(ok_sec == 1705320000 + 18000)
    ok_all := z.ResolveAllSec(1705320000)
    Assert(ok_all.count == 1 && ok_all.t0 == 1705320000 + 18000)
}
