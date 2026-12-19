// Why: PostgreSQL can send the same result in text and binary. An
// invalid date or scale must not silently turn into a different value.
//
// What: calendar, timestamp and exact numeric adapter tests.
//
// How: fixed epoch boundaries, leap days and independent wire groups.

import std.time

test "PG-Exact reject dates that normalize to another day" {
    for text in ["1900-02-29", "2023-02-29", "2024-04-31", "0000-03-01"] {
        Assert(ParseDateText(text).IsNone())
    }
}

test "PG-Exact reject bad calendar days and incomplete offsets in timestamps" {
    for text in ["1900-02-29 00:00:00", "2023-02-29 12:31:59", "2000-01-01 00:00:00+04:",
        "2000-01-01 00:00:00+04:03:"] {
        Assert(ParseTimestampText(text).IsNone())
    }
}

test "PG-Exact reject a nonzero base-10000 digit below the wire scale" (sys: &System) {
    // 1.2345 with a declared display scale of 2.
    raw: [12]u8 = [0, 2, 0, 0, 0, 0, 0, 2, 0, 1, 9, 41]
    _ = DecodeNumericBinary(sys.arena, &raw) else e {
        match e {
            Protocol(..) { return }
            _ { Assert(false) }
        }
    }
    Assert(false)
}

test "PG-Exact civil text, binary and parameters agree at the finite endpoints" (sys: &System) {
    dates := ["4714-11-24 BC", "0001-01-01 BC", "0001-01-01", "1970-01-01", "2000-01-01",
        "2024-02-29", "10000-01-01", "5874897-12-31"]
    offsets: [8]i64 = [FirstDate, -730485, -730119, -10957, 0, 8825, 2921940, PastDate - 1]
    for i, text in dates {
        row := MakeTestRow(sys.arena, "day", OidDate, 0, some(text.AsBytes()))
        d := row.CivilDate(0).Must()
        Assert(d.Days() - PgEpochUnixDays == offsets[i])
        match Param.CivilDate(d).Must() {
            .Date(days) { Assert(i64(days) == offsets[i]) }
            _ { Assert(false) }
        }
        var buf: [4]u8 = Zero()
        PutBe32(mut buf, 0, Trunc[u32](offsets[i]))
        other := MakeTestRow(sys.arena, "day", OidDate, 1, some(&buf))
        Assert(other.CivilDate(0).Must().Days() == d.Days())
    }
    for days in [FirstDate - 1, PastDate, -2147483648, 2147483647] {
        var buf: [4]u8 = Zero()
        PutBe32(mut buf, 0, Trunc[u32](days))
        row := MakeTestRow(sys.arena, "day", OidDate, 1, some(&buf))
        match row.CivilDate(0) {
            ok(_) { Assert(false) }
            err(e) {
                match e {
                    TypeMismatch(..) {}
                    _ { Assert(false) }
                }
            }
        }
        d := time.CivilDate.FromDays(days + PgEpochUnixDays).Must()
        _ = Param.CivilDate(d) else continue
        Assert(false)
    }
    for text in [
        "",
        " BC",
        "0000-01-01",
        "5874898-01-01",
        "4714-11-23 BC",
        "infinity",
        "-infinity",
    ] {
        Assert(ParseCivilText(text).IsNone())
    }
}

test "PG-Exact decimals retain trailing zeroes and reject other types and excess precision" (sys: &System) {
    for s in ["0.00", "-1.2450", "-9223372036854775808", "9.223372036854775807"] {
        row := MakeTestRow(sys.arena, "amount", OidNumeric, 0, some(s.AsBytes()))
        d := row.Decimal(sys.arena, 0).Must()
        match Param.Decimal(sys.arena, d).Must() {
            .Numeric(text) { Assert(text == s) }
            _ { Assert(false) }
        }
    }
    raw: [12]u8 = [0, 2, 0, 0, 64, 0, 0, 4, 0, 1, 9, 146]
    row := MakeTestRow(sys.arena, "amount", OidNumeric, 1, some(&raw))
    result := row.Decimal(sys.arena, 0).Must()
    Assert(result.Coefficient() == -12450 && result.Scale() == 4)
    for s in ["100000000000000000000", "-Infinity", "0.0000000000000000001", "NaN"] {
        wide := MakeTestRow(sys.arena, "amount", OidNumeric, 0, some(s.AsBytes()))
        Assert(wide.Numeric(sys.arena, 0).Must() == s)
        _ = wide.Decimal(sys.arena, 0) else continue
        Assert(false)
    }
    for oid in [OidText, OidInt4, OidBool] {
        bad := MakeTestRow(sys.arena, "other", oid, 0, some(b"12"))
        _ = bad.Decimal(sys.arena, 0) else continue
        Assert(false)
    }
}
