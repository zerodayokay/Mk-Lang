// Why: a configuration number must fit its declared type, and a date
// without a zone must not silently become a UTC instant.
//
// What: booleans, integer and floating-point literals, dates and times.
//
// How: validate the narrower TOML grammar before using core conversions.
// Keep validated timestamps as text, including fractional seconds.

import std.ascii
import std.math
import std.time

EndToken(b: u8): bool {
    return b == 32 || b == 9 || b == 10 || b == 13 || b == b'#' ||
        b == b',' || b == b']' || b == b'}'
}

Cursor.Scalar(mut self, a: &Arena): Error!Node from a {
    pos := self.Pos()
    begin := self.i
    for !self.End() && !EndToken(self.Head()) { self.i += 1 }
    if self.i == begin { fail Reject(Problem.Syntax, pos) }
    date := self.i - begin >= 5 && self.s.Byte(begin + 4) == b'-' &&
        Two(self.s.AsBytes(), begin) >= 0 && Two(self.s.AsBytes(), begin + 2) >= 0
    clock := self.i - begin >= 3 && self.s.Byte(begin + 2) == b':'
    // A single space may replace T between date and time.
    if date && self.i - begin == 10 && self.Head() == 32 &&
        self.i + 1 < self.s.Len() && ascii.IsDigit(self.s.Byte(self.i + 1)) {
        self.i += 1
        for !self.End() && !EndToken(self.Head()) { self.i += 1 }
    }
    s := self.s[begin..self.i]
    if date || clock {
        k := DateKind(s, date) else fail Reject(Problem.BadTime, pos)
        return Node(kind: k, text: try a.Dup(s), key: "", ..zero)
    }
    if s == "true" || s == "false" {
        return Node(kind: Kind.Boolean, flag: s == "true", text: "", key: "", ..zero)
    }
    if s == "inf" || s == "+inf" || s == "-inf" {
        v := if s == "-inf" { -math.Inf } else { math.Inf }
        return Node(kind: Kind.Float, real: v, text: "", key: "", ..zero)
    }
    if s == "nan" || s == "+nan" || s == "-nan" {
        v := if s == "-nan" { -math.Nan } else { math.Nan }
        return Node(kind: Kind.Float, real: v, text: "", key: "", ..zero)
    }
    return try Number(a, s, pos)
}

// Returns -1 on a short field or any non-decimal digit.
Two(b: []u8, i: int): int {
    if i + 2 > b.Len() || !ascii.IsDigit(b[i]) || !ascii.IsDigit(b[i + 1]) { return -1 }
    return 10 * int(b[i] - b'0') + int(b[i + 1] - b'0')
}

DateKind(s: str, date: bool): ?Kind {
    b := s.AsBytes()
    n := b.Len()
    var i := 0
    if date {
        if n < 10 || b[4] != b'-' || b[7] != b'-' { return none }
        century := Two(b, 0)
        year := Two(b, 2)
        if century < 0 || year < 0 { return none }
        _ = time.CivilDate.New(Cast[i32](century * 100 + year), Two(b, 5), Two(b, 8)) else {
            return none
        }
        if n == 10 { return some(Kind.LocalDate) }
        if b[10] != 32 && b[10] != b'T' && b[10] != b't' { return none }
        i = 11
    }
    if i + 8 > n || b[i + 2] != b':' || b[i + 5] != b':' { return none }
    h := Two(b, i)
    m := Two(b, i + 3)
    sec := Two(b, i + 6)
    if h < 0 || h >= 24 || m < 0 || m >= 60 || sec < 0 || sec >= 60 { return none }
    i += 8
    if i < n && b[i] == b'.' {
        i += 1
        start := i
        for i < n && ascii.IsDigit(b[i]) { i += 1 }
        if i == start { return none }
    }
    if i == n { return some(if date { Kind.LocalDateTime } else { Kind.LocalTime }) }
    if !date { return none }
    if (b[i] == b'Z' || b[i] == b'z') && i + 1 == n { return some(Kind.OffsetDateTime) }
    if i + 6 != n || (b[i] != b'+' && b[i] != b'-') || b[i + 3] != b':' { return none }
    oh := Two(b, i + 1)
    om := Two(b, i + 4)
    if oh < 0 || oh >= 24 || om < 0 || om >= 60 { return none }
    return some(Kind.OffsetDateTime)
}

Radix(s: str): int {
    if s.Len() < 2 || s.Byte(0) != b'0' { return 10 }
    return match s.Byte(1) {
        b'x' { 16 }
        b'o' { 8 }
        b'b' { 2 }
        _ { 10 }
    }
}

BaseInteger(s: str, radix: int, pos: Position): Invalid!i64 {
    var value: i64 = 0
    limit: i64 = 0x7FFF_FFFF_FFFF_FFFF
    var digit := false
    for i in 2..s.Len() {
        c := s.Byte(i)
        if c == b'_' && digit {
            digit = false
            continue
        }
        v := ascii.HexValue(c) else fail Reject(Problem.BadNumber, pos)
        if int(v) >= radix || value > (limit - i64(v)) / i64(radix) {
            fail Reject(Problem.BadNumber, pos)
        }
        value = value * i64(radix) + i64(v)
        digit = true
    }
    if !digit { fail Reject(Problem.BadNumber, pos) }
    return value
}

Digits(b: []u8, start: int): int {
    var i := start
    for i < b.Len() && ascii.IsDigit(b[i]) { i += 1 }
    return i
}

Number(a: &Arena, raw: str, pos: Position): Error!Node {
    radix := Radix(raw)
    if radix != 10 {
        n := try BaseInteger(raw, radix, pos)
        return Node(kind: Kind.Integer, integer: n, key: "", text: "", ..zero)
    }
    var s := raw
    if raw.Has("_") {
        var clean := Text.New(a)
        var start := 0
        for j in 0..raw.Len() {
            if raw.Byte(j) == b'_' {
                if j == 0 || j + 1 == raw.Len() || !ascii.IsDigit(raw.Byte(j - 1)) ||
                    !ascii.IsDigit(raw.Byte(j + 1)) {
                    fail Reject(Problem.BadNumber, pos)
                }
                try clean.Push(raw[start..j])
                start = j + 1
            }
        }
        try clean.Push(raw[start..])
        s = clean.Done()
    }
    b := s.AsBytes()
    n := b.Len()
    first := if b[0] == b'-' || b[0] == b'+' { 1 } else { 0 }
    var i := Digits(b, first)
    if i == first || (i - first > 1 && b[first] == b'0') { fail Reject(Problem.BadNumber, pos) }
    if i == n {
        value := s.ParseInt() else fail Reject(Problem.BadNumber, pos)
        return Node(kind: Kind.Integer, integer: value, key: "", text: "", ..zero)
    }
    if b[i] == b'.' {
        start := i + 1
        i = Digits(b, start)
        if i == start { fail Reject(Problem.BadNumber, pos) }
    }
    if i < n && (b[i] == b'e' || b[i] == b'E') {
        i += 1
        if i < n && (b[i] == b'-' || b[i] == b'+') { i += 1 }
        start := i
        i = Digits(b, start)
        if i == start { fail Reject(Problem.BadNumber, pos) }
    }
    if i != n { fail Reject(Problem.BadNumber, pos) }
    real := s.ParseFloat() else fail Reject(Problem.BadNumber, pos)
    return Node(kind: Kind.Float, real, key: "", text: "", ..zero)
}
