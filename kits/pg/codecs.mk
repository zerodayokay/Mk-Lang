// Why: PostgreSQL binary/text codecs for exact base-10000 NUMERIC, UUID,
// 2000-01-01 epoch DATE/TIMESTAMP/TIMESTAMPTZ, and 1D arrays are self-contained
// algorithms that belong cleanly separated from core Row/Param definitions.
//
// What: PgUsToTime, TimeToPgUs, FormatUuid, ParseUuid, DecodeNumericBinary,
// date/timestamp text parsers, and Row.{Uuid, UuidStr, Date, TimestampUs, Time,
// Numeric, I32Array, I64Array, StrArray} plus their Opt variants.
//
// How: pure arithmetic and Arena-allocated text/slice output with zero unsafe.

import std.time

const UuidHexChars: str = "0123456789abcdef"
const PgTimestampMinInf: i64 = -9_223_372_036_854_775_807 - 1
const PgTimestampMaxInf: i64 = 9_223_372_036_854_775_807

/// Converts PostgreSQL epoch microseconds (since 2000-01-01T00:00:00Z) to std.time.Time.
export PgUsToTime(us: i64): time.Time {
    var secs := us / 1_000_000
    var rem := us % 1_000_000
    if rem < 0 {
        rem += 1_000_000
        secs -= 1
    }
    return time.FromUnix(secs + PgEpochUnixSecs, rem * 1000)
}

/// Converts std.time.Time to PostgreSQL epoch microseconds (rounded toward -infinity).
export TimeToPgUs(t: time.Time): i64 {
    ns := t.UnixNanos()
    var secs := ns / 1_000_000_000
    var rem := ns % 1_000_000_000
    if rem < 0 {
        rem += 1_000_000_000
        secs -= 1
    }
    return (secs - PgEpochUnixSecs) * 1_000_000 + (rem / 1000)
}

/// Formats a 16-byte UUID as canonical lowercase "xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx".
export FormatUuid(a: &Arena, u: [16]u8): OutOfMemory!str from a {
    h := UuidHexChars.AsBytes()
    out := try a.BytesUninit(36)
    var o := 0
    for i in 0..16 {
        if i == 4 || i == 6 || i == 8 || i == 10 {
            out[o] = b'-'
            o += 1
        }
        b := u[i]
        out[o] = h[int(b >> 4)]
        out[o + 1] = h[int(b & 0x0F)]
        o += 2
    }
    return str.From(out[..]).Must()
}

// HexNib decodes one ASCII hex digit or returns 0xFF.
HexNib(c: u8): u8 {
    if c >= b'0' && c <= b'9' {
        return c - b'0'
    }
    if c >= b'a' && c <= b'f' {
        return 10 + (c - b'a')
    }
    if c >= b'A' && c <= b'F' {
        return 10 + (c - b'A')
    }
    return 0xFF
}

/// Reads 32 hex digits, compact or grouped as 8-4-4-4-12, with optional braces.
/// Fails with Protocol on any other layout or invalid digit. O(1), no allocation.
export ParseUuid(s: str): Error![16]u8 {
    var src := s
    if src.StartsWith("{") && src.EndsWith("}") && src.Len() >= 2 {
        src = src[1..src.Len() - 1]
    }
    b := src.AsBytes()
    var out: [16]u8 = [0; 16]
    if b.Len() == 36 {
        if b[8] != b'-' || b[13] != b'-' || b[18] != b'-' || b[23] != b'-' {
            fail Protocol(detail: "invalid UUID hyphen layout")
        }
        var oi := 0
        var i := 0
        for i < 36 {
            // Only the four verified separators may interrupt the digit pairs.
            if i == 8 || i == 13 || i == 18 || i == 23 {
                i += 1
                continue
            }
            hi := HexNib(b[i])
            lo := HexNib(b[i + 1])
            if (hi | lo) >= 0x80 {
                fail Protocol(detail: "invalid hex digit in UUID")
            }
            out[oi] = (hi << 4) | lo
            oi += 1
            i += 2
        }
        return out
    }
    if b.Len() == 32 {
        for i in 0..16 {
            hi := HexNib(b[i * 2])
            lo := HexNib(b[i * 2 + 1])
            if (hi | lo) >= 0x80 {
                fail Protocol(detail: "invalid hex digit in UUID")
            }
            out[i] = (hi << 4) | lo
        }
        return out
    }
    fail Protocol(detail: "invalid UUID length")
}

