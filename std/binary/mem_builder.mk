// Why: the size of a file or a message is often known only once it is written.
// What: Builder.New, Position, Remaining, AsBytes, Done, Bytes, fixed-width
// fields and byte strings after their length.
// How: append to a list in the caller's arena. Check the limit before the list
// grows, and take room for the whole field before its first byte.

/// A writer that grows in an arena, up to a limit in bytes. Each operation
/// writes the entire field or changes nothing. It fails with Bounds past the
/// limit, before any memory is taken, and with OutOfMemory when the arena
/// cannot grow.
export view struct Builder {
    out: List[u8]
    order: Order
    limit: int
}

/// Starts empty in `a`, in the selected byte order, for at most `limit` bytes. A
/// limit below zero counts as zero. It bounds what is written and not the spare
/// room of a growing list. O(1), allocates nothing until the first field.
export Builder.New(a: &Arena, order: Order, limit: int): Builder {
    return Builder(out: List[u8].New(a), order, limit: if limit < 0 { 0 } else { limit })
}

/// Returns the number of bytes written. O(1), no allocation.
export Builder.Position(&self): int {
    return self.out.Len()
}

/// Returns the number of bytes left up to the limit. O(1), no allocation.
export Builder.Remaining(&self): int {
    return self.limit - self.out.Len()
}

/// Borrows everything written so far, for a checksum over it. O(1), no
/// allocation.
export Builder.AsBytes(&self): []u8 from self {
    return self.out[..]
}

/// Ends the builder and returns everything written. The bytes live as long as
/// the arena. O(1), no allocation.
export Builder.Done(self): []u8 {
    Builder(out, ..) := self
    return out.Done()[..]
}

/// Appends all of src. Bounds past the limit, OutOfMemory when the arena cannot
/// grow. Amortized O(src.Len()).
export Builder.Bytes(mut self, src: []u8): Bounds|OutOfMemory!void {
    try Check(self.limit, self.Position(), src.Len())
    try self.out.Extend(src)
}

/// Appends a u8. Bounds past the limit, OutOfMemory when the arena cannot
/// grow. Amortized O(1).
export Builder.PutU8(mut self, x: u8): Bounds|OutOfMemory!void {
    try self.Bytes(&[x])
}

/// Appends a u16. Bounds past the limit, OutOfMemory when the arena cannot
/// grow. Amortized O(1).
export Builder.PutU16(mut self, x: u16): Bounds|OutOfMemory!void {
    var field: [2]u8 = [0; 2]
    self.order.PutU16(mut field, 0, x).Must() // field has the width of x
    try self.Bytes(&field)
}

/// Appends a u32. Bounds past the limit, OutOfMemory when the arena cannot
/// grow. Amortized O(1).
export Builder.PutU32(mut self, x: u32): Bounds|OutOfMemory!void {
    var field: [4]u8 = [0; 4]
    self.order.PutU32(mut field, 0, x).Must() // field has the width of x
    try self.Bytes(&field)
}

/// Appends a u64. Bounds past the limit, OutOfMemory when the arena cannot
/// grow. Amortized O(1).
export Builder.PutU64(mut self, x: u64): Bounds|OutOfMemory!void {
    var field: [8]u8 = [0; 8]
    self.order.PutU64(mut field, 0, x).Must() // field has the width of x
    try self.Bytes(&field)
}

/// Appends an i8. Bounds past the limit, OutOfMemory when the arena cannot
/// grow. Amortized O(1).
export Builder.PutI8(mut self, x: i8): Bounds|OutOfMemory!void {
    try self.PutU8(Trunc[u8](x))
}

/// Appends an i16. Bounds past the limit, OutOfMemory when the arena cannot
/// grow. Amortized O(1).
export Builder.PutI16(mut self, x: i16): Bounds|OutOfMemory!void {
    try self.PutU16(Trunc[u16](x))
}

/// Appends an i32. Bounds past the limit, OutOfMemory when the arena cannot
/// grow. Amortized O(1).
export Builder.PutI32(mut self, x: i32): Bounds|OutOfMemory!void {
    try self.PutU32(Trunc[u32](x))
}

/// Appends an i64. Bounds past the limit, OutOfMemory when the arena cannot
/// grow. Amortized O(1).
export Builder.PutI64(mut self, x: i64): Bounds|OutOfMemory!void {
    try self.PutU64(Trunc[u64](x))
}

/// Appends the bits of an f32, which keeps the sign of zero and every NaN.
/// Bounds past the limit, OutOfMemory when the arena cannot grow. Amortized
/// O(1).
export Builder.PutF32(mut self, x: f32): Bounds|OutOfMemory!void {
    try self.PutU32(x.Bits())
}

/// Appends the bits of an f64, which keeps the sign of zero and every NaN.
/// Bounds past the limit, OutOfMemory when the arena cannot grow. Amortized
/// O(1).
export Builder.PutF64(mut self, x: f64): Bounds|OutOfMemory!void {
    try self.PutU64(x.Bits())
}

/// Appends the length of src as a u16 and then src, or neither. Bounds past the
/// limit or when the length does not fit in a u16, OutOfMemory when the arena
/// cannot grow. Amortized O(src.Len()).
export Builder.SizedU16(mut self, src: []u8): Bounds|OutOfMemory!void {
    try {
        self.Room(2, 0xFFFF, src.Len())
        self.PutU16(Cast[u16](src.Len()))
        self.Bytes(src)
    }
}

/// Appends the length of src as a u32 and then src, or neither. Bounds past the
/// limit or when the length does not fit in a u32, OutOfMemory when the arena
/// cannot grow. Amortized O(src.Len()).
export Builder.SizedU32(mut self, src: []u8): Bounds|OutOfMemory!void {
    try {
        self.Room(4, 0xFFFF_FFFF, src.Len())
        self.PutU32(Cast[u32](src.Len()))
        self.Bytes(src)
    }
}

/// Appends the length of src as a u64 and then src, or neither. Bounds past the
/// limit, OutOfMemory when the arena cannot grow. Amortized O(src.Len()).
export Builder.SizedU64(mut self, src: []u8): Bounds|OutOfMemory!void {
    try {
        self.Room(8, self.limit, src.Len())
        self.PutU64(Cast[u64](src.Len()))
        self.Bytes(src)
    }
}

// Takes memory for a length of `width` bytes and n bytes of at most `most`, so
// that writing both cannot fail halfway.
Builder.Room(mut self, width: int, most: int, n: int): Bounds|OutOfMemory!void {
    // A slice never comes within 8 bytes of the largest int.
    needed := width + n
    try Check(self.limit, self.Position(), needed)
    if n > most { fail Bounds(offset: self.Position(), needed, remaining: width + most) }
    try self.out.Reserve(needed)
}
