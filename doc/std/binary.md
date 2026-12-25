# std.binary

Use `std.binary` for fixed-width integers in packets and files. A field can start at any byte. Choose `binary.Little` for the least significant byte first or `binary.Big` for the most significant byte first. Both orders work independently of the machine running the code.

## Read or write one field

Pass a slice and a zero-based byte offset to an order's methods. `U16`, `U32` and `U64` read unsigned integers. `I16`, `I32` and `I64` read signed two's complement integers. Add `Put` to any of these names to write the same representation.

```mk
// verdict: ok
import std.binary

export Main(sys: &System): binary.Bounds!void {
    var packet: [6]u8 = [0xAA; 6]
    try binary.Big.PutI32(mut packet[..], 1, -2)
    Assert(try binary.Big.I32(packet[..], 1) == -2)
    Assert(try binary.Little.U32(packet[..], 1) == 0xFEFF_FFFF)
    Assert(packet[0] == 0xAA && packet[5] == 0xAA)
}
```

A checked fixed-width read can be part of a `noalloc` function. The compiler checks both the normal return and the path that records and propagates `Bounds`. This promise says nothing about other effects such as a scheduler wait.

```mk
// verdict: ok
import std.binary

noalloc PacketLength(header: []u8): binary.Bounds!u32 {
    return try binary.Big.U32(header, 1)
}
```

## Read consecutive fields

A `Cursor` starts at offset zero. Each successful read advances `Position()` and reduces `Remaining()` by the field width. `Take(n)` borrows exactly the next `n` bytes. Pass that slice to another cursor to keep an inner parser inside the field.

The example reads a little-endian length, a big-endian field of that length and a little-endian trailer. The cursor can advance while the field is still in use because `Take` returns a view of the original input through `from self.data`.

```mk
// verdict: ok
import std.binary

export Main(sys: &System): binary.Bounds!void {
    var c := binary.Cursor.New(b"\x02\x00\x12\x34\x78\x56", binary.Little)
    n := try c.U16()
    field := try c.Take(int(n))
    trailer := try c.U16()
    var inner := binary.Cursor.New(field, binary.Big)
    Assert(try inner.U16() == 0x1234 && inner.Remaining() == 0)
    Assert(trailer == 0x5678 && c.Position() == 6)
}
```

Changing the source while the field is live would invalidate the borrow.

```mk
// verdict: reject E0502
import std.binary

Invalid(): binary.Bounds!u8 {
    var data: [2]u8 = [1, 2]
    var c := binary.Cursor.New(data[..], binary.Big)
    field := try c.Take(1)
    data[0] = 0 // <- E0502
    return field[0]
}
```

## Write to a caller buffer

`binary.Writer` holds an exclusive borrow of the destination until the last use of the writer. `Bytes` copies one entire slice. Save `Position()` to find the prefix that was written.

```mk
// verdict: ok
import std.binary

export Main(sys: &System): binary.Bounds!void {
    var buf: [5]u8 = [0; 5]
    var w := binary.Writer.New(mut buf[..], binary.Big)
    try w.Bytes(b"Q")
    try w.PutU32(4)
    used := w.Position()
    Assert(used == 5 && buf[0] == b'Q' && buf[4] == 4)
}
```

Finish using the writer before reading the output directly.

```mk
// verdict: reject E0504
import std.binary

Invalid(): binary.Bounds!u8 {
    var data: [2]u8 = [0; 2]
    var w := binary.Writer.New(mut data[..], binary.Big)
    old := data[0] // <- E0504
    try w.PutU16(7)
    return old
}
```

## Write without knowing the size

`binary.Builder` appends to memory it takes from an arena, for a file or a message whose size is known only at the end. It has the calls of a `Writer`, and also `PutU8`, `PutI8`, `PutF32` and `PutF64`. A float is written by its bits, so a negative zero and every NaN stay what they are. `SizedU16`, `SizedU32` and `SizedU64` write the length of a byte string and then its bytes. `Done()` ends the builder and returns the bytes, which live as long as the arena.

`New` takes the largest size the output may have. A field that would pass it fails with `binary.Bounds` before any memory is taken, so a damaged length cannot use up the machine's memory.