// DecodeNumericBinary decodes PostgreSQL binary NUMERIC (base-10000) into an exact decimal string.
DecodeNumericBinary(a: &Arena, raw: []u8): Error!str from a {
    if raw.Len() < 8 {
        fail Protocol(detail: "truncated binary numeric header")
    }
    ndigits := int(GetBe16(raw, 0))
    weight := int(GetBeI16(raw, 2))
    sign := GetBe16(raw, 4)
    dscale := int(GetBe16(raw, 6))
    if raw.Len() != 8 + ndigits * 2 {
        fail Protocol(detail: "binary numeric digit length mismatch")
    }
    if sign == 0xC000 {
        return try a.Dup("NaN")
    }
    if sign == 0xD000 {
        return try a.Dup("Infinity")
    }
    if sign == 0xF000 {
        return try a.Dup("-Infinity")
    }
    if sign != 0x0000 && sign != 0x4000 {
        fail Protocol(detail: "invalid binary numeric sign")
    }
    for i in 0..ndigits {
        if GetBe16(raw, 8 + i * 2) >= 10000 {
            fail Protocol(detail: "binary numeric base-10000 digit out of range")
        }
    }

    var out := Text.New(a)
    if sign == 0x4000 {
        try out.Push("-")
    }
    if weight < 0 || ndigits == 0 {
        try out.Push("0")
    } else {
        for d in 0..weight + 1 {
            grp := if d < ndigits { int(GetBe16(raw, 8 + d * 2)) } else { 0 }
            if d == 0 {
                try PushDecimalGroupTrimmed(mut out, grp)
            } else {
                try PushDecimalGroup4(mut out, grp)
            }
        }
    }
    if dscale > 0 {
        try out.Push(".")
        var rem := dscale
        var p := -1
        for rem > 0 {
            idx := weight - p
            grp := if idx >= 0 && idx < ndigits { int(GetBe16(raw, 8 + idx * 2)) } else { 0 }
            var digits: [4]u8 = [
                b'0' + Trunc[u8]((grp / 1000) % 10),
                b'0' + Trunc[u8]((grp / 100) % 10),
                b'0' + Trunc[u8]((grp / 10) % 10),
                b'0' + Trunc[u8](grp % 10),
            ]
            take := if rem < 4 { rem } else { 4 }
            try out.Push(str.From(digits[0..take]).Must())
            rem -= take
            p -= 1
        }
    }
    return out.Done()
}

PushDecimalGroupTrimmed(t: mut Text, grp: int): OutOfMemory!void {
    if grp == 0 {
        try t.Push("0")
        return
    }
    var buf: [4]u8 = [
        b'0' + Trunc[u8]((grp / 1000) % 10),
        b'0' + Trunc[u8]((grp / 100) % 10),
        b'0' + Trunc[u8]((grp / 10) % 10),
        b'0' + Trunc[u8](grp % 10),
    ]
    var start := 0
    for start < 3 && buf[start] == b'0' {
        start += 1
    }
    try t.Push(str.From(buf[start..4]).Must())
}

PushDecimalGroup4(t: mut Text, grp: int): OutOfMemory!void {
    var buf: [4]u8 = [
        b'0' + Trunc[u8]((grp / 1000) % 10),
        b'0' + Trunc[u8]((grp / 100) % 10),
        b'0' + Trunc[u8]((grp / 10) % 10),
        b'0' + Trunc[u8](grp % 10),
    ]
    try t.Push(str.From(buf[0..4]).Must())
}

// CivilToPgDays converts proleptic Gregorian (year, month 1..12, day 1..31)
// to days since 2000-01-01 using Howard Hinnant's civil-from-days formula.
CivilToPgDays(year: i64, month: i64, day: i64): i32 {
    y := if month <= 2 { year - 1 } else { year }
    era := (if y >= 0 { y } else { y - 399 }) / 400
    yoe := y - era * 400
    mp := if month > 2 { month - 3 } else { month + 9 }
    doy := (153 * mp + 2) / 5 + day - 1
    doe := yoe * 365 + yoe / 4 - yoe / 100 + doy
    unix_days := era * 146_097 + doe - 719_468
    return Trunc[i32](unix_days - PgEpochUnixDays)
}

// ParseDigits parses exact n ASCII decimal digits from b[off..off+n].
ParseDigits(b: []u8, off: int, n: int): ?i64 {
    if off < 0 || off + n > b.Len() {
        return none
    }
    var v: i64 = 0
    for i in 0..n {
        c := b[off + i]
        if c < b'0' || c > b'9' {
            return none
        }
        v = v * 10 + i64(c - b'0')
    }
    return some(v)
}

