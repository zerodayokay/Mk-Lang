// Why: a UUID has the same 16 bytes in an application, a map and a
// database parameter. Text and protocol-specific wire layouts can differ.
//
// What: Uuid, FromBytes, Bytes, IsNil, Parse, ParseCompact, WriteText,
// and the Eq, Hash and Format implementations.
//
// How: store the bytes in display order. Check length and separators before
// decoding pairs, and check output capacity before writing the first byte.

import std.core

/// A plain 16-byte UUID in network order. Every bit pattern is valid.
/// Zero[Uuid]() is the nil UUID. Use ?Uuid and none for a missing value.
export struct Uuid {
    octets: [16]u8
}

/// The byte length of the lowercase 8-4-4-4-12 spelling, without a terminator.
export const TextLen: int = 36

/// The input has `got` bytes. The selected spelling requires `want`.
export error BadLength(want: int, got: int)

/// A hyphen is missing at this zero-based byte offset in grouped text.
export error BadSeparator(offset: int)

/// Expected an ASCII hex digit at this zero-based byte offset.
export error BadDigit(offset: int)

/// The output has `got` bytes. WriteText needs TextLen and wrote nothing.
export error TooSmall(got: int)

/// Copies the 16 bytes in network order. O(1), no allocation.
export FromBytes(octets: [16]u8): Uuid {
    return Uuid(octets)
}

/// Returns an independent copy in network order. O(1), no allocation.
export Uuid.Bytes(&self): [16]u8 {
    return self.octets
}

/// True exactly when all 16 bytes are zero. O(1), no allocation.
export Uuid.IsNil(&self): bool {
    return self.Eq(&Zero[Uuid]())
}

/// Reads exactly 8-4-4-4-12 ASCII hex digits in either case, separated by
/// hyphens. Checks length, then the four separators, then digits left to
/// right. Returns a value independent of s. O(1), no allocation.
export Parse(s: str): BadLength|BadSeparator|BadDigit!Uuid {
    if s.Len() != TextLen {
        fail BadLength(want: TextLen, got: s.Len())
    }
    b := s.AsBytes()
    for offset in [8, 13, 18, 23] {
        if b[offset] != b'-' {
            fail BadSeparator(offset)
        }
    }
    return try Decode(b, true)
}

/// Reads exactly 32 ASCII hex digits in either case, without separators.
/// Checks length before digits. Returns a value independent of s.
/// O(1), no allocation.
export ParseCompact(s: str): BadLength|BadDigit!Uuid {
    if s.Len() != 32 {
        fail BadLength(want: 32, got: s.Len())
    }
    return try Decode(s.AsBytes(), false)
}

// The four separators precede bytes 4, 6, 8 and 10 in the grouped form.
SeparatorBefore(i: int): bool {
    return i == 4 || i == 6 || i == 8 || i == 10
}

Decode(b: []u8, grouped: bool): BadDigit!Uuid {
    var octets: [16]u8 = Zero()
    var pos := 0
    for i in 0..16 {
        if grouped && SeparatorBefore(i) {
            pos += 1
        }
        hi := Digit(b[pos]) else fail BadDigit(offset: pos)
        lo := Digit(b[pos + 1]) else fail BadDigit(offset: pos + 1)
        octets[i] = (hi << 4) | lo
        pos += 2
    }
    return Uuid(octets)
}

Digit(c: u8): ?u8 {
    if c >= b'0' && c <= b'9' {
        return some(c - b'0')
    }
    lower := c | 0x20
    if lower >= b'a' && lower <= b'f' {
        return some(10 + (lower - b'a'))
    }
    return none
}

/// Writes TextLen lowercase grouped bytes and returns that prefix borrowing
/// dst. Leaves the suffix untouched. On TooSmall leaves all of dst untouched.
/// O(1), no allocation.
export Uuid.WriteText(&self, dst: mut []u8): TooSmall!str from dst {
    if dst.Len() < TextLen {
        fail TooSmall(got: dst.Len())
    }
    self.Encode(dst)
    return str.From(dst[..TextLen]).Must()
}

// Both callers provide at least TextLen bytes.
Uuid.Encode(&self, dst: mut []u8) {
    digits := b"0123456789abcdef"
    var pos := 0
    for i in 0..16 {
        if SeparatorBefore(i) {
            dst[pos] = b'-'
            pos += 1
        }
        b := self.octets[i]
        dst[pos] = digits[int(b >> 4)]
        dst[pos + 1] = digits[int(b & 0x0F)]
        pos += 2
    }
}

/// Compares all 16 bytes. O(1), no allocation.
impl Eq for Uuid {
    Eq(&self, other: &Uuid): bool {
        return core.BytesEqual(&self.octets, 0, &other.octets)
    }
}

/// Feeds all 16 bytes to h in network order. O(1), no allocation.
impl Hash for Uuid {
    Hash(&self, h: mut Hasher) {
        h.Bytes(&self.octets)
    }
}

/// Writes the lowercase grouped spelling in one Writer.Bytes call.
/// Uses a fixed stack buffer and propagates the writer's error.
impl Format for Uuid {
    Format(&self, w: mut Writer): WriteError!void {
        var buf: [TextLen]u8 = Zero()
        self.Encode(mut buf)
        try w.Bytes(&buf)
    }
}
