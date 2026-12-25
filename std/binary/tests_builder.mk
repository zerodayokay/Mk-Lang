// Why: a file cut short, or a length without its bytes, is found only by
// whoever reads it later.
// What: tests of Builder's fields in both orders, its limit, refused memory and
// length prefixes.
// How: bytes known by hand, the fixed Writer as a second author of the same
// fields, and the exact content after every failure.

import std.math
import std.mem
import std.simd

// Counts one failure after checking that it is the limit, with these fields.
Past(e: Bounds | OutOfMemory, at: int, size: int, left: int): int {
    match e {
        Bounds(offset, needed, remaining) {
            Assert(offset == at && needed == size && remaining == left)
        }
        OutOfMemory { Assert(false) }
    }
    return 1
}

Exhausted(e: Bounds | OutOfMemory): int {
    match e {
        Bounds(..) { Assert(false) }
        OutOfMemory {}
    }
    return 1
}

Every(b: mut Builder): Bounds|OutOfMemory!void {
    try {
        b.PutU8(0xFE)
        b.PutI8(-128)
        b.PutU16(0x0102)
        b.PutI16(-2)
        b.PutU32(0x0102_0304)
        b.PutI32(-2)
        b.PutU64(0x0102_0304_0506_0708)
        b.PutI64(-2)
        b.PutF32(-1.5)
        b.PutF64(-0.0)
        b.Bytes(b"end")
    }
}

const LittleFields: []u8 = b"\xFE\x80\x02\x01\xFE\xFF\x04\x03\x02\x01\xFE\xFF\xFF\xFF\x08\x07\x06\x05\x04\x03\x02\x01\xFE\xFF\xFF\xFF\xFF\xFF\xFF\xFF\0\0\xC0\xBF\0\0\0\0\0\0\0\x80end"
const BigFields: []u8 = b"\xFE\x80\x01\x02\xFF\xFE\x01\x02\x03\x04\xFF\xFF\xFF\xFE\x01\x02\x03\x04\x05\x06\x07\x08\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFE\xBF\xC0\0\0\x80\0\0\0\0\0\0\0end"

test "binary a builder writes every width in both orders" (sys: &System) {
    var little := Builder.New(sys.arena, Little, 45)
    var big := Builder.New(sys.arena, Big, 100)
    try Every(mut little)
    try Every(mut big)
    Assert(little.Position() == 45 && little.Remaining() == 0 && big.Remaining() == 55)
    Assert(simd.Equal(big.AsBytes(), BigFields))
    Assert(simd.Equal(little.Done(), LittleFields) && simd.Equal(big.Done(), BigFields))
}

test "binary a builder keeps the bits of every NaN" (sys: &System) {
    var b := Builder.New(sys.arena, Big, 12)
    try b.PutF32(f32.FromBits(0xFFC1_2345))
    try b.PutF64(f64.FromBits(0x7FF8_0000_0000_0001))
    Assert(simd.Equal(b.Done(), b"\xFF\xC1\x23\x45\x7F\xF8\0\0\0\0\0\x01"))
}

test "binary a builder agrees with a fixed writer over many growths" (sys: &System) {
    for order in [Little, Big] {
        var rng := math.Rng.New(5)
        var buf: [6000]u8 = [0; 6000]
        var w := Writer.New(mut buf[..], order)
        var b := Builder.New(sys.arena, order, 6000)
        for w.Remaining() >= 8 {
            x := rng.U64()
            rest := Cast[int](x % 9)
            match rng.Below(4) {
                0 {
                    try w.PutU16(Trunc[u16](x))
                    try b.PutU16(Trunc[u16](x))
                }
                1 {
                    try w.PutI32(Trunc[i32](x))
                    try b.PutI32(Trunc[i32](x))
                }
                2 {
                    try w.PutU64(x)
                    try b.PutU64(x)
                }
                _ {
                    try w.Bytes(BigFields[..rest])
                    try b.Bytes(BigFields[..rest])
                }
            }
            Assert(b.Position() == w.Position() && b.Remaining() == w.Remaining())
        }
        n := w.Position()
        Assert(simd.Equal(b.Done(), buf[..n]))
    }
}

test "binary a field past the limit changes nothing and takes no memory" (sys: &System) {
    c := mem.Counting.New(sys.heap.Alloc())
    var arena := try Arena.NewIn(c.Alloc())
    defer arena.Free()
    before := c.Bytes()
    // More than a new arena holds, so that taking room for it would show.
    long := (try sys.arena.Slice[u8](1 << 20))[..]
    var failed := 0
    var none_fit := Builder.New(&arena, Little, 1)
    none_fit.PutU64(1) else e { failed += Past(e, 0, 8, 1) }
    none_fit.Bytes(long) else e { failed += Past(e, 0, 1048576, 1) }
    none_fit.SizedU64(long) else e { failed += Past(e, 0, 1048584, 1) }
    var negative := Builder.New(&arena, Little, -5)
    negative.PutU8(1) else e { failed += Past(e, 0, 1, 0) }
    try negative.Bytes(b"")
    Assert(c.Bytes() == before && negative.Remaining() == 0 && negative.Done().Len() == 0)
    Assert(failed == 4)

    var b := Builder.New(&arena, Big, 9)
    try b.Bytes(b"abcdef")
    b.PutU32(1) else e { failed += Past(e, 6, 4, 3) }
    b.PutF64(1.0) else e { failed += Past(e, 6, 8, 3) }
    b.SizedU16(b"xy") else e { failed += Past(e, 6, 4, 3) }
    Assert(simd.Equal(b.AsBytes(), b"abcdef"))
    try b.SizedU16(b"x") // the exact rest
    b.PutI8(1) else e { failed += Past(e, 9, 1, 0) }
    Assert(failed == 8 && simd.Equal(b.Done(), b"abcdef\0\x01x"))
}

test "binary a refused allocation leaves the builder as it was" (sys: &System) {
    // The arena has room for a length but not for the bytes after it.
    var buf: [4096]u8 = [0; 4096]
    f := mem.Fixed.New(mut buf[..])
    var arena := try Arena.NewIn(f.Alloc())
    defer arena.Free()
    var b := Builder.New(&arena, Little, 1 << 40)
    big := (try sys.arena.Slice[u8](5000))[..]
    try b.Bytes(b"kept")
    var refused := 0
    b.Bytes(big) else e { refused += Exhausted(e) }
    b.SizedU32(big) else e { refused += Exhausted(e) }
    b.SizedU64(big) else e { refused += Exhausted(e) }
    Assert(refused == 3 && simd.Equal(b.AsBytes(), b"kept"))
    try b.PutU16(1)
    Assert(simd.Equal(b.Done(), b"kept\x01\0"))
}

test "binary a length and its bytes are written together or not at all" (sys: &System) {
    var b := Builder.New(sys.arena, Big, 1 << 20)
    try {
        b.SizedU16(b"ab")
        b.SizedU32("\u{E9}".AsBytes())
        b.SizedU64(b"")
    }
    Assert(simd.Equal(b.AsBytes(), b"\0\x02ab\0\0\0\x02\xC3\xA9\0\0\0\0\0\0\0\0"))
    at := b.Position()
    long := (try sys.arena.Slice[u8](65536))[..]
    var failed := 0
    b.SizedU16(long) else e { failed += Past(e, at, 65538, 65537) }
    Assert(failed == 1 && b.Position() == at)
    try b.SizedU16(long[1..])
    var c := Cursor.New(b.Done()[at..], Big)
    n := int(try c.U16())
    Assert(n == 65535 && (try c.Take(n)).Len() == n && c.Remaining() == 0)
}
