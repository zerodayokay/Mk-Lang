// Why: a clock one tick past the last second must not become midnight
// on the same day. A width mismatch can also overflow before conversion.
//
// What: column, parameter and legacy clock boundaries for the TDS codecs.
//
// How: build independent wire integers for each scale and check both
// sides of midnight, nulls, adjacent lengths and the following value.

test "TDS clock refuses a full day in TIME and timestamps" (sys: &System) {
    a := sys.arena
    Assert(RefusesDateBytes(a, TdsTime, &[3, 0x80, 0x51, 1]))
    Assert(RefusesDateBytes(a, TdsDateTime2, &[6, 0x80, 0x51, 1, 0, 0, 0]))
    Assert(RefusesDateBytes(a, TdsDateTimeOffset, &[8, 0x80, 0x51, 1, 0xda, 0xb9, 0x37, 0, 0]))
}

test "TDS clock refuses excess tick bytes before multiplication" (sys: &System) {
    a := sys.arena
    Assert(RefusesDateBytes(a, TdsDateTime2, &[8, 255, 255, 255, 255, 255, 0, 0, 0]))
    Assert(RefusesDateBytes(a, TdsDateTimeOffset, &[10, 255, 255, 255, 255, 255, 0, 0, 0, 0, 0]))
}

test "TDS clock refuses DATETIME tick 25920000" (sys: &System) {
    a := sys.arena
    Assert(RefusesDateBytes(a, TdsDateTime, &[0x7f, 0x24, 0x2d, 0, 0, 0x82, 0x8b, 1]))
    Assert(RefusesDateBytes(a, TdsDateTimeN, &[8, 0, 0, 0, 0, 0, 0x82, 0x8b, 1]))
}

test "TDS clock refuses SMALLDATETIME minute 1440" (sys: &System) {
    a := sys.arena
    Assert(RefusesDateBytes(a, TdsDateTime4, &[255, 255, 0xa0, 5]))
    Assert(RefusesDateBytes(a, TdsDateTimeN, &[4, 0, 0, 0xa0, 5]))
}

RefusesClockParam(a: &Arena, v: SqlDateTime2): bool {
    var buf := List[u8].New(a)
    buf.Push(42).Must()
    p := Param.DateTime2(v)
    AppendRpcParam(a, mut buf, "", 0, &p, 1024) else e {
        bytes := buf.Done()
        Assert(bytes.Len() == 1 && bytes[0] == 42)
        return match e {
            Protocol(..) { true }
            _ { false }
        }
    }
    return false
}

test "TDS clock refuses invalid DATETIME2 fields before the RPC header" (sys: &System) {
    var v := SqlDateTime2(year: 2000, month: 2, day: 29, hour: 24, ..zero)
    Assert(RefusesClockParam(sys.arena, v))
    v.hour = 0
    v.minute = 60
    Assert(RefusesClockParam(sys.arena, v))
    v.minute = 0
    v.second = 60
    Assert(RefusesClockParam(sys.arena, v))
    v.second = 0
    v.nanos = 1_000_000_000
    Assert(RefusesClockParam(sys.arena, v))
    v.nanos = 0
    v.day = 30
    Assert(RefusesClockParam(sys.arena, v))
}

