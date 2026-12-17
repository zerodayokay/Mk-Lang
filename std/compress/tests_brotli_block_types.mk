// Why: a category with one block type has no block-switch codes, so its one
// block must cover every command of the meta-block, however many there are;
// zero-length dictionary references let a short meta-block hold more than
// 2^24 commands.
//
// What: tests that decode a crafted meta-block of 2^24 + 1 commands with
// NBLTYPESI = NBLTYPESD = 1, and with NBLTYPESI = 2 and NBLTYPESD = 1, through
// Brotli and through BrotliDecoder fed in pieces.
//
// How: BrOneTypeSrc synthesizes the 23 MB stream on the fly (packed header
// bits, a body of zero bits that decodes to OmitLast7 dictionary references
// of no bytes, and one final reference that emits a 6-byte transformed word)
// and the tests compare the output with BrApplyTransform of the same word.

import std.core

// BrOneTypeCmds is the number of zero-output commands before the final one.
const BrOneTypeCmds = 16777216

// BrOneTypeCmdBits is the bit width of one command: every prefix code has a
// single symbol, insert and copy codes carry no extra bits, and the distance
// code carries 11 extra bits.
const BrOneTypeCmdBits = 11

struct BrBitBuf {
    buf: [32]u8
    pos: int
}

BrPutBits(w: mut BrBitBuf, v: int, n: int) {
    var i := 0
    for i < n {
        if ((v >> i) & 1) != 0 {
            k := w.pos >> 3
            w.buf[k] = w.buf[k] | Trunc[u8](1 << (w.pos & 7))
        }
        w.pos += 1
        i += 1
    }
}

// BrPutSimpleTree writes a simple prefix code with the one symbol sym over an
// alphabet of alpha_bits-bit symbols.
BrPutSimpleTree(w: mut BrBitBuf, sym: int, alpha_bits: int) {
    BrPutBits(w, 1, 2)
    BrPutBits(w, 0, 2)
    BrPutBits(w, sym, alpha_bits)
}

// BrOneTypeHeader writes the stream header and the meta-block header: WBITS
// 16, last meta-block, MLEN 6, one literal and one distance block type,
// iac_types insert-and-copy block types (1 or 2; with 2 the first block counts
// 16625 + 2^24 - 1 commands), NPOSTFIX 3 and NDIRECT 32, and single-symbol
// codes: literal 'Q', insert-and-copy 130 (insert 0, copy 4) and distance 216.
BrOneTypeHeader(w: mut BrBitBuf, iac_types: int) {
    BrPutBits(w, 0, 1)
    BrPutBits(w, 1, 1)
    BrPutBits(w, 0, 1)
    BrPutBits(w, 0, 2)
    BrPutBits(w, 5, 16)
    BrPutBits(w, 0, 1)
    if iac_types == 1 {
        BrPutBits(w, 0, 1)
    } else {
        BrPutBits(w, 1, 1)
        BrPutBits(w, 0, 3)
        BrPutSimpleTree(w, 0, 2)
        BrPutSimpleTree(w, 25, 5)
        BrPutBits(w, 0xFFFFFF, 24)
    }
    BrPutBits(w, 0, 1)
    BrPutBits(w, 19, 6)
    BrPutBits(w, 0, 2)
    BrPutBits(w, 0, 1)
    BrPutBits(w, 0, 1)
    BrPutSimpleTree(w, 0x51, 8)
    for _ in 0..iac_types {
        BrPutSimpleTree(w, 130, 10)
    }
    BrPutSimpleTree(w, 216, 9)
}

// BrOneTypeSrc yields the header bytes, then zero bytes, with one bit set at
// mark: bit 8 of the final command's distance extra bits, which turns its
// OmitLast7 reference (transform 48) into transform 50 of word 0.
struct BrOneTypeSrc {
    head: [32]u8
    head_len: int
    mark: int
    total: int
    off: int
}

