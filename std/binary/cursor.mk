// Why: a parser needs bounded views of consecutive fields without copying.
// What: Cursor.New, Position, Remaining, Take and fixed-width reads.
// How: hold the source loan separately from the position. Advance only once
// the whole field is available.

/// A cursor over borrowed input. Slices returned by Take stay valid across
/// subsequent reads for as long as their source is borrowed.
export view struct Cursor {
    data: []u8
    pos: int
    order: Order
}

/// Starts at byte zero of data, in the selected byte order. O(1), no allocation.
export Cursor.New(data: []u8, order: Order): Cursor from data {
    return Cursor(data, pos: 0, order)
}

/// Returns the byte offset of the next field. O(1), no allocation.
export Cursor.Position(&self): int {
    return self.pos
}

/// Returns the number of unread bytes. O(1), no allocation.
export Cursor.Remaining(&self): int {
    return self.data.Len() - self.pos
}

/// Borrows the next n bytes and advances. Bounds if n is negative or exceeds
/// Remaining. O(1), no copying or allocation.
export Cursor.Take(mut self, n: int): Bounds![]u8 from self.data {
    start := self.pos
    try Check(self.data.Len(), start, n)
    self.pos += n
    return self.data[start..self.pos]
}

/// Reads a u16 and advances. Bounds on short input. O(1), no allocation.
export Cursor.U16(mut self): Bounds!u16 {
    x := try self.order.U16(self.data, self.pos)
    self.pos += 2
    return x
}

/// Reads a u32 and advances. Bounds on short input. O(1), no allocation.
export Cursor.U32(mut self): Bounds!u32 {
    x := try self.order.U32(self.data, self.pos)
    self.pos += 4
    return x
}

/// Reads a u64 and advances. Bounds on short input. O(1), no allocation.
export Cursor.U64(mut self): Bounds!u64 {
    x := try self.order.U64(self.data, self.pos)
    self.pos += 8
    return x
}

/// Reads an i16 and advances. Bounds on short input. O(1), no allocation.
export Cursor.I16(mut self): Bounds!i16 {
    x := try self.order.I16(self.data, self.pos)
    self.pos += 2
    return x
}

/// Reads an i32 and advances. Bounds on short input. O(1), no allocation.
export Cursor.I32(mut self): Bounds!i32 {
    x := try self.order.I32(self.data, self.pos)
    self.pos += 4
    return x
}

/// Reads an i64 and advances. Bounds on short input. O(1), no allocation.
export Cursor.I64(mut self): Bounds!i64 {
    x := try self.order.I64(self.data, self.pos)
    self.pos += 8
    return x
}