// ParseDateText parses PostgreSQL ISO date text "YYYY-MM-DD" into PG epoch days.
ParseDateText(s: str): ?i32 {
    b := s.AsBytes()
    if b.Len() != 10 || b[4] != b'-' || b[7] != b'-' {
        return none
    }
    y := ParseDigits(b, 0, 4) else return none
    m := ParseDigits(b, 5, 2) else return none
    d := ParseDigits(b, 8, 2) else return none
    if m < 1 || m > 12 || d < 1 || d > 31 {
        return none
    }
    return some(CivilToPgDays(y, m, d))
}

// ParseTimestampText parses ISO/PostgreSQL timestamp text into PG epoch microseconds.
ParseTimestampText(s: str): ?i64 {
    b := s.AsBytes()
    if b.Len() < 19 || b[4] != b'-' || b[7] != b'-' || (b[10] != b' ' && b[10] != b'T') || b[13] != b':' || b[16] != b':' {
        return none
    }
    y := ParseDigits(b, 0, 4) else return none
    mo := ParseDigits(b, 5, 2) else return none
    d := ParseDigits(b, 8, 2) else return none
    hh := ParseDigits(b, 11, 2) else return none
    mm := ParseDigits(b, 14, 2) else return none
    ss := ParseDigits(b, 17, 2) else return none
    if mo < 1 || mo > 12 || d < 1 || d > 31 || hh > 23 || mm > 59 || ss > 60 {
        return none
    }
    var pos := 19
    var frac_us: i64 = 0
    if pos < b.Len() && b[pos] == b'.' {
        pos += 1
        frac_start := pos
        var scale: i64 = 100_000
        for pos < b.Len() && b[pos] >= b'0' && b[pos] <= b'9' {
            if scale > 0 {
                frac_us += i64(b[pos] - b'0') * scale
                scale /= 10
            }
            pos += 1
        }
        if pos == frac_start {
            return none
        }
    }
    var tz_offset_secs: i64 = 0
    if pos < b.Len() {
        c := b[pos]
        if c == b'Z' || c == b'z' {
            pos += 1
        } else if c == b'+' || c == b'-' {
            sign: i64 = if c == b'+' { 1 } else { -1 }
            pos += 1
            tzh := ParseDigits(b, pos, 2) else return none
            pos += 2
            var tzm: i64 = 0
            var tzs: i64 = 0
            if pos < b.Len() && b[pos] == b':' {
                pos += 1
            }
            if pos + 2 <= b.Len() && b[pos] >= b'0' && b[pos] <= b'9' {
                tzm = ParseDigits(b, pos, 2) else return none
                pos += 2
                if pos < b.Len() && b[pos] == b':' {
                    pos += 1
                }
                if pos + 2 <= b.Len() && b[pos] >= b'0' && b[pos] <= b'9' {
                    tzs = ParseDigits(b, pos, 2) else return none
                    pos += 2
                }
            }
            if tzh > 23 || tzm > 59 || tzs > 59 {
                return none
            }
            tz_offset_secs = sign * (tzh * 3600 + tzm * 60 + tzs)
        }
    }
    if pos != b.Len() {
        return none
    }
    days := i64(CivilToPgDays(y, mo, d))
    total_secs := days * 86_400 + hh * 3600 + mm * 60 + ss - tz_offset_secs
    return some(total_secs * 1_000_000 + frac_us)
}

/// Decodes a UUID column as 16 raw bytes (binary or text).
export Row.Uuid(&self, col: int): Error![16]u8 {
    (desc, raw) := self.GetField(col) else fail TypeMismatch(
        col,
        oid: self.ColOid(col),
        want: "uuid",
    )
    if desc.format == 1 {
        if raw.Len() != 16 {
            fail TypeMismatch(col, oid: desc.type_oid, want: "uuid")
        }
        var out: [16]u8 = [0; 16]
        (mut out[..]).CopyFrom(raw)
        return out
    }
    s := str.From(raw) else fail TypeMismatch(col, oid: desc.type_oid, want: "uuid")
    return ParseUuid(s) else fail TypeMismatch(col, oid: desc.type_oid, want: "uuid")
}

/// Decodes a nullable UUID column as ?[16]u8.
export Row.UuidOpt(&self, col: int): Error!?[16]u8 {
    if self.IsNull(col) {
        return none
    }
    return some(try self.Uuid(col))
}