CheckClockBytes(
    a: &Arena,
    tid: u8,
    scale: u8,
    width: int,
    ticks: u64,
    valid: bool,
    fraction: u32,
) {
    // The other fields are day zero (0001-01-01) and offset zero.
    trailer := if tid == TdsTime { 0 } else if tid == TdsDateTime2 { 3 } else { 5 }
    var wire: [12]u8 = [0; 12]
    wire[0] = Cast[u8](width + trailer)
    var x := ticks
    for i in 0..width {
        wire[1 + i] = Trunc[u8](x)
        x >>= 8
    }
    var r := TokReader(data: wire[..1 + width + trailer], pos: 0, feed: none)
    col := Column(name: "", tds_type: tid, scale, ..zero)
    got := DecodeColValue(mut r, a, &col, DefaultLimits) else e {
        Assert(!valid)
        match e {
            Protocol(..) { return }
            _ { Assert(false) }
        }
        return
    }
    Assert(valid && r.Rem() == 0)
    tm := match got {
        .Time(v) {
            Assert(tid == TdsTime)
            v
        }
        .DateTime2(v) {
            Assert(tid == TdsDateTime2 && v.year == 1 && v.month == 1 && v.day == 1)
            SqlTime(
                hour: v.hour,
                minute: v.minute,
                second: v.second,
                nanos: v.nanos,
                scale: v.scale,
            )
        }
        .DateTimeOffset(v) {
            Assert(tid == TdsDateTimeOffset && v.year == 1 && v.month == 1 && v.day == 1)
            Assert(v.offset_minutes == 0)
            SqlTime(
                hour: v.hour,
                minute: v.minute,
                second: v.second,
                nanos: v.nanos,
                scale: v.scale,
            )
        }
        _ {
            Assert(false)
            return
        }
    }
    Assert(tm.hour == 23 && tm.minute == 59 && tm.second == 59)
    Assert(tm.scale == scale && tm.nanos == fraction)
}

test "TDS clock checks both day and width boundaries at all eight scales" (sys: &System) {
    widths: [8]int = [3, 3, 3, 4, 4, 5, 5, 5]
    var ticks_per_day: u64 = 86_400
    var unit: u32 = 1_000_000_000
    for i in 0..8 {
        sc := Cast[u8](i)
        n := widths[i]
        for tid in [TdsTime, TdsDateTime2, TdsDateTimeOffset] {
            CheckClockBytes(sys.arena, tid, sc, n, ticks_per_day - 1, true, 1_000_000_000 - unit)
            CheckClockBytes(sys.arena, tid, sc, n, ticks_per_day, false, 0)
            CheckClockBytes(sys.arena, tid, sc, n - 1, 0, false, 0)
            CheckClockBytes(sys.arena, tid, sc, n + 1, 0, false, 0)
        }
        ticks_per_day *= 10
        unit /= 10
    }
    CheckClockBytes(sys.arena, TdsTime, 8, 5, 0, false, 0)
}

test "TDS clock reads final legacy minute and tick in both encodings" (sys: &System) {
    small: [5]u8 = [4, 255, 255, 0x9f, 5]
    full: [9]u8 = [8, 0x7f, 0x24, 0x2d, 0, 0xff, 0x81, 0x8b, 1]
    for nullable in [false, true] {
        s := if nullable { TdsDateTimeN } else { TdsDateTime4 }
        t := if nullable { TdsDateTimeN } else { TdsDateTime }
        off := if nullable { 0 } else { 1 }
        match ReadDateValue(sys.arena, s, small[off..]) {
            .DateTime2(v) {
                Assert(v.hour == 23 && v.minute == 59 && v.second == 0)
                Assert(v.year == 2079 && v.month == 6 && v.day == 6 && v.nanos == 0)
            }
            _ { Assert(false) }
        }
        match ReadDateValue(sys.arena, t, full[off..]) {
            .DateTime2(v) {
                Assert(v.hour == 23 && v.minute == 59 && v.second == 59)
                Assert(v.year == 9999 && v.month == 12 && v.day == 31 && v.nanos == 997_000_000)
            }
            _ { Assert(false) }
        }
    }
}

