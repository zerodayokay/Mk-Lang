// Why: a fixed buffer must keep its contents on a short write.
// What: Writer.New, Position, Remaining, Bytes and fixed-width writes.
// How: borrow the output exclusively and advance only after a checked store.

/// A writer over caller-owned bytes. Each operation writes the entire field
/// or leaves the buffer and position unchanged.
export view struct Writer {
    data: mut []u8
    pos: int
    order: Order
}

/// Starts at byte zero of data, in the selected byte order. O(1), no allocation.
export Writer.New(data: mut []u8, order: Order): Writer from data {
    return Writer(data, pos: 0, order)
}

/// Returns the number of bytes written. O(1), no allocation.
export Writer.Position(&self): int {
    return self.pos
}

/// Returns the number of bytes left to write. O(1), no allocation.
export Writer.Remaining(&self): int {
    return self.data.Len() - self.pos
}

/// Copies all of src and advances. Bounds if too little space remains.
/// O(src.Len()), no allocation.
export Writer.Bytes(mut self, src: []u8): Bounds!void {
    n := src.Len()
    try Check(self.data.Len(), self.pos, n)
    (mut self.data[self.pos..self.pos + n]).CopyFrom(src)
    self.pos += n
}

/// Writes a u16 and advances. Bounds on short output. O(1), no allocation.
export Writer.PutU16(mut self, x: u16): Bounds!void {
    try self.order.PutU16(mut self.data, self.pos, x)
    self.pos += 2
}

/// Writes a u32 and advances. Bounds on short output. O(1), no allocation.
export Writer.PutU32(mut self, x: u32): Bounds!void {
    try self.order.PutU32(mut self.data, self.pos, x)
    self.pos += 4
}

/// Writes a u64 and advances. Bounds on short output. O(1), no allocation.
export Writer.PutU64(mut self, x: u64): Bounds!void {
    try self.order.PutU64(mut self.data, self.pos, x)
    self.pos += 8
}

/// Writes an i16 and advances. Bounds on short output. O(1), no allocation.
export Writer.PutI16(mut self, x: i16): Bounds!void {
    try self.order.PutI16(mut self.data, self.pos, x)
    self.pos += 2
}

/// Writes an i32 and advances. Bounds on short output. O(1), no allocation.
export Writer.PutI32(mut self, x: i32): Bounds!void {
    try self.order.PutI32(mut self.data, self.pos, x)
    self.pos += 4
}

/// Writes an i64 and advances. Bounds on short output. O(1), no allocation.
export Writer.PutI64(mut self, x: i64): Bounds!void {
    try self.order.PutI64(mut self.data, self.pos, x)
    self.pos += 8
}