/// Decodes a UUID column as a canonical 36-char lowercase string in a.
export Row.UuidStr(&self, a: &Arena, col: int): Error!str from a {
    u := try self.Uuid(col)
    return try FormatUuid(a, u)
}

/// Decodes a nullable UUID column as a canonical string in a.
export Row.UuidStrOpt(&self, a: &Arena, col: int): Error!?str from a {
    if self.IsNull(col) {
        return none
    }
    return some(try self.UuidStr(a, col))
}

/// Decodes a PostgreSQL DATE column as days since 2000-01-01 (binary or ISO text).
export Row.Date(&self, col: int): Error!i32 {
    (desc, raw) := self.GetField(col) else fail TypeMismatch(
        col,
        oid: self.ColOid(col),
        want: "date",
    )
    if desc.format == 1 {
        if raw.Len() != 4 {
            fail TypeMismatch(col, oid: desc.type_oid, want: "date")
        }
        return GetBeI32(raw, 0)
    }
    s := str.From(raw) else fail TypeMismatch(col, oid: desc.type_oid, want: "date")
    return ParseDateText(s) else fail TypeMismatch(col, oid: desc.type_oid, want: "date")
}

/// Decodes a nullable DATE column.
export Row.DateOpt(&self, col: int): Error!?i32 {
    if self.IsNull(col) {
        return none
    }
    return some(try self.Date(col))
}

/// Decodes a TIMESTAMP or TIMESTAMPTZ column as microseconds since 2000-01-01T00:00:00Z.
export Row.TimestampUs(&self, col: int): Error!i64 {
    (desc, raw) := self.GetField(col) else fail TypeMismatch(
        col,
        oid: self.ColOid(col),
        want: "timestamp",
    )
    if desc.format == 1 {
        if raw.Len() != 8 {
            fail TypeMismatch(col, oid: desc.type_oid, want: "timestamp")
        }
        return GetBeI64(raw, 0)
    }
    s := str.From(raw) else fail TypeMismatch(col, oid: desc.type_oid, want: "timestamp")
    return ParseTimestampText(s) else fail TypeMismatch(col, oid: desc.type_oid, want: "timestamp")
}

/// Decodes a nullable TIMESTAMP/TIMESTAMPTZ column as PG epoch microseconds.
export Row.TimestampUsOpt(&self, col: int): Error!?i64 {
    if self.IsNull(col) {
        return none
    }
    return some(try self.TimestampUs(col))
}

/// Decodes a TIMESTAMP/TIMESTAMPTZ column as std.time.Time.
/// Fails with TypeMismatch on PostgreSQL +/-infinity sentinels.
export Row.Time(&self, col: int): Error!time.Time {
    us := try self.TimestampUs(col)
    if us == PgTimestampMinInf || us == PgTimestampMaxInf {
        fail TypeMismatch(col, oid: self.ColOid(col), want: "time.Time")
    }
    return PgUsToTime(us)
}

/// Decodes a nullable TIMESTAMP/TIMESTAMPTZ column as ?std.time.Time.
export Row.TimeOpt(&self, col: int): Error!?time.Time {
    if self.IsNull(col) {
        return none
    }
    return some(try self.Time(col))
}

/// Decodes a PostgreSQL NUMERIC column into an exact decimal string (binary or text).
export Row.Numeric(self, a: &Arena, col: int): Error!str from self, a {
    (desc, raw) := self.GetField(col) else fail TypeMismatch(
        col,
        oid: self.ColOid(col),
        want: "numeric",
    )
    if desc.format == 1 {
        return try DecodeNumericBinary(a, raw)
    }
    return str.From(raw) else fail TypeMismatch(col, oid: desc.type_oid, want: "numeric")
}

/// Decodes a nullable NUMERIC column into an exact decimal string.
export Row.NumericOpt(self, a: &Arena, col: int): Error!?str from self, a {
    if self.IsNull(col) {
        return none
    }
    return some(try self.Numeric(a, col))
}