test "TDS clock reads a null then midnight and the last tick in following rows" (sys: &System) {
    // Last TIME(7) tick is 863999999999, little endian.
    wire: [41]u8 = [
        TokColMetadata, 1, 0,
        0, 0, 0, 0, 1, 0, TdsTime, 7, 0,
        TokRow, 0,
        TokRow, 5, 0, 0, 0, 0, 0,
        TokRow, 5, 0xff, 0xbf, 0x69, 0x2a, 0xc9,
        TokDone, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    ]
    var st := SessionState(packet_size: 4096, new_database: "", routed_host: "", ..zero)
    dec := DecodeTokenStream(sys.arena, &wire, DefaultLimits, mut st).Must()
    Assert(dec.saw_final_done && dec.results.Len() == 1)
    rows := dec.results[0].rows
    Assert(rows.Len() == 3 && rows[0].TimeOpt(0).Must().IsNone())
    first := rows[1].Time(0).Must()
    Assert(first.hour == 0 && first.minute == 0 && first.second == 0 && first.nanos == 0)
    last := rows[2].Time(0).Must()
    Assert(last.hour == 23 && last.minute == 59 && last.second == 59 && last.nanos == 999_999_900)
    for tid in [TdsDateTimeN, TdsDateTime2, TdsDateTimeOffset] {
        match ReadDateValue(sys.arena, tid, &[0]) {
            .Null {}
            _ { Assert(false) }
        }
    }
}

test "TDS clock RPC preserves truncation and the scale seven cap" (sys: &System) {
    var v := SqlDateTime2(year: 1, month: 1, day: 1, nanos: 123_456_789, scale: 3, ..zero)
    CheckRpcDate(sys.arena, &Param.DateTime2(v), &[0, 0, TdsDateTime2, 3, 7, 123, 0, 0, 0, 0, 0, 0])
    v.scale = 255
    CheckRpcDate(sys.arena, &Param.DateTime2(v), &[
        0, 0, TdsDateTime2, 7, 8, 0x87, 0xd6, 0x12, 0, 0, 0, 0, 0,
    ])
}

LegacyClockRejected(a: &Arena, declared: u8, value: []u8): bool {
    var out := List[u8].New(a)
    // One nullable column, followed by one row and a final DONE.
    PushBytes(mut out, &[TokColMetadata, 1, 0, 0, 0, 0, 0, 1, 0, TdsDateTimeN, declared, 0]).Must()
    PushU8(mut out, TokRow).Must()
    PushU8(mut out, Cast[u8](value.Len())).Must()
    PushBytes(mut out, value).Must()
    PushBytes(mut out, &[TokDone, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]).Must()
    var st := SessionState(packet_size: 4096, new_database: "", routed_host: "", ..zero)
    dec := DecodeTokenStream(a, out.Done()[..], DefaultLimits, mut st) else e {
        return match e {
            Protocol(..) { true }
            _ { Panic("expected Protocol") }
        }
    }
    Assert(dec.saw_final_done && dec.results.Len() == 1 && dec.results[0].rows.Len() == 1)
    row := dec.results[0].rows[0]
    if value.Len() == 0 {
        Assert(row.IsNull(0))
    } else {
        year: i32 = if value.Len() == 4 { 1900 } else { 1753 }
        Assert(row.DateTime2(0).Must().year == year)
    }
    return false
}

test "TDS clock legacy metadata selects the only valid non-null width" (sys: &System) {
    a := sys.arena
    small: [4]u8 = [0; 4]
    // January 1, 1753 exists only in the eight-byte format.
    full: [8]u8 = [0x46, 0x2e, 0xff, 0xff, 0, 0, 0, 0]
    Assert(!LegacyClockRejected(a, 4, &small))
    Assert(!LegacyClockRejected(a, 8, &full))
    Assert(!LegacyClockRejected(a, 4, b""))
    Assert(!LegacyClockRejected(a, 8, b""))
    Assert(LegacyClockRejected(a, 4, &full))
    Assert(LegacyClockRejected(a, 8, &small))
}

test "TDS clock legacy metadata rejects unsupported widths even for null" (sys: &System) {
    for n in [0, 3, 5, 7, 9, 255] {
        Assert(LegacyClockRejected(sys.arena, Cast[u8](n), b""))
    }
}