```mk
// verdict: ok
import std.binary

Record(a: &Arena, name: str, weight: f64): binary.Bounds|OutOfMemory![]u8 from a {
    var b := binary.Builder.New(a, binary.Little, 1 << 20)
    try {
        b.Bytes(b"REC1")
        b.SizedU32(name.AsBytes())
        b.PutF64(weight)
    }
    return b.Done()
}

export Main(sys: &System): binary.Bounds|OutOfMemory!void {
    data := try Record(sys.arena, "bolt", 0.5)
    var c := binary.Cursor.New(data[4..], binary.Little)
    name := try c.Take(Cast[int](try c.U32()))
    Assert(name.Len() == 4 && name[0] == b'b')
    Assert(f64.FromBits(try c.U64()) == 0.5 && c.Remaining() == 0)
}
```

`AsBytes()` borrows what is written so far. Use it to append a checksum of the bytes before it. When the size is known, a `Writer` over one slice of that size takes less memory, because a growing list can leave its earlier buffers in the arena.

## Errors and cost

The error of every operation is `binary.Bounds(offset, needed, remaining)`. A `Builder` can also fail with `OutOfMemory`. All three fields count bytes. `offset` is relative to the slice used to start the operation. A negative offset or one past the end has zero bytes remaining. `Take` reports a negative count as supplied in `needed`. A zero-length transfer succeeds even at the end.

For a `Builder`, `remaining` counts up to its limit. For a length prefix that cannot hold the length, it is the largest size that such a field can have.

A failed call changes neither the position nor the output. Earlier successful calls remain in effect. To check the size of a whole record before writing, compare its size with `Remaining()` first.

```mk
// verdict: ok
import std.binary

export Main(sys: &System): binary.Bounds!void {
    var buf: [3]u8 = [0xAA; 3]
    var w := binary.Writer.New(mut buf[..], binary.Little)
    try w.Bytes(b"x")
    w.PutU32(0) else e {
        match e {
            binary.Bounds(offset, needed, remaining) {
                Assert(offset == 1 && needed == 4 && remaining == 2)
            }
        }
        Assert(w.Position() == 1)
        try w.PutU16(0x1234)
        Assert(buf[0] == b'x' && buf[1] == 0x34 && buf[2] == 0x12)
        return
    }
    Assert(false)
}
```

