// Why: the server and the client have to agree on the date even when
// applying an offset moves it across midnight or out of SQL Server's range.
//
// What: TDS calendar tests for DATE, DATETIME2, DATETIMEOFFSET and the
// legacy 1900 epoch.
//
// How: pass fixed wire bytes to the column reader and compare the bytes
// the RPC writer emits for known calendar values.

// Value-only fixtures omit COLMETADATA. Supply a matching declaration
// here. The clock stream tests vary the two lengths independently.
DateTestColumn(tds_type: u8, data: []u8): Column {
    var col := Column(name: "", tds_type, ..zero)
    if tds_type == TdsDateTimeN {
        col.max_len = if data.Len() == 5 { 4 } else { 8 }
    }
    return col
}

RefusesDateBytes(a: &Arena, tds_type: u8, data: []u8): bool {
    var r := TokReader(data, pos: 0, feed: none)
    col := DateTestColumn(tds_type, data)
    _ = DecodeColValue(mut r, a, &col, DefaultLimits) else e {
        return match e {
            Protocol(..) { true }
            _ { false }
        }
    }
    return false
}

RefusesOffsetParam(a: &Arena, v: SqlDateTimeOffset): bool {
    var buf := List[u8].New(a)
    p := Param.DateTimeOffset(v)
    AppendRpcParam(a, mut buf, "", 0, &p, 1024) else e {
        return match e {
            Protocol(..) { true }
            _ { false }
        }
    }
    return false
}

test "TDS calendar rejects day 3652059 in DATE and timestamps" (sys: &System) {
    // The day after 9999-12-31 still fits the three wire bytes.
    a := sys.arena
    Assert(RefusesDateBytes(a, TdsDate, &[3, 0xdb, 0xb9, 0x37]))
    Assert(RefusesDateBytes(a, TdsDateTime2, &[6, 0, 0, 0, 0xdb, 0xb9, 0x37]))
    Assert(RefusesDateBytes(a, TdsDateTimeOffset, &[8, 0, 0, 0, 0xdb, 0xb9, 0x37, 0, 0]))
}

test "TDS calendar rejects out-of-range local dates on input" (sys: &System) {
    // 0001-01-01 00:00 UTC at -00:01 would need year zero.
    Assert(RefusesDateBytes(sys.arena, TdsDateTimeOffset, &[8, 0, 0, 0, 0, 0, 0, 0xff, 0xff]))
    // 9999-12-31 23:59:59 UTC at +00:01 would need year 10000.
    Assert(RefusesDateBytes(
        sys.arena,
        TdsDateTimeOffset,
        &[8, 0x7f, 0x51, 1, 0xda, 0xb9, 0x37, 1, 0],
    ))
}

test "TDS calendar rejects dates outside legacy DATETIME bounds" (sys: &System) {
    // Signed days from 1900-01-01, one before 1753 and one after 9999.
    Assert(RefusesDateBytes(sys.arena, TdsDateTime, &[0x45, 0x2e, 0xff, 0xff, 0, 0, 0, 0]))
    Assert(RefusesDateBytes(sys.arena, TdsDateTimeN, &[8, 0x80, 0x24, 0x2d, 0, 0, 0, 0, 0]))
}

test "TDS calendar rejects invalid local dates before conversion to UTC" (sys: &System) {
    a := sys.arena
    Assert(RefusesOffsetParam(a, SqlDateTimeOffset(year: 1900, month: 2, day: 29, ..zero)))
    // Year zero is outside SQL Server's range even if UTC lands in year 1.
    Assert(RefusesOffsetParam(a, SqlDateTimeOffset(
        year: 0,
        month: 12,
        day: 31,
        hour: 23,
        offset_minutes: -60,
        ..zero
    )))
    Assert(RefusesOffsetParam(
        a,
        SqlDateTimeOffset(year: 1, month: 1, day: 1, offset_minutes: 1, ..zero),
    ))
}

CheckRpcDate(a: &Arena, p: &Param, want: []u8) {
    var buf := List[u8].New(a)
    AppendRpcParam(a, mut buf, "", 0, p, 1024).Must()
    got := buf.Done()
    Assert(got.Len() == want.Len())
    for i in 0..want.Len() {
        Assert(got[i] == want[i])
    }
}

ReadDateValue(a: &Arena, tds_type: u8, data: []u8): Value from a {
    var r := TokReader(data, pos: 0, feed: none)
    col := DateTestColumn(tds_type, data)
    value := DecodeColValue(mut r, a, &col, DefaultLimits).Must()
    Assert(r.Rem() == 0)
    return value
}

