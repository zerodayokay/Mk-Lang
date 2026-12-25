// Why: the zlib format (RFC 1950) wraps DEFLATE for HTTP's deflate coding
// and many file formats, and its Adler-32 must be fast on large inputs.
//
// What: compress.Adler32, Adler32State (its streaming form), compress.Zlib
// and compress.Unzlib: a 2-byte header, a raw DEFLATE stream and the
// Adler-32 of the data, big-endian.
//
// How: AdlerVec sums 32-byte blocks in SIMD lanes and reduces modulo
// AdlerMod only every AdlerVecBlocks blocks (the bound below shows no lane
// wraps before that); AdlerUpdate takes the last 0 to 31 bytes eight at a
// time, by one multiply of each word's 16-bit lanes.

import std.simd.kernel

// AdlerUpdate delegates to std.simd.kernel.Adler32Update (AVX-512BW / AVX2 /
// baseline SIMD + 8-byte SWAR tail).
AdlerUpdate(s: u32, data: []u8): u32 {
    return kernel.Adler32Update(s, data)
}

/// The Adler-32 checksum of data, the checksum of the zlib format (RFC
/// 1950); 1 for no data. O(n); allocates nothing.
export Adler32(data: []u8): u32 {
    return AdlerUpdate(1, data)
}

/// An Adler-32 in progress over the bytes so far, which streams Adler32 as
/// hash.Crc32State streams hash.Crc32. It holds the checksum xor 1, so its
/// zero value is the state of the empty input, whose checksum is 1: a
/// zero-filled Adler32State is a fresh one, and the type is zero-valid.
export struct Adler32State {
    x: u32
}

/// The state of the empty input. O(1); allocates nothing.
export Adler32State.New(): Adler32State {
    return Adler32State(x: 0)
}

/// Absorbs data. Feeding the input in any split gives the Adler32 of the
/// whole. O(data.Len()); allocates nothing and copies nothing.
export Adler32State.Bytes(mut self, data: []u8) {
    self.x = AdlerUpdate(self.x ^ 1, data) ^ 1
}

/// The Adler-32 of everything absorbed. It takes the state by value, so
/// the state can keep absorbing. O(1); allocates nothing.
export Adler32State.Sum(self): u32 {
    return self.x ^ 1
}

// PutBe32 stores x at out[i..i + 4], big-endian (RFC 1950's byte order).
PutBe32(out: mut []u8, i: int, x: u32) {
    out[i] = Trunc[u8](x >> 24)
    out[i + 1] = Trunc[u8](x >> 16)
    out[i + 2] = Trunc[u8](x >> 8)
    out[i + 3] = Trunc[u8](x)
}

// Be32 is the 4 bytes of b at i as a big-endian word.
Be32(b: []u8, i: int): u32 {
    w := b[i..b.Len()][0..4]
    return (u32(w[0]) << 24) | (u32(w[1]) << 16) | (u32(w[2]) << 8) | u32(w[3])
}

// ZlibFlg is the FLG byte after CMF 0x78 (deflate, a 32 KiB window): FLEVEL
// 0 (fastest) for stored output and 2 (default) for the one compressing
// level, as Go's compress/zlib writes them, and FCHECK making the pair a
// multiple of 31 (RFC 1950 section 2.2).
ZlibFlg(level: int): u8 {
    return if level == 0 { 0x01 } else { 0x9C }
}

// ZlibCmfBad is whether CMF names no stream this decoder reads: a method
// other than 8 (deflate), or a window above 32 KiB (CINFO above 7).
ZlibCmfBad(cmf: u8): bool {
    return cmf & 0x0F != 8 || cmf >> 4 > 7
}

// ZlibFlgBad is whether FLG is wrong after cmf: the pair not a multiple of
// 31, or FDICT set (no preset dictionary is supported, as in Go's reader
// without one).
ZlibFlgBad(cmf: u8, flg: u8): bool {
    return ((int(cmf) << 8) | int(flg)) % 31 != 0 || flg & 0x20 != 0
}

// ZlibHeader checks the zlib header at data[0..2] and returns the offset
// of its deflate stream.
ZlibHeader(data: []u8): Error!int {
    n := data.Len()
    if n < 1 { fail Truncated }
    if ZlibCmfBad(data[0]) { fail Corrupt(offset: 0) }
    if n < 2 { fail Truncated }
    if ZlibFlgBad(data[0], data[1]) { fail Corrupt(offset: 1) }
    return 2
}

/// Compresses data as one zlib stream (RFC 1950): the header 0x78 0x9C,
/// Deflate's stream, then the Adler-32 of data.
///
/// Fails only with OutOfMemory. O(n); allocates Deflate's bound plus 6
/// bytes in a for the output, and 448 KiB of scratch in a sub-arena of a,
/// freed before it returns.
export Zlib(a: &Arena, data: []u8): OutOfMemory![]u8 from a {
    out := try a.Slice[u8](DeflateBound(data.Len()) + 6)
    out[0] = 0x78
    out[1] = ZlibFlg(6)
    q := try DeflateInto(a, data, out, 2)
    PutBe32(out, q, Adler32(data))
    return out[0..q + 4]
}

/// Decodes a zlib stream (RFC 1950) into at most limit bytes. All of data
/// is the one stream; a negative limit acts as 0.
///
/// Fails with Truncated when data ends inside the stream, and TooLarge
/// when the output would pass limit. Fails with Corrupt at a bad header
/// byte (a method other than deflate, a window over 32 KiB, a bad check,
/// a preset dictionary), at the first bad element of the deflate stream,
/// at an Adler-32 that differs from the output's, and at a byte after the
/// stream. O(data + output); allocates the output in a as Inflate does.
export Unzlib(a: &Arena, data: []u8, limit: int): Error![]u8 from a {
    lim := Lim(limit)
    n := data.Len()
    q := try ZlibHeader(data)
    buf := try a.Slice[u8](FirstCap(n, lim))
    var d := NewDec(q, 0)
    out := try Drive(a, mut d, data, buf, lim)
    end := StreamEnd(&d.c)
    if n - end < 4 { fail Truncated }
    op := d.c.op
    if Be32(data, end) != Adler32(out[0..op]) { fail Corrupt(offset: end) }
    if end + 4 != n { fail Corrupt(offset: end + 4) }
    return out[0..op]
}