// ParseTextArrayItems parses PostgreSQL 1D text array syntax `{a,"b,c",\"d\"}`.
// Returns none on syntax error, nested unquoted braces, empty unquoted elements,
// trailing commas, or unquoted NULL elements.
ParseTextArrayItems(a: &Arena, s: str): OutOfMemory!?List[str] from a {
    if !s.StartsWith("{") || !s.EndsWith("}") {
        return none
    }
    inner := s[1..s.Len() - 1]
    var out := List[str].New(a)
    if inner.Len() == 0 {
        return some(out)
    }
    b := inner.AsBytes()
    var i := 0
    for i < b.Len() {
        var elem := Text.New(a)
        if b[i] == b'"' {
            i += 1
            var closed := false
            for i < b.Len() {
                c := b[i]
                if c == b'\\' {
                    if i + 1 >= b.Len() {
                        return none
                    }
                    i += 1
                    start := i
                    i += 1
                    for i < b.Len() && (b[i] & 0xC0) == 0x80 {
                        i += 1
                    }
                    piece := str.From(b[start..i]) else return none
                    try elem.Push(piece)
                } else if c == b'"' {
                    i += 1
                    closed = true
                    break
                } else {
                    start := i
                    for i < b.Len() && b[i] != b'\\' && b[i] != b'"' {
                        i += 1
                    }
                    piece := str.From(b[start..i]) else return none
                    try elem.Push(piece)
                }
            }
            if !closed {
                return none
            }
            try out.Push(elem.Done())
            if i < b.Len() {
                if b[i] != b',' {
                    return none
                }
                i += 1
                if i >= b.Len() {
                    return none
                }
            }
        } else {
            start := i
            for i < b.Len() && b[i] != b',' {
                c := b[i]
                if c == b'{' || c == b'}' || c == b'"' {
                    return none
                }
                i += 1
            }
            if i == start {
                return none
            }
            tok := str.From(b[start..i]) else return none
            if tok == "NULL" {
                return none
            }
            try out.Push(try a.Dup(tok))
            if i < b.Len() {
                i += 1
                if i >= b.Len() {
                    return none
                }
            }
        }
    }
    return some(out)
}

// CheckBinaryArrayHeader validates a 1D (or 0D empty) PG binary array header.
// Returns (elem_count, offset_of_first_elem) or none when malformed or count
// exceeds what the remaining payload bytes can hold.
CheckBinaryArrayHeader(
    raw: []u8,
    expect_elem_oid: u32,
    elem_min_bytes: int,
): ?(count: int, pos: int) {
    if raw.Len() < 12 {
        return none
    }
    ndim := GetBeI32(raw, 0)
    elem_oid := GetBe32(raw, 8)
    if expect_elem_oid != 0 && elem_oid != expect_elem_oid {
        return none
    }
    if ndim == 0 {
        if raw.Len() != 12 {
            return none
        }
        return some((count: 0, pos: 12))
    }
    if ndim != 1 || raw.Len() < 20 {
        return none
    }
    dim_len := int(GetBeI32(raw, 12))
    if dim_len < 0 {
        return none
    }
    rem := raw.Len() - 20
    if elem_min_bytes > 0 && dim_len > rem / elem_min_bytes {
        return none
    }
    return some((count: dim_len, pos: 20))
}

/// Decodes a 1D PostgreSQL integer[] (`int4[]`) column (binary or text).
export Row.I32Array(&self, a: &Arena, col: int): Error![]i32 from a {
    (desc, raw) := self.GetField(col) else fail TypeMismatch(
        col,
        oid: self.ColOid(col),
        want: "[]i32",
    )
    if desc.format == 1 {
        hdr := CheckBinaryArrayHeader(raw, OidInt4, 8) else fail TypeMismatch(
            col,
            oid: desc.type_oid,
            want: "[]i32",
        )
        out := try a.Slice[i32](hdr.count)
        var pos := hdr.pos
        for i in 0..hdr.count {
            if pos + 4 > raw.Len() {
                fail TypeMismatch(col, oid: desc.type_oid, want: "[]i32")
            }
            elen := int(GetBeI32(raw, pos))
            pos += 4
            if elen != 4 || pos + 4 > raw.Len() {
                fail TypeMismatch(col, oid: desc.type_oid, want: "[]i32")
            }
            out[i] = GetBeI32(raw, pos)
            pos += 4
        }
        if pos != raw.Len() {
            fail TypeMismatch(col, oid: desc.type_oid, want: "[]i32")
        }
        return out[..]
    }
    s := str.From(raw) else fail TypeMismatch(col, oid: desc.type_oid, want: "[]i32")
    var scratch := try a.Sub()
    defer scratch.Free()
    parsed := try ParseTextArrayItems(&scratch, s)
    items := parsed else fail TypeMismatch(col, oid: desc.type_oid, want: "[]i32")
    out := try a.Slice[i32](items.Len())
    for i, tok in items.Items() {
        v := tok.ParseInt() else fail TypeMismatch(col, oid: desc.type_oid, want: "[]i32")
        if v < -2_147_483_648 || v > 2_147_483_647 {
            fail TypeMismatch(col, oid: desc.type_oid, want: "[]i32")
        }
        out[i] = Trunc[i32](v)
    }
    return out[..]
}