test "TDS calendar DATE wire bytes at the epochs and upper limit" (sys: &System) {
    a := sys.arena
    dates := [
        SqlDate(year: 1, month: 1, day: 1),
        SqlDate(year: 1970, month: 1, day: 1),
        SqlDate(year: 2000, month: 2, day: 29),
        SqlDate(year: 9999, month: 12, day: 31),
    ]
    wire: [4][7]u8 = [
        [0, 0, 0x28, 3, 0, 0, 0],
        [0, 0, 0x28, 3, 0x3a, 0xf9, 0x0a],
        [0, 0, 0x28, 3, 0x42, 0x24, 0x0b],
        [0, 0, 0x28, 3, 0xda, 0xb9, 0x37],
    ]
    for i in 0..dates.Len() {
        d := dates[i]
        CheckRpcDate(a, &Param.Date(v: d), &wire[i])
        match ReadDateValue(a, TdsDate, wire[i][3..]) {
            .Date(v) {
                Assert(v.year == d.year && v.month == d.month && v.day == d.day)
            }
            _ { Assert(false) }
        }
    }
}

test "TDS calendar DATETIMEOFFSET wire bytes cross a leap day" (sys: &System) {
    // 2000-03-01 00:30 at +01:00 is February 29 at 23:30:00 UTC.
    v := SqlDateTimeOffset(year: 2000, month: 3, day: 1, minute: 30, offset_minutes: 60, ..zero)
    wire: [13]u8 = [0, 0, 0x2b, 0, 8, 0x78, 0x4a, 1, 0x42, 0x24, 0x0b, 60, 0]
    CheckRpcDate(sys.arena, &Param.DateTimeOffset(v), &wire)
    match ReadDateValue(sys.arena, TdsDateTimeOffset, wire[4..]) {
        .DateTimeOffset(v: got) {
            Assert(got.year == 2000 && got.month == 3 && got.day == 1)
            Assert(got.hour == 0 && got.minute == 30 && got.second == 0 && got.offset_minutes == 60)
        }
        _ { Assert(false) }
    }
}

test "TDS calendar preserves legacy epochs and signed days" (sys: &System) {
    a := sys.arena
    match ReadDateValue(a, TdsDateTime4, &[0, 0, 0, 0]) {
        .DateTime2(v: d) { Assert(d.year == 1900 && d.month == 1 && d.day == 1) }
        _ { Assert(false) }
    }
    match ReadDateValue(a, TdsDateTime, &[0x46, 0x2e, 0xff, 0xff, 0, 0, 0, 0]) {
        .DateTime2(v: d) { Assert(d.year == 1753 && d.month == 1 && d.day == 1) }
        _ { Assert(false) }
    }
    match ReadDateValue(a, TdsDateTimeN, &[8, 0x7f, 0x24, 0x2d, 0, 0, 0, 0, 0]) {
        .DateTime2(v: d) { Assert(d.year == 9999 && d.month == 12 && d.day == 31) }
        _ { Assert(false) }
    }
}

test "TDS calendar offset limits apply to local parameters" (sys: &System) {
    for minutes in [-32_768, -841, -840, 840, 841, 32_767] {
        v := SqlDateTimeOffset(
            year: 2000,
            month: 2,
            day: 29,
            offset_minutes: Cast[i16](minutes),
            ..zero
        )
        Assert(RefusesOffsetParam(sys.arena, v) == (minutes < -840 || minutes > 840))
    }
}

test "TDS calendar offset limits apply to UTC wire values" (sys: &System) {
    for minutes in [-32_768, -841, -840, 840, 841, 32_767] {
        offset := Trunc[u16](Cast[i16](minutes))
        wire: [9]u8 = [8, 0, 0, 0, 0x42, 0x24, 0x0b, Trunc[u8](offset), Trunc[u8](offset >> 8)]
        refused := RefusesDateBytes(sys.arena, TdsDateTimeOffset, &wire)
        Assert(refused == (minutes < -840 || minutes > 840))
    }
}

test "TDS calendar offset conversion cannot normalize an invalid clock" (sys: &System) {
    var v := SqlDateTimeOffset(year: 2000, month: 2, day: 29, hour: 24, ..zero)
    Assert(RefusesOffsetParam(sys.arena, v))
    v.hour = 23
    v.minute = 60
    Assert(RefusesOffsetParam(sys.arena, v))
    v.minute = 59
    v.second = 60
    Assert(RefusesOffsetParam(sys.arena, v))
}

test "TDS calendar offset fractions cannot carry into year 10000" (sys: &System) {
    var v := SqlDateTimeOffset(
        year: 9999,
        month: 12,
        day: 31,
        hour: 23,
        minute: 59,
        second: 59,
        nanos: 999_999_900,
        scale: 7,
        ..zero
    )
    Assert(!RefusesOffsetParam(sys.arena, v))
    v.nanos = 1_000_000_000
    Assert(RefusesOffsetParam(sys.arena, v))
}
