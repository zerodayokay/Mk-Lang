// Why: file and protocol integers can start on any byte, in either byte order.
// What: Order, Little, Big, Bounds and checked fixed-width integer operations.
// How: check the whole field before accessing a byte. Assemble unsigned words
// with shifts and use Trunc to preserve the bits of signed values.

/// Byte order for a sequence of integer fields. Choose Little or Big.
export struct Order {
    big: bool
}

/// The least significant byte comes first.
export const Little: Order = Order(big: false)

/// The most significant byte comes first.
export const Big: Order = Order(big: true)

/// The requested field does not fit. The byte offset and requested size are
/// reported unchanged, even when negative. An invalid offset has zero bytes
/// remaining. A failed operation leaves the position and bytes unchanged.
export error Bounds(offset: int, needed: int, remaining: int)

// Subtract only after validating offset. Even an offset or size at either
// end of the int range cannot overflow this check.
Check(size: int, offset: int, needed: int): Bounds!void {
    if offset < 0 || offset > size {
        fail Bounds(offset, needed, remaining: 0)
    }
    remaining := size - offset
    if needed < 0 || needed > remaining {
        fail Bounds(offset, needed, remaining)
    }
}

/// Reads a u16 at byte offset `at`. Bounds if it does not fit. O(1), no allocation.
export Order.U16(self, src: []u8, at: int): Bounds!u16 {
    try Check(src.Len(), at, 2)
    if self.big {
        return u16(src[at]) << 8 | u16(src[at + 1])
    }
    return u16(src[at]) | u16(src[at + 1]) << 8
}

// The caller has checked the entire 4- or 8-byte field.
Order.Word(self, src: []u8, at: int): u32 {
    if self.big {
        hi := u32(src[at]) << 24 | u32(src[at + 1]) << 16
        return hi | u32(src[at + 2]) << 8 | u32(src[at + 3])
    }
    lo := u32(src[at]) | u32(src[at + 1]) << 8
    return lo | u32(src[at + 2]) << 16 | u32(src[at + 3]) << 24
}

/// Reads a u32 at byte offset `at`. Bounds if it does not fit. O(1), no allocation.
export Order.U32(self, src: []u8, at: int): Bounds!u32 {
    try Check(src.Len(), at, 4)
    return self.Word(src, at)
}

/// Reads a u64 at byte offset `at`. Bounds if it does not fit. O(1), no allocation.
export Order.U64(self, src: []u8, at: int): Bounds!u64 {
    try Check(src.Len(), at, 8)
    first := u64(self.Word(src, at))
    second := u64(self.Word(src, at + 4))
    return if self.big { first << 32 | second } else { first | second << 32 }
}

/// Reads an i16 at byte offset `at`. Bounds if it does not fit. O(1), no allocation.
export Order.I16(self, src: []u8, at: int): Bounds!i16 {
    return Trunc[i16](try self.U16(src, at))
}

/// Reads an i32 at byte offset `at`. Bounds if it does not fit. O(1), no allocation.
export Order.I32(self, src: []u8, at: int): Bounds!i32 {
    return Trunc[i32](try self.U32(src, at))
}

/// Reads an i64 at byte offset `at`. Bounds if it does not fit. O(1), no allocation.
export Order.I64(self, src: []u8, at: int): Bounds!i64 {
    return Trunc[i64](try self.U64(src, at))
}

/// Stores a u16 at byte offset `at`. Bounds if it does not fit. O(1), no allocation.
export Order.PutU16(self, dst: mut []u8, at: int, x: u16): Bounds!void {
    try Check(dst.Len(), at, 2)
    if self.big {
        dst[at] = Trunc[u8](x >> 8)
        dst[at + 1] = Trunc[u8](x)
    } else {
        dst[at] = Trunc[u8](x)
        dst[at + 1] = Trunc[u8](x >> 8)
    }
}

// As for Word, the caller has checked the entire field before the first store.
Order.PutWord(self, dst: mut []u8, at: int, x: u32) {
    if self.big {
        dst[at] = Trunc[u8](x >> 24)
        dst[at + 1] = Trunc[u8](x >> 16)
        dst[at + 2] = Trunc[u8](x >> 8)
        dst[at + 3] = Trunc[u8](x)
    } else {
        dst[at] = Trunc[u8](x)
        dst[at + 1] = Trunc[u8](x >> 8)
        dst[at + 2] = Trunc[u8](x >> 16)
        dst[at + 3] = Trunc[u8](x >> 24)
    }
}

/// Stores a u32 at byte offset `at`. Bounds if it does not fit. O(1), no allocation.
export Order.PutU32(self, dst: mut []u8, at: int, x: u32): Bounds!void {
    try Check(dst.Len(), at, 4)
    self.PutWord(dst, at, x)
}

/// Stores a u64 at byte offset `at`. Bounds if it does not fit. O(1), no allocation.
export Order.PutU64(self, dst: mut []u8, at: int, x: u64): Bounds!void {
    try Check(dst.Len(), at, 8)
    lo := Trunc[u32](x)
    hi := Trunc[u32](x >> 32)
    if self.big {
        self.PutWord(dst, at, hi)
        self.PutWord(dst, at + 4, lo)
    } else {
        self.PutWord(dst, at, lo)
        self.PutWord(dst, at + 4, hi)
    }
}

/// Stores an i16 at byte offset `at`. Bounds if it does not fit. O(1), no allocation.
export Order.PutI16(self, dst: mut []u8, at: int, x: i16): Bounds!void {
    try self.PutU16(dst, at, Trunc[u16](x))
}

/// Stores an i32 at byte offset `at`. Bounds if it does not fit. O(1), no allocation.
export Order.PutI32(self, dst: mut []u8, at: int, x: i32): Bounds!void {
    try self.PutU32(dst, at, Trunc[u32](x))
}

/// Stores an i64 at byte offset `at`. Bounds if it does not fit. O(1), no allocation.
export Order.PutI64(self, dst: mut []u8, at: int, x: i64): Bounds!void {
    try self.PutU64(dst, at, Trunc[u64](x))
}