/// Decodes a nullable int4[] column.
export Row.I32ArrayOpt(&self, a: &Arena, col: int): Error!?[]i32 from a {
    if self.IsNull(col) {
        return none
    }
    return some(try self.I32Array(a, col))
}

/// Decodes a 1D PostgreSQL bigint[] (`int8[]`) column (binary or text).
export Row.I64Array(&self, a: &Arena, col: int): Error![]i64 from a {
    (desc, raw) := self.GetField(col) else fail TypeMismatch(
        col,
        oid: self.ColOid(col),
        want: "[]i64",
    )
    if desc.format == 1 {
        hdr := CheckBinaryArrayHeader(raw, OidInt8, 12) else fail TypeMismatch(
            col,
            oid: desc.type_oid,
            want: "[]i64",
        )
        out := try a.Slice[i64](hdr.count)
        var pos := hdr.pos
        for i in 0..hdr.count {
            if pos + 4 > raw.Len() {
                fail TypeMismatch(col, oid: desc.type_oid, want: "[]i64")
            }
            elen := int(GetBeI32(raw, pos))
            pos += 4
            if elen != 8 || pos + 8 > raw.Len() {
                fail TypeMismatch(col, oid: desc.type_oid, want: "[]i64")
            }
            out[i] = GetBeI64(raw, pos)
            pos += 8
        }
        if pos != raw.Len() {
            fail TypeMismatch(col, oid: desc.type_oid, want: "[]i64")
        }
        return out[..]
    }
    s := str.From(raw) else fail TypeMismatch(col, oid: desc.type_oid, want: "[]i64")
    var scratch := try a.Sub()
    defer scratch.Free()
    parsed := try ParseTextArrayItems(&scratch, s)
    items := parsed else fail TypeMismatch(col, oid: desc.type_oid, want: "[]i64")
    out := try a.Slice[i64](items.Len())
    for i, tok in items.Items() {
        out[i] = tok.ParseInt() else fail TypeMismatch(col, oid: desc.type_oid, want: "[]i64")
    }
    return out[..]
}

/// Decodes a nullable int8[] column.
export Row.I64ArrayOpt(&self, a: &Arena, col: int): Error!?[]i64 from a {
    if self.IsNull(col) {
        return none
    }
    return some(try self.I64Array(a, col))
}

/// Decodes a 1D PostgreSQL text[] / varchar[] column (binary or text).
export Row.StrArray(&self, a: &Arena, col: int): Error![]str from a {
    (desc, raw) := self.GetField(col) else fail TypeMismatch(
        col,
        oid: self.ColOid(col),
        want: "[]str",
    )
    if desc.format == 1 {
        hdr := CheckBinaryArrayHeader(raw, 0, 4) else fail TypeMismatch(
            col,
            oid: desc.type_oid,
            want: "[]str",
        )
        var out := List[str].New(a)
        var pos := hdr.pos
        for _ in 0..hdr.count {
            if pos + 4 > raw.Len() {
                fail TypeMismatch(col, oid: desc.type_oid, want: "[]str")
            }
            elen := int(GetBeI32(raw, pos))
            pos += 4
            if elen < 0 || pos + elen > raw.Len() {
                fail TypeMismatch(col, oid: desc.type_oid, want: "[]str")
            }
            item := str.From(raw[pos..pos + elen]) else fail TypeMismatch(
                col,
                oid: desc.type_oid,
                want: "[]str",
            )
            try out.Push(try a.Dup(item))
            pos += elen
        }
        if pos != raw.Len() {
            fail TypeMismatch(col, oid: desc.type_oid, want: "[]str")
        }
        return out.Done()[..]
    }
    s := str.From(raw) else fail TypeMismatch(col, oid: desc.type_oid, want: "[]str")
    parsed := try ParseTextArrayItems(a, s)
    items := parsed else fail TypeMismatch(col, oid: desc.type_oid, want: "[]str")
    return items.Done()[..]
}

/// Decodes a nullable text[] / varchar[] column.
export Row.StrArrayOpt(&self, a: &Arena, col: int): Error!?[]str from a {
    if self.IsNull(col) {
        return none
    }
    return some(try self.StrArray(a, col))
}