Only a `Builder` allocates. All other operations use constant auxiliary space. Only `Bytes` and the `Sized` calls take time proportional to the input length, and an append to a `Builder` takes amortized constant time per byte. Every other operation, including `Take`, takes constant time. The module works on [freestanding targets](../reference.md#freestanding).

## API

<!-- api:begin -->
Stability: Stable.

### `Big`

```
export const Big: Order
```

The most significant byte comes first.

### `Bounds`

```
export error Bounds(offset: int, needed: int, remaining: int)
```

The requested field does not fit. The byte offset and requested size are
reported unchanged, even when negative. An invalid offset has zero bytes
remaining. A failed operation leaves the position and bytes unchanged.

### `Builder`

```
export view struct Builder
```

A writer that grows in an arena, up to a limit in bytes. Each operation
writes the entire field or changes nothing. It fails with Bounds past the
limit, before any memory is taken, and with OutOfMemory when the arena
cannot grow.

### `Builder.AsBytes`

```
export Builder.AsBytes(&self): []u8 from self
```

- Flows: The result borrows from self.

Borrows everything written so far, for a checksum over it. O(1), no
allocation.

### `Builder.Bytes`

```
export Builder.Bytes(mut self, src: []u8): Bounds|OutOfMemory!void
```

- Errors: Bounds(offset: int, needed: int, remaining: int), OutOfMemory

Appends all of src. Bounds past the limit, OutOfMemory when the arena cannot
grow. Amortized O(src.Len()).

### `Builder.Done`

```
export Builder.Done(self): []u8
```

- Flows: The result borrows from self.

Ends the builder and returns everything written. The bytes live as long as
the arena. O(1), no allocation.

### `Builder.New`

```
export Builder.New(a: &Arena, order: Order, limit: int): Builder
```

- Flows: The result borrows from a.

Starts empty in `a`, in the selected byte order, for at most `limit` bytes. A
limit below zero counts as zero. It bounds what is written and not the spare
room of a growing list. O(1), allocates nothing until the first field.

### `Builder.Position`

```
export Builder.Position(&self): int
```

Returns the number of bytes written. O(1), no allocation.

### `Builder.PutF32`

```
export Builder.PutF32(mut self, x: f32): Bounds|OutOfMemory!void
```

- Errors: Bounds(offset: int, needed: int, remaining: int), OutOfMemory

Appends the bits of an f32, which keeps the sign of zero and every NaN.
Bounds past the limit, OutOfMemory when the arena cannot grow. Amortized
O(1).

### `Builder.PutF64`

```
export Builder.PutF64(mut self, x: f64): Bounds|OutOfMemory!void
```

- Errors: Bounds(offset: int, needed: int, remaining: int), OutOfMemory

Appends the bits of an f64, which keeps the sign of zero and every NaN.
Bounds past the limit, OutOfMemory when the arena cannot grow. Amortized
O(1).

### `Builder.PutI16`

```
export Builder.PutI16(mut self, x: i16): Bounds|OutOfMemory!void
```

- Errors: Bounds(offset: int, needed: int, remaining: int), OutOfMemory

Appends an i16. Bounds past the limit, OutOfMemory when the arena cannot
grow. Amortized O(1).

### `Builder.PutI32`

```
export Builder.PutI32(mut self, x: i32): Bounds|OutOfMemory!void
```

- Errors: Bounds(offset: int, needed: int, remaining: int), OutOfMemory

Appends an i32. Bounds past the limit, OutOfMemory when the arena cannot
grow. Amortized O(1).

### `Builder.PutI64`

```
export Builder.PutI64(mut self, x: i64): Bounds|OutOfMemory!void
```

- Errors: Bounds(offset: int, needed: int, remaining: int), OutOfMemory

Appends an i64. Bounds past the limit, OutOfMemory when the arena cannot
grow. Amortized O(1).

### `Builder.PutI8`

```
export Builder.PutI8(mut self, x: i8): Bounds|OutOfMemory!void
```

- Errors: Bounds(offset: int, needed: int, remaining: int), OutOfMemory

Appends an i8. Bounds past the limit, OutOfMemory when the arena cannot
grow. Amortized O(1).

### `Builder.PutU16`

```
export Builder.PutU16(mut self, x: u16): Bounds|OutOfMemory!void
```

- Errors: Bounds(offset: int, needed: int, remaining: int), OutOfMemory

Appends a u16. Bounds past the limit, OutOfMemory when the arena cannot
grow. Amortized O(1).

### `Builder.PutU32`

```
export Builder.PutU32(mut self, x: u32): Bounds|OutOfMemory!void
```

- Errors: Bounds(offset: int, needed: int, remaining: int), OutOfMemory

Appends a u32. Bounds past the limit, OutOfMemory when the arena cannot
grow. Amortized O(1).

### `Builder.PutU64`

```
export Builder.PutU64(mut self, x: u64): Bounds|OutOfMemory!void
```

- Errors: Bounds(offset: int, needed: int, remaining: int), OutOfMemory

Appends a u64. Bounds past the limit, OutOfMemory when the arena cannot
grow. Amortized O(1).

### `Builder.PutU8`

```
export Builder.PutU8(mut self, x: u8): Bounds|OutOfMemory!void
```

- Errors: Bounds(offset: int, needed: int, remaining: int), OutOfMemory

Appends a u8. Bounds past the limit, OutOfMemory when the arena cannot
grow. Amortized O(1).

### `Builder.Remaining`

```
export Builder.Remaining(&self): int
```

Returns the number of bytes left up to the limit. O(1), no allocation.

### `Builder.SizedU16`

```
export Builder.SizedU16(mut self, src: []u8): Bounds|OutOfMemory!void
```

- Errors: Bounds(offset: int, needed: int, remaining: int), OutOfMemory

Appends the length of src as a u16 and then src, or neither. Bounds past the
limit or when the length does not fit in a u16, OutOfMemory when the arena
cannot grow. Amortized O(src.Len()).

### `Builder.SizedU32`

```
export Builder.SizedU32(mut self, src: []u8): Bounds|OutOfMemory!void
```

- Errors: Bounds(offset: int, needed: int, remaining: int), OutOfMemory

Appends the length of src as a u32 and then src, or neither. Bounds past the
limit or when the length does not fit in a u32, OutOfMemory when the arena
cannot grow. Amortized O(src.Len()).

### `Builder.SizedU64`

```
export Builder.SizedU64(mut self, src: []u8): Bounds|OutOfMemory!void
```

- Errors: Bounds(offset: int, needed: int, remaining: int), OutOfMemory

Appends the length of src as a u64 and then src, or neither. Bounds past the
limit, OutOfMemory when the arena cannot grow. Amortized O(src.Len()).

### `Cursor`

```
export view struct Cursor
```

A cursor over borrowed input. Slices returned by Take stay valid across
subsequent reads for as long as their source is borrowed.

### `Cursor.I16`

```
export Cursor.I16(mut self): Bounds!i16
```

- Errors: Bounds(offset: int, needed: int, remaining: int)

Reads an i16 and advances. Bounds on short input. O(1), no allocation.

### `Cursor.I32`

```
export Cursor.I32(mut self): Bounds!i32
```

- Errors: Bounds(offset: int, needed: int, remaining: int)

Reads an i32 and advances. Bounds on short input. O(1), no allocation.

### `Cursor.I64`

```
export Cursor.I64(mut self): Bounds!i64
```

- Errors: Bounds(offset: int, needed: int, remaining: int)

Reads an i64 and advances. Bounds on short input. O(1), no allocation.

### `Cursor.New`

```
export Cursor.New(data: []u8, order: Order): Cursor from data
```

- Flows: The result borrows from data.

Starts at byte zero of data, in the selected byte order. O(1), no allocation.

### `Cursor.Position`

```
export Cursor.Position(&self): int
```

Returns the byte offset of the next field. O(1), no allocation.

### `Cursor.Remaining`

```
export Cursor.Remaining(&self): int
```

Returns the number of unread bytes. O(1), no allocation.

### `Cursor.Take`

```
export Cursor.Take(mut self, n: int): Bounds![]u8 from self.data
```

- Flows: The result borrows what self.data refers to; self is free after the call.
- Errors: Bounds(offset: int, needed: int, remaining: int)

Borrows the next n bytes and advances. Bounds if n is negative or exceeds
Remaining. O(1), no copying or allocation.

### `Cursor.U16`

```
export Cursor.U16(mut self): Bounds!u16
```

- Errors: Bounds(offset: int, needed: int, remaining: int)

Reads a u16 and advances. Bounds on short input. O(1), no allocation.

### `Cursor.U32`

```
export Cursor.U32(mut self): Bounds!u32
```

- Errors: Bounds(offset: int, needed: int, remaining: int)

Reads a u32 and advances. Bounds on short input. O(1), no allocation.

### `Cursor.U64`

```
export Cursor.U64(mut self): Bounds!u64
```

- Errors: Bounds(offset: int, needed: int, remaining: int)

Reads a u64 and advances. Bounds on short input. O(1), no allocation.

### `Little`

```
export const Little: Order
```

The least significant byte comes first.

### `Order`

```
export struct Order
```

Byte order for a sequence of integer fields. Choose Little or Big.

### `Order.I16`

```
export Order.I16(self, src: []u8, at: int): Bounds!i16
```

- Errors: Bounds(offset: int, needed: int, remaining: int)

Reads an i16 at byte offset `at`. Bounds if it does not fit. O(1), no allocation.

### `Order.I32`

```
export Order.I32(self, src: []u8, at: int): Bounds!i32
```

- Errors: Bounds(offset: int, needed: int, remaining: int)

Reads an i32 at byte offset `at`. Bounds if it does not fit. O(1), no allocation.

### `Order.I64`

```
export Order.I64(self, src: []u8, at: int): Bounds!i64
```

- Errors: Bounds(offset: int, needed: int, remaining: int)

Reads an i64 at byte offset `at`. Bounds if it does not fit. O(1), no allocation.

### `Order.PutI16`

```
export Order.PutI16(self, dst: mut []u8, at: int, x: i16): Bounds!void
```

- Errors: Bounds(offset: int, needed: int, remaining: int)

Stores an i16 at byte offset `at`. Bounds if it does not fit. O(1), no allocation.

### `Order.PutI32`

```
export Order.PutI32(self, dst: mut []u8, at: int, x: i32): Bounds!void
```

- Errors: Bounds(offset: int, needed: int, remaining: int)

Stores an i32 at byte offset `at`. Bounds if it does not fit. O(1), no allocation.

### `Order.PutI64`

```
export Order.PutI64(self, dst: mut []u8, at: int, x: i64): Bounds!void
```

- Errors: Bounds(offset: int, needed: int, remaining: int)

Stores an i64 at byte offset `at`. Bounds if it does not fit. O(1), no allocation.

### `Order.PutU16`

```
export Order.PutU16(self, dst: mut []u8, at: int, x: u16): Bounds!void
```

- Errors: Bounds(offset: int, needed: int, remaining: int)

Stores a u16 at byte offset `at`. Bounds if it does not fit. O(1), no allocation.

### `Order.PutU32`

```
export Order.PutU32(self, dst: mut []u8, at: int, x: u32): Bounds!void
```

- Errors: Bounds(offset: int, needed: int, remaining: int)

Stores a u32 at byte offset `at`. Bounds if it does not fit. O(1), no allocation.

### `Order.PutU64`

```
export Order.PutU64(self, dst: mut []u8, at: int, x: u64): Bounds!void
```

- Errors: Bounds(offset: int, needed: int, remaining: int)

Stores a u64 at byte offset `at`. Bounds if it does not fit. O(1), no allocation.

### `Order.U16`

```
export Order.U16(self, src: []u8, at: int): Bounds!u16
```

- Errors: Bounds(offset: int, needed: int, remaining: int)

Reads a u16 at byte offset `at`. Bounds if it does not fit. O(1), no allocation.

### `Order.U32`

```
export Order.U32(self, src: []u8, at: int): Bounds!u32
```

- Errors: Bounds(offset: int, needed: int, remaining: int)

Reads a u32 at byte offset `at`. Bounds if it does not fit. O(1), no allocation.

### `Order.U64`

```
export Order.U64(self, src: []u8, at: int): Bounds!u64
```

- Errors: Bounds(offset: int, needed: int, remaining: int)

Reads a u64 at byte offset `at`. Bounds if it does not fit. O(1), no allocation.

### `Writer`

```
export view struct Writer
```

A writer over caller-owned bytes. Each operation writes the entire field
or leaves the buffer and position unchanged.

### `Writer.Bytes`

```
export Writer.Bytes(mut self, src: []u8): Bounds!void
```

- Errors: Bounds(offset: int, needed: int, remaining: int)

Copies all of src and advances. Bounds if too little space remains.
O(src.Len()), no allocation.

### `Writer.New`

```
export Writer.New(data: mut []u8, order: Order): Writer from data
```

- Flows: The result borrows from data.

Starts at byte zero of data, in the selected byte order. O(1), no allocation.

### `Writer.Position`

```
export Writer.Position(&self): int
```

Returns the number of bytes written. O(1), no allocation.

### `Writer.PutI16`

```
export Writer.PutI16(mut self, x: i16): Bounds!void
```

- Errors: Bounds(offset: int, needed: int, remaining: int)

Writes an i16 and advances. Bounds on short output. O(1), no allocation.

### `Writer.PutI32`

```
export Writer.PutI32(mut self, x: i32): Bounds!void
```

- Errors: Bounds(offset: int, needed: int, remaining: int)

Writes an i32 and advances. Bounds on short output. O(1), no allocation.

### `Writer.PutI64`

```
export Writer.PutI64(mut self, x: i64): Bounds!void
```

- Errors: Bounds(offset: int, needed: int, remaining: int)

Writes an i64 and advances. Bounds on short output. O(1), no allocation.

### `Writer.PutU16`

```
export Writer.PutU16(mut self, x: u16): Bounds!void
```

- Errors: Bounds(offset: int, needed: int, remaining: int)

Writes a u16 and advances. Bounds on short output. O(1), no allocation.

### `Writer.PutU32`

```
export Writer.PutU32(mut self, x: u32): Bounds!void
```

- Errors: Bounds(offset: int, needed: int, remaining: int)

Writes a u32 and advances. Bounds on short output. O(1), no allocation.

### `Writer.PutU64`

```
export Writer.PutU64(mut self, x: u64): Bounds!void
```

- Errors: Bounds(offset: int, needed: int, remaining: int)

Writes a u64 and advances. Bounds on short output. O(1), no allocation.

### `Writer.Remaining`

```
export Writer.Remaining(&self): int
```

Returns the number of bytes left to write. O(1), no allocation.

<!-- api:end -->
