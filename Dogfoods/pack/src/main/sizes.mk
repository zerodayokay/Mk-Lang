// Why: a flush lets a reader start early but can change which codec fits a
// fixed record. A byte count is useful only for a stream we can read back.
//
// What: the sizes command compares zlib with two whole-file settings and
// one flushed stream each for Zstandard and Brotli.
//
// How: read one byte past the input limit, cap each streaming sink and
// compare decoded bytes with the input before printing the results.

import std.compress
import std.fs
import std.text

const MaxStream: int = 131072

enum Codec {
    Zlib
    Zstd
    Brotli
}

/// Measures a single bounded record. The cap applies only to streamed
/// output, so the whole-file numbers remain available for comparison.
Sizes(c: &Ctx, o: &SizesOptions): Error!void {
    if o.inputs.Len() != 1 {
        fail c.Usage("sizes", "give one file to compare")
    }
    cap := o.cap else { MaxStream }
    if cap < 0 || cap > MaxStream {
        fail c.Usage("sizes", "--cap takes 0 to 131072 bytes")
    }
    var scratch := try c.arena.Sub()
    defer scratch.Free()
    a := &scratch
    path := o.inputs[0]
    var f := fs.Open(c.io, path) else e fail c.Fail(path, e)
    onerr f.Abandon()
    buf := try a.Slice[u8](Trunc[int](WholeLimit) + 1)
    var bp: [1]u8 = [0; 1]
    var src := f.Reader(c.io, mut bp)
    n := src.ReadAll(buf) else e fail c.Fail(path, e)
    f.Close(c.io) else e fail c.Fail(path, e)
    if n == buf.Len() {
        fail c.Usage("sizes", "input exceeds 65536 bytes")
    }
    data := buf[..n]
    zlib := try CheckedSize(c, a, Codec.Zlib, data, try compress.Zlib(a, data))
    zstd := try CheckedSize(c, a, Codec.Zstd, data, try compress.ZstdCompress(a, data))
    zfast := try CheckedSize(c, a, Codec.Zstd, data, try compress.ZstdCompressLevel(a, data, 1))
    brotli := try CheckedSize(c, a, Codec.Brotli, data, try compress.BrotliCompress(a, data))
    bfast := try CheckedSize(c, a, Codec.Brotli, data, try compress.BrotliCompressLevel(a, data, 1))
    zflush := try StreamSize(c, a, Codec.Zstd, data, cap)
    bflush := try StreamSize(c, a, Codec.Brotli, data, cap)
    try c.sys.Print("input {n} bytes, zlib {zlib}, stream cap {cap}\n", (n, zlib, cap))
    try c.sys.Print("zstd default {zstd}, level 1 {zfast}, flushed ", (zstd, zfast))
    try ShowStream(c, zflush)
    try c.sys.Print("brotli default {brotli}, level 1 {bfast}, flushed ", (brotli, bfast))
    try ShowStream(c, bflush)
}

ShowStream(c: &Ctx, count: ?int): WriteError!void {
    if n := count {
        try c.sys.Print("{n}\n", (n))
    } else {
        try c.sys.Print("over\n")
    }
}

/// A successful write can still have dropped bytes at a capped sink.
/// Stop at the first flush that crossed the limit and discard the prefix.
StreamSize(c: &Ctx, a: &Arena, kind: Codec, data: []u8, cap: int): Error!?int {
    buf := try a.Slice[u8](cap)
    var sink := text.Capped.New(buf)
    var w := sink.Writer()
    mid := data.Len() / 2
    if kind == Codec.Zstd {
        var enc := try compress.ZstdEncoder.New(a, 3)
        onerr enc.Abandon()
        try enc.Write(mut w, data[..mid])
        try enc.Flush(mut w)
        if sink.Dropped() > 0 {
            enc.Abandon()
            return none
        }
        var tail := sink.Writer()
        try enc.Write(mut tail, data[mid..])
        try enc.Finish(mut tail)
    } else {
        var enc := try compress.BrotliEncoder.New(a, 4)
        onerr enc.Abandon()
        try enc.Write(mut w, data[..mid])
        try enc.Flush(mut w)
        if sink.Dropped() > 0 {
            enc.Abandon()
            return none
        }
        var tail := sink.Writer()
        try enc.Write(mut tail, data[mid..])
        try enc.Finish(mut tail)
    }
    if sink.Dropped() > 0 {
        return none
    }
    return some(try CheckedSize(c, a, kind, data, sink.Bytes()))
}

/// Read at most one byte more than the expected length. A short record,
/// an extra byte or a mismatch invalidates the measurement.
CheckedSize(c: &Ctx, a: &Arena, kind: Codec, data: []u8, frame: []u8): Error!int {
    decoded := try a.Slice[u8](data.Len() + 1)
    var bp: [1]u8 = [0; 1]
    var src := Reader.Of(frame)
    var n := 0
    match kind {
        .Zlib {
            var dec := compress.Inflater.NewZlib(a)
            var r := dec.Reader(mut src, mut bp)
            n = r.ReadAll(decoded) else fail c.Fail("zlib", ReadError)
            rest := dec.Unused() else fail InvalidFrame(c)
            var extra: [1]u8 = [0; 1]
            more := src.Read(mut extra) else fail c.Fail("zlib", ReadError)
            if rest.Len() != 0 || more != 0 {
                fail InvalidFrame(c)
            }
        }
        .Zstd {
            // Size the history from each small frame instead of
            // reserving the decoder's full window for every comparison.
            var dec := compress.ZstdDecoder.NewLazy(a, 0)
            var r := dec.ReaderLazy(mut src, mut bp)
            n = r.ReadAll(decoded) else fail c.Fail("zstd", ReadError)
        }
        .Brotli {
            out := compress.Brotli(a, frame, decoded.Len()) else e fail c.Fail("brotli", e)
            n = out.Len()
            (mut decoded[..n]).CopyFrom(out)
        }
    }
    if n != data.Len() {
        fail InvalidFrame(c)
    }
    for i in 0..n {
        if decoded[i] != data[i] {
            fail InvalidFrame(c)
        }
    }
    return frame.Len()
}

InvalidFrame(c: &Ctx): Failed {
    return Failed(code: c.Bad("sizes", "compressed data did not round trip"))
}
