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

test "tzdata FindFold resolves the historical Eritrean link" (sys: &System) {
    var a := try Arena.New(sys.heap)
    defer a.Free()
    // The raw archive gives Asmera Nairobi's history. A lookup for
    // Eritrea needs Asmara's pre-1970 record as well as its spelling.
    for id in ["Africa/Asmara", "Africa/Asmera", "aFRICA/aSMERA"] {
        entry := FindFold(id) else {
            Assert(false)
            return
        }
        Assert(entry.canonical == "Africa/Asmara")
        z := try time.Zone.FromTzif(&a, entry.canonical, entry.data)
        Assert(z.OffsetAtSec(-2_208_988_800) == 9320)
        Assert(z.OffsetAtSec(-1_262_304_000) == 9320)
        Assert(z.OffsetAtSec(1_705_320_000) == 10800)
    }
    neighbor := FindFold("africa/nairobi") else {
        Assert(false)
        return
    }
    Assert(neighbor.canonical == "Africa/Nairobi")
    z := try time.Zone.FromTzif(&a, neighbor.canonical, neighbor.data)
    Assert(z.OffsetAtSec(-2_208_988_800) == 8836)
    Assert(FindFold("Africa/Asmeraa").IsNone())
}

test "time i64 extrema OffsetAtSec, PeriodAtSec, ResolveSec, ResolveAllSec" (sys: &System) {
    var ar := try Arena.New(sys.heap)
    defer ar.Free()

    // 1. Zone.Utc() at PeriodNoStart, PeriodNoEnd, and within ResolveWindow of both.
    utc := time.Zone.Utc()
    Assert(utc.OffsetAtSec(time.PeriodNoStart) == 0)
    Assert(utc.OffsetAtSec(time.PeriodNoEnd) == 0)
    Assert(try utc.ResolveSec(time.PeriodNoStart) == time.PeriodNoStart)
    Assert(try utc.ResolveSec(time.PeriodNoStart + 1000) == time.PeriodNoStart + 1000)
    Assert(try utc.ResolveSec(time.PeriodNoEnd - 1000) == time.PeriodNoEnd - 1000)
    u_all_lo := utc.ResolveAllSec(time.PeriodNoStart)
    Assert(u_all_lo.count == 1 && u_all_lo.t0 == time.PeriodNoStart)
    u_all_hi := utc.ResolveAllSec(time.PeriodNoEnd)
    Assert(u_all_hi.count == 0)

    // 2. Zone.Fixed(+3600) at PeriodNoStart (local - 3600 would underflow i64) and
    //    Zone.Fixed(-3600) at PeriodNoEnd (local - (-3600) would overflow i64).
    east := time.Zone.Fixed(3600)
    var east_skipped := false
    _ = east.ResolveSec(time.PeriodNoStart) else err {
        match err {
            time.Skipped { east_skipped = true }
            _ {}
        }
    }
    Assert(east_skipped)
    Assert(east.ResolveAllSec(time.PeriodNoStart).count == 0)
    Assert(try east.ResolveSec(time.PeriodNoStart + 3600) == time.PeriodNoStart)

    west := time.Zone.Fixed(-3600)
    var west_skipped := false
    _ = west.ResolveSec(time.PeriodNoEnd) else err {
        match err {
            time.Skipped { west_skipped = true }
            _ {}
        }
    }
    Assert(west_skipped)
    Assert(west.ResolveAllSec(time.PeriodNoEnd).count == 0)
    Assert(try west.ResolveSec(time.PeriodNoEnd - 3601) == time.PeriodNoEnd - 1)

    // 3. America/New_York (has transitions + RuleDst footer) at PeriodNoStart and PeriodNoEnd.
    ny := FindFold("America/New_York") else {
        Assert(false)
        return
    }
    zny := try time.Zone.FromTzif(&ar, ny.canonical, ny.data)
    p_ny_hi := zny.PeriodAtSec(time.PeriodNoEnd)
    Assert(p_ny_hi.off == -18000 || p_ny_hi.off == -14400)
    Assert(p_ny_hi.start <= time.PeriodNoEnd && p_ny_hi.end == time.PeriodNoEnd)
    _ = zny.OffsetAtSec(time.PeriodNoEnd)
    _ = zny.OffsetAtSec(time.PeriodNoStart)
    _ = zny.ResolveAllSec(time.PeriodNoEnd)
    _ = zny.ResolveAllSec(time.PeriodNoStart)
    _ = zny.ResolveSec(time.PeriodNoEnd) else { 0 }
    _ = zny.ResolveSec(time.PeriodNoStart) else { 0 }

    // 4. Transition-less TZif v2 with RuleDst footer ("EST5EDT,M3.2.0,M11.1.0") at PeriodNoStart and PeriodNoEnd.
    // Header v1 (44B) + 1 type (6B) + 1 abbr ("UTC\0"=4B) + Header v2 (44B) + 1 type (6B) + 4B abbr + "\nEST5EDT,M3.2.0,M11.1.0\n"
    var tzif := List[u8].New(&ar)
    // v1 block: TZif2 + 15 zeros + isut(0) isstd(0) leap(0) time(0) type(1) char(4)
    v1_hdr := "TZif2\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\x01\0\0\0\x04".AsBytes()
    for b in v1_hdr { try tzif.Push(b) }
    // 1 ttinfo (6B: off=0, dst=0, idx=0) + "UTC\0" (4B)
    for b in [u8(0), 0, 0, 0, 0, 0, b'U', b'T', b'C', 0] { try tzif.Push(b) }
    // v2 block: identical header + body
    for b in v1_hdr { try tzif.Push(b) }
    for b in [u8(0), 0, 0, 0, 0, 0, b'U', b'T', b'C', 0] { try tzif.Push(b) }
    for b in "\nEST5EDT,M3.2.0,M11.1.0\n".AsBytes() { try tzif.Push(b) }
    zrule := try time.Zone.FromTzif(&ar, "Synthetic/DstRule", tzif.Done()[..])
    p_lo := zrule.PeriodAtSec(time.PeriodNoStart)
    Assert(p_lo.off == -18000 || p_lo.off == -14400)
    Assert(p_lo.start == time.PeriodNoStart)
    p_hi := zrule.PeriodAtSec(time.PeriodNoEnd)
    Assert(p_hi.off == -18000 || p_hi.off == -14400)
    Assert(p_hi.end == time.PeriodNoEnd)
    _ = zrule.ResolveAllSec(time.PeriodNoStart)
    _ = zrule.ResolveAllSec(time.PeriodNoEnd)
}
