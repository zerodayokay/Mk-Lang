// Why: imported amounts and database fields must survive a text round trip.
// What: Syntax, Parse, Decimal.FormatInto and Format.
// How: read the unsigned magnitude with a sign-specific limit. Write digits
// from the end of a fixed buffer, keeping every fractional place.

/// Invalid decimal spelling at a zero-based byte offset. The offset is
/// the input length when a required digit is missing at the end.
export error Syntax(offset: int)

/// Reads an optional sign and ASCII digits, optionally followed by a point
/// and more digits. Fails on the first Syntax, InvalidScale (more than 18
/// fractional digits) or Overflow (coefficient outside i64). O(input bytes),
/// allocates nothing and borrows nothing from s.
export Parse(s: str): Syntax|InvalidScale|Overflow!Decimal {
    b := s.AsBytes()
    var start := 0
    neg := b.Len() > 0 && b[0] == b'-'
    if neg || b.Len() > 0 && b[0] == b'+' {
        start = 1
    }
    // i64's negative range contains one extra integer.
    limit: u64 = if neg { 0x8000000000000000 } else { 0x7fffffffffffffff }
    var magnitude: u64 = 0
    var point := false
    var scale := 0
    for i in start..b.Len() {
        c := b[i]
        if c == b'.' && i != start && !point {
            point = true
            continue
        }
        if c < b'0' || c > b'9' {
            fail Syntax(offset: i)
        }
        if point {
            scale += 1
            if scale > MaxScale {
                fail InvalidScale(scale)
            }
        }
        digit := u64(c - b'0')
        if magnitude > limit / 10 || magnitude == limit / 10 && digit > limit % 10 {
            fail Overflow
        }
        magnitude = magnitude * 10 + digit
    }
    if start == b.Len() || point && scale == 0 {
        fail Syntax(offset: b.Len())
    }
    coefficient := Trunc[i64](if neg { 0 -% magnitude } else { magnitude })
    return Decimal(coefficient, scale)
}

/// Writes the signed decimal into the suffix of buf and returns that
/// suffix, preserving the scale. O(1), allocates nothing.
export Decimal.FormatInto(self, buf: mut [21]u8): str from buf {
    var magnitude := Trunc[u64](self.coefficient)
    if self.coefficient < 0 {
        magnitude = 0 -% magnitude
    }
    var at := 21
    for _ in 0..self.scale {
        at -= 1
        buf[at] = b'0' + Trunc[u8](magnitude % 10)
        magnitude /= 10
    }
    if self.scale > 0 {
        at -= 1
        buf[at] = b'.'
    }
    for {
        at -= 1
        buf[at] = b'0' + Trunc[u8](magnitude % 10)
        magnitude /= 10
        if magnitude == 0 {
            break
        }
    }
    if self.coefficient < 0 {
        at -= 1
        buf[at] = b'-'
    }
    // The suffix contains ASCII only.
    return str.From(buf[at..]).Must()
}

/// Writes the signed value with all its fractional places. One call of
/// Writer.Bytes, at most 21 bytes. Forwards WriteError and allocates nothing.
impl Format for Decimal {
    Format(&self, w: mut Writer): WriteError!void {
        var buf: [21]u8 = Zero()
        try w.Bytes(self.FormatInto(mut buf).AsBytes())
    }
}