BrOneTypeNew(iac_types: int): BrOneTypeSrc {
    var w := BrBitBuf(buf: [0; 32], pos: 0)
    BrOneTypeHeader(mut w, iac_types)
    mark := w.pos + BrOneTypeCmds * BrOneTypeCmdBits + 8
    bits := w.pos + (BrOneTypeCmds + 1) * BrOneTypeCmdBits
    return BrOneTypeSrc(
        head: w.buf,
        head_len: (w.pos + 7) >> 3,
        mark,
        total: (bits + 7) >> 3,
        off: 0,
    )
}

// BrOneTypeByte returns byte k of the stream.
BrOneTypeByte(s: &BrOneTypeSrc, k: int): u8 {
    var b: u8 = 0
    if k < s.head_len {
        b = s.head[k]
    }
    if k == s.mark >> 3 {
        b = b | Trunc[u8](1 << (s.mark & 7))
    }
    return b
}

BrOneTypeFill(s: mut BrOneTypeSrc, io: Io, dst: mut []u8): ReadError!int {
    _ = io
    if s.off >= s.total {
        return 0
    }
    var take := s.total - s.off
    if dst.Len() < take {
        take = dst.Len()
    }
    for i in 0..take {
        dst[i] = BrOneTypeByte(&s, s.off + i)
    }
    s.off += take
    return take
}

const BrOneTypePort = core.ReadPortMut[BrOneTypeSrc].New(BrOneTypeFill)

// BrOneTypeWant returns transform 50 of the first 4-byte dictionary word.
BrOneTypeWant(a: &Arena): []u8 from a {
    var buf: [40]u8 = [0; 40]
    n := BrApplyTransform(BrDictWord(4, 0), 50, mut buf)
    out := a.Slice[u8](n).Must()
    (mut out[..]).CopyFrom(buf[0..n])
    return out[..]
}

// BrOneTypeWhole materializes the stream and decodes it with Brotli.
BrOneTypeWhole(a: &Arena, iac_types: int): Error![]u8 from a {
    src := BrOneTypeNew(iac_types)
    data := try a.Slice[u8](src.total)
    for k in 0..src.total {
        data[k] = BrOneTypeByte(&src, k)
    }
    return try Brotli(a, data[..], 64)
}

// BrOneTypeStream decodes the stream with BrotliDecoder, reading it in
// in_step-byte pieces and writing out_step bytes at a time.
BrOneTypeStream(a: &Arena, io: Io, iac_types: int, in_step: int, out_step: int): Error![]u8 from a {
    var src := BrOneTypeNew(iac_types)
    var rbuf := try a.Slice[u8](in_step)
    var r := (&BrOneTypePort).Reader(io, mut src, mut rbuf[..])
    var dec := BrotliDecoder.New(a)
    var out := try a.Slice[u8](64)
    var n := 0
    var chunk := try a.Slice[u8](out_step)
    for {
        got := dec.Read(mut r, mut chunk[..]) else {
            if err := dec.Cause() {
                fail err
            }
            fail Truncated
        }
        if got == 0 {
            return out[0..n]
        }
        if n + got > out.Len() {
            fail TooLarge
        }
        (mut out[n..n + got]).CopyFrom(chunk[0..got])
        n += got
    }
}

test "Brotli: one insert-and-copy and one distance block type span 2^24 + 1 commands" (sys: &System) {
    a := sys.arena
    want := BrOneTypeWant(a)
    Assert(want.Len() == 6)
    Assert(BrEq(BrOneTypeWhole(a, 1).Must(), want))
    Assert(BrEq(BrOneTypeStream(a, sys.io, 1, 4096, 1).Must(), want))
}

test "Brotli: one distance block type spans 2^24 + 1 commands beside two insert-and-copy types" (sys: &System) {
    a := sys.arena
    want := BrOneTypeWant(a)
    Assert(BrEq(BrOneTypeWhole(a, 2).Must(), want))
    Assert(BrEq(BrOneTypeStream(a, sys.io, 2, 4096, 3).Must(), want))
}
