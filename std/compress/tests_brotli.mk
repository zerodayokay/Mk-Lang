// Why: verify RFC 7932 Brotli decompression against specification invariants,
// crafted edge streams, google/brotli reference vectors, streaming boundaries,
// and fuzz inputs.
//
// What: unit and property tests for compress.Brotli, BrotliDecoder (New,
// NewWithLimit, Read, Reader, Cause), BrotliContent, and FuzzSys target.
//
// How: uses a 1-byte piece ReadPortMut to stress arbitrary chunked input and
// output boundaries and asserts exact byte equality or CRC-32 checksums.

import std.core
import std.hash
import std.testing

struct BrPieceSrc {
    data: []u8
    off: int
    step: int
}

BrPieceFill(s: mut BrPieceSrc, io: Io, dst: mut []u8): ReadError!int {
    _ = io
    if s.off >= s.data.Len() {
        return 0
    }
    rem := s.data.Len() - s.off
    var take := if s.step < rem { s.step } else { rem }
    if dst.Len() < take {
        take = dst.Len()
    }
    (mut dst[0..take]).CopyFrom(s.data[s.off..s.off + take])
    s.off += take
    return take
}

const BrPiecePort = core.ReadPortMut[BrPieceSrc].New(BrPieceFill)

BrStreamDecode(
    a: &Arena,
    io: Io,
    comp: []u8,
    in_step: int,
    rbuf_len: int,
    out_step: int,
): Error![]u8 from a {
    return try BrStreamDecodeLim(a, io, comp, in_step, rbuf_len, out_step, -1)
}

BrReaderDecode(a: &Arena, io: Io, comp: []u8, in_step: int, out_step: int): Error![]u8 from a {
    var src := BrPieceSrc(data: comp, off: 0, step: in_step)
    var inbuf := try a.Slice[u8](1)
    var r := (&BrPiecePort).Reader(io, mut src, mut inbuf[..])
    var fbuf := try a.Slice[u8](1)
    var dec := BrotliDecoder.New(a)
    var dr := dec.Reader(mut r, mut fbuf[..])
    var out := try a.Slice[u8](256)
    var n := 0
    var chunk := try a.Slice[u8](out_step)
    for {
        got := dr.Read(mut chunk[..]) else {
            if err := dec.Cause() {
                fail err
            }
            fail Truncated
        }
        if got == 0 {
            return out[0..n]
        }
        if n + got > out.Len() {
            var nc := out.Len() * 2
            for nc < n + got {
                nc = nc * 2
            }
            next := try a.Slice[u8](nc)
            (mut next[0..n]).CopyFrom(out[0..n])
            out = next
        }
        (mut out[n..n + got]).CopyFrom(chunk[0..got])
        n += got
    }
}

BrEq(got: []u8, want: []u8): bool {
    if got.Len() != want.Len() {
        return false
    }
    var i := 0
    for i < got.Len() {
        if got[i] != want[i] {
            return false
        }
        i += 1
    }
    return true
}

const BtEmptyW10: []u8 = b"\xa1\x01"
const BtEmptyW16: []u8 = b"\x06"
const BtEmptyW17: []u8 = b"\x81\x01"
const BtEmptyW22: []u8 = b"\x3b"
const BtEmptyW24: []u8 = b"\x3f"
const BtBadWbits: []u8 = b"\x91\x01"
const BtBadEmptyFill: []u8 = b"\x0e"
const BtSimpleUnsorted3: []u8 = b"\xa2\x00\x00\x00\xe4\x98\x58\x58\xc0\x10\x00\x3a"
const BtSimpleUnsorted3Exp: []u8 = b"ccabac"
const BtDictXforms: []u8 = b"\xa2\x09\x00\x86\x00\x00\x70\x00\x00\xa8\x81\x53\x86\xa6\x42\xab\x82\x16\x08\xdc\xc6\x10\x97\xcf\xbd\x7c\x9e\xeb\x69\xa6\x2d\x01\xbf\xc0\x64\x07\x3c\x97\x60\x57\x12\x4a\x82\x4f"
const BtDictXformsExp: []u8 = b"\x74\x69\x6d\x65\x44\x6f\x77\x6e\x20\xc2\xa0\x6c\x69\x66\x65\x57\x4f\x52\x4c\x44\x22\x69\x6e\x70\x75\x74\x20\x74\x79\x70\x65\x3d\x22\x74\x65\x78\x22\x69\x6e\x70\x75\x74\x20\x74\x79\x70\x65\x3d\x79\x70\x65\x3d\x79\x65\x3d\x79\x70\x65\x3d\x79\x65\x3d\x79\x70\x65\x3d\x79\x65\x3d\x79\x70\x65\x3d\x79\x65\x3d\x79\x70"
const BtDeep15: []u8 = b"\x42\x02\x00\x00\x50\x55\x44\x55\x55\x00\x00\x00\x00\x00\x48\x2c\x6a\x1e\x59\x3d\x7b\xff\x01\x51\x00\xd1\xee\x7d\xbf\xbf\x7f\xff\xfd\xef\xff\xfe\xdf\xff\xf7\xff\xfb\xff\xff\xff\xff\x7f\x00"
const BtDeep15Exp: []u8 = b"\x0a\x0b\x0c\x0d\x0e\x0f\x10\x11\x12\x13\x14\x15\x16\x17\x18\x19\x19\x18\x0a"
const BtBadMetaResv: []u8 = b"\x1c"
const BtBadMskipTop: []u8 = b"\x5c\x05\x00\x00"
const BtBadMnibTop: []u8 = b"\x14\x00\x00\x01"
const BtBadDistNonpos: []u8 = b"\x42\x01\x00\x04\x44\x50\x01\x02\x49\x19\x20\x03"

// google/brotli reference vectors.
const BgEmpty: []u8 = b"\x06"
const BgX: []u8 = b"\x0b\x00\x80\x58\x03"
const Bg64X: []u8 = b"\x1b\x3f\x00\x00\x24\xb0\xe2\x99\x80\x12"
const Bg10X10Y: []u8 = b"\x1b\x13\x00\x00\xa4\xb0\xb2\xea\x81\x47\x02\x8a"
const BgXyzzy: []u8 = b"\x0b\x02\x80\x58\x79\x7a\x7a\x79\x03"
const BgQuickfox: []u8 = b"\x0b\x15\x80The quick brown fox jumps over the lazy dog\x03"
const BgUkkonooa: []u8 = b"\x1b\x76\x00\x00\x14\x4a\xac\x9b\x7a\xbd\xe1\x97\x9d\x7f\x8e\xc2\x82\x36\x0e\x9c\xe0\x90\x03\xf7\x8b\x9e\x38\xe6\xb6\x00\xab\xc3\xca\xa0\xc2\xda\x66\x36\xdc\xcd\x80\x8d\x2e\x21\xd7\x6e\xe3\xea\x4c\xb8\xf0\xd2\xb8\xc7\xc2\x70\x4d\x3a\xf0\x69\x7e\xa1\xb8\x45\x73\xab\xc4\x57\x1e"
const BgZeros: []u8 = b"\x5b\xff\xff\x03\x60\x02\x20\x1e\x0b\x28\xf7\x7e\x00"
const BgBackward65536: []u8 = b"\x5b\xff\x00\x01\x40\x0a\x00\xab\x16\x7b\xac\x00\x48\x4e\x73\xed\x01\x92\x03"
const BgQuickfoxRep: []u8 = b"\x5b\xff\xaf\x02\xc0\x22\x79\x5c\xfb\x5a\x8c\x42\x3b\xf4\x25\x55\x19\x5a\x92\x99\xb1\x35\xc8\x19\x9e\x9e\x0a\x7b\x4b\x90\xb9\x3c\x98\xc8\x09\x40\xf3\xe6\xd9\x4d\xe4\x6d\x65\x1b\x27\x87\x13\x5f\xa6\xe9\x30\x96\x7b\x3c\x15\xd8\x53\x1c"
const BgMonkey: []u8 = b"\x1b\x4a\x03\x00\x8c\x94\x6e\xde\xb4\xd7\x96\xb1\x78\x86\xf2\x2d\xe1\x1a\xbc\x0b\x1c\xba\xa9\xc7\xf7\xcc\x6e\xb2\x42\x34\x51\x44\x8b\x4e\x13\x08\xa0\xcd\x6e\xe8\x2c\xa5\x53\xa1\x9c\x5d\x2c\x1d\x23\x1a\xd2\x56\xbe\xdb\xeb\x26\xba\x03\x65\x7c\x96\x6a\xa2\x76\xec\xef\x87\x47\x33\xd6\x27\x0e\x63\x95\xe2\x1d\x8d\x2c\xc5\xd1\x28\x9f\x60\x94\x6f\x02\x8b\xdd\xaa\x64\x94\x2c\x1e\x3b\x65\x7c\x07\x45\x5a\xb2\xe2\xfc\x49\x81\x2c\x9f\x40\xae\xef\x68\x81\xac\x16\x7a\x0f\xf5\x3b\x6d\x1c\xb9\x1e\x2d\x5f\xd5\xc8\xaf\x5e\x85\xaa\x05\xbe\x53\x75\xc2\xb0\x22\x8a\x15\xc6\xa3\xb1\xe6\x42\x14\xf4\x84\x54\x53\x19\x5f\xbe\xc3\xf2\x1d\xd1\xb7\xe5\xdd\xb6\xd9\x23\xc6\xf6\x9f\x9e\xf6\x4d\x65\x30\xfb\xc0\x71\x45\x04\xad\x03\xb5\xbe\xc9\xcb\xfd\xe2\x50\x5a\x46\x74\x04\x0d\xff\x20\x04\x77\xb2\x6d\x27\xbf\x47\xa9\x9d\x1b\x96\x2c\x62\x90\x23\x8b\xe0\xf8\x1d\xcf\xaf\x1d\x3d\xee\x8a\xc8\x75\x23\x66\xdd\xde\xd6\x6d\xe3\x2a\x82\x8a\x78\x8a\xdb\xe6\x20\x4c\xb7\x5c\x63\xba\x30\xe3\x3f\xb6\xee\x8c\x22\xa2\x2a\xb0\x22\x0a\x99\xff\x3d\x62\x51\xee\x08\xf6\x3d\x4a\xe4\xcc\xef\x22\x87\x11\xe2\x83\x28\xe4\xf5\x8f\x35\x19\x63\x5b\xe1\x5a\x92\x73\xdd\xa1\x50\x9d\x38\x5c\xeb\xb5\x03\x6a\x64\x90\x94\xc8\x8d\xfb\x2f\x8a\x86\x22\xcc\x1d\x87\xe0\x48\x0a\x96\x77\x90\x39\xc6\x23\x23\x48\xfb\x11\x47\x56\xca\x20\xe3\x42\x81\xf7\x77\x32\xc1\xa5\x5c\x40\x21\x65\x17\x40\x29\x17\x17\x6c\x56\x32\x98\x38\x06\xdc\x99\x4d\x33\x29\xbb\x02\xdf\x4c\x26\x93\x6c\x17\x82\x86\x20\xd7\x03\x79\x7d\x9a\x00\xd7\x87\x00\xe7\x0b\x66\xe3\x4c\x66\x71\x67\x08\x32\xf9\x08\x3e\x81\x33\xcd\x17\x72\x31\xf0\xb8\x94\x52\x4b\x90\x31\x8e\x68\xc1\xef\x90\xc9\xe5\xf2\x61\x09\x72\x25\xad\xec\xc5\x62\xc0\x0b\x12\x05\xf7\x91\x75\x0d\xee\x61\x2e\x2e\x19\x09\xc2\x03"
const BtBlocksHead: []u8 = b"\x21\xec\x0f\x04"
const BtBlocksTail: []u8 = b"\xe1\x00\x30\x1a\xd1\x04\x20\x2a\x03\x10\x51\x00\x00\x3c\x56\xd6\x0f\xd8\xdf\x1f\x4a\x78\x85\xa5\x15\x59\x41\x48\x8c\x12\x5f\x7c\xf3\x20\xd2\x30\x0f"

test "Brotli: RFC 7932 table CRC-32 invariants and UTF-8 Ferment" {
    Assert(hash.Crc32(&BrLut0) == 0x8e91efb7)
    Assert(hash.Crc32(&BrLut1) == 0xd01a32f4)
    Assert(hash.Crc32(&BrLut2) == 0x0dd7a0d6)
    var total := 0
    for l in 4..25 {
        total += l * (1 << int(BrNdBits[l]))
    }
    Assert(total == 122784)

    // 2-byte UTF-8 FermentFirst (tid=9) and 3-byte UTF-8 FermentFirst (tid=9).
    var buf: [40]u8 = [0; 40]
    n2 := BrApplyTransform(BrDictWord(4, 939), 9, mut buf)
    Assert(BrEq(buf[0..n2], b"\xd0\x97\xd0\xb0"))
    n3 := BrApplyTransform(BrDictWord(4, 527), 9, mut buf)
    Assert(BrEq(buf[0..n3], b"\xe2\x80\x9cs"))
    // OmitFirst / OmitLast >= word_len yields only affixes (tid=48 is OmitLast7, "".pfx, "".sfx).
    n0 := BrApplyTransform(b"time", 48, mut buf)
    Assert(n0 == 0)
}

test "Brotli: empty WBITS, metadata, prefix trees, transforms and 70K trivial" (sys: &System) {
    a := sys.arena
    for wb in [BtEmptyW10, BtEmptyW16, BtEmptyW17, BtEmptyW22, BtEmptyW24] {
        Assert(Brotli(a, wb, 0).Must().Len() == 0)
    }
    Assert(BrEq(Brotli(a, BtSimpleUnsorted3, 64).Must(), BtSimpleUnsorted3Exp))
    Assert(BrEq(Brotli(a, BtDictXforms, 1024).Must(), BtDictXformsExp))
    Assert(BrEq(Brotli(a, BtDeep15, 1024).Must(), BtDeep15Exp))

    // Construct meta_and_uncomp (MSKIPBYTES=1, MSKIPBYTES=2, uncompressed, last empty).
    meta := a.Slice[u8](285).Must()
    (mut meta[0..11]).CopyFrom(b"\x21\x8b\x00META!&\x40\x00")
    for k in 11..268 {
        meta[k] = 0xaa
    }
    (mut meta[268..285]).CopyFrom(b"\x60\x00\x08hello brotli!\x03")
    Assert(BrEq(Brotli(a, meta[..], 64).Must(), b"hello brotli!"))

    // Construct blocks_cmap_imtf_wrap (NBLTYPESL=3, NBLTYPESI=2, NBLTYPESD=2, RLE+IMTF, WBITS=10 wrap).
    bwrap := a.Slice[u8](4 + 1020 + BtBlocksTail.Len()).Must()
    (mut bwrap[0..4]).CopyFrom(BtBlocksHead)
    for k in 0..1020 {
        bwrap[4 + k] = Trunc[u8](k * 37 + 13)
    }
    (mut bwrap[1024..bwrap.Len()]).CopyFrom(BtBlocksTail)
    bwout := Brotli(a, bwrap[..], 2048).Must()
    Assert(bwout.Len() == 1035 && hash.Crc32(bwout) == 0x690e9827)

    // Construct RFC 7932 Section 11.1 trivial stream over 70,000 bytes (MNIBBLES=5 + multi-block).
    n := 70000
    plain := a.Slice[u8](n).Must()
    for i in 0..n {
        plain[i] = Trunc[u8](i * 17 + (i >> 8))
    }
    comp := a.Slice[u8](n + 16).Must()
    var ci := 0
    comp[ci] = 12
    ci += 1
    var pos := 0
    for pos + 65535 < n {
        comp[ci] = 248
        comp[ci + 1] = 255
        comp[ci + 2] = 15
        ci += 3
        (mut comp[ci..ci + 65536]).CopyFrom(plain[pos..pos + 65536])
        ci += 65536
        pos += 65536
    }
    if pos < n {
        rem := n - pos - 1
        comp[ci] = Trunc[u8]((rem & 31) << 3)
        comp[ci + 1] = Trunc[u8](rem >> 5)
        comp[ci + 2] = Trunc[u8](8 + (rem >> 13))
        ci += 3
        (mut comp[ci..ci + rem + 1]).CopyFrom(plain[pos..n])
        ci += rem + 1
    }
    comp[ci] = 3
    ci += 1
    got := Brotli(a, comp[0..ci], n).Must()
    Assert(BrEq(got, plain[..]))
}

test "Brotli: google/brotli reference vectors match exact lengths and CRC-32" (sys: &System) {
    a := sys.arena
    Assert(Brotli(a, BgEmpty, 0).Must().Len() == 0)
    Assert(BrEq(Brotli(a, BgX, 16).Must(), b"X"))
    g64 := Brotli(a, Bg64X, 128).Must()
    Assert(g64.Len() == 64 && hash.Crc32(g64) == 0xf22aab7b)
    Assert(BrEq(Brotli(a, Bg10X10Y, 64).Must(), b"XXXXXXXXXXYYYYYYYYYY"))
    Assert(BrEq(Brotli(a, BgXyzzy, 64).Must(), b"Xyzzy"))
    Assert(BrEq(Brotli(a, BgQuickfox, 128).Must(), b"The quick brown fox jumps over the lazy dog"))

    uk := Brotli(a, BgUkkonooa, 256).Must()
    Assert(uk.Len() == 119 && hash.Crc32(uk) == 0x4447121f)

    mk_out := Brotli(a, BgMonkey, 1024).Must()
    Assert(mk_out.Len() == 843 && hash.Crc32(mk_out) == 0x299d10ec)

    z := Brotli(a, BgZeros, 262144).Must()
    Assert(z.Len() == 262144 && hash.Crc32(z) == 0xe20eea22)

    bw := Brotli(a, BgBackward65536, 65792).Must()
    Assert(bw.Len() == 65792 && hash.Crc32(bw) == 0xdc79acdc)

    qr := Brotli(a, BgQuickfoxRep, 176128).Must()
    Assert(qr.Len() == 176128 && hash.Crc32(qr) == 0x9ab18ce5)
}

test "BrotliDecoder: 1-byte streaming input and 1-byte output plus BrotliContent" (sys: &System) {
    a := sys.arena
    for pair in [
        (c: BtDictXforms, want: BtDictXformsExp),
        (c: BtDeep15, want: BtDeep15Exp),
        (c: BtSimpleUnsorted3, want: BtSimpleUnsorted3Exp),
    ] {
        Assert(BrEq(BrStreamDecode(a, sys.io, pair.c, 1, 1, 1).Must(), pair.want))
        Assert(BrEq(BrReaderDecode(a, sys.io, pair.c, 1, 3).Must(), pair.want))
    }
    uk := BrStreamDecode(a, sys.io, BgUkkonooa, 1, 1, 5).Must()
    Assert(uk.Len() == 119 && hash.Crc32(uk) == 0x4447121f)

    // Verify BrotliContent metadata and wrap Reader.
    Assert(BrotliContent.name == "br")
    var src := BrPieceSrc(data: BtDictXforms, off: 0, step: 2)
    var inbuf: [4]u8 = [0; 4]
    var r := (&BrPiecePort).Reader(sys.io, mut src, mut inbuf)
    var wrap_buf: [1]u8 = [0]
    wrap := BrotliContent.wrap
    var cr := wrap(a, mut r, mut wrap_buf).Must()
    var got_buf := a.Slice[u8](1024).Must()
    got_n := cr.ReadAll(mut got_buf[..]).Must()
    Assert(BrEq(got_buf[0..got_n], BtDictXformsExp))
}

BrErrKind(e: Error | ReadError): int {
    match e {
        Corrupt { return 1 }
        Truncated { return 2 }
        TooLarge { return 3 }
        OutOfMemory { return 4 }
        _ { return 0 }
    }
}

test "Brotli: limits, window_limit, truncations and corrupt errors" (sys: &System) {
    a := sys.arena
    // Limit boundaries
    Assert(BrEq(Brotli(a, BtSimpleUnsorted3, 6).Must(), BtSimpleUnsorted3Exp))
    var k5 := 0
    _ = Brotli(a, BtSimpleUnsorted3, 5) else e {
        k5 = BrErrKind(e)
    }
    Assert(k5 == 3)
    var kn := 0
    _ = Brotli(a, BgX, -1) else e {
        kn = BrErrKind(e)
    }
    Assert(kn == 3)

    // Window limit
    var d_ok := BrotliDecoder.NewWithLimit(a, 1008)
    var r1 := Reader.Of(BtEmptyW10)
    var out1: [4]u8 = [0; 4]
    Assert(d_ok.Read(mut r1, mut out1).Must() == 0)

    var d_lim := BrotliDecoder.NewWithLimit(a, 1008)
    var r2 := Reader.Of(BtEmptyW16)
    var kl := 0
    _ = d_lim.Read(mut r2, mut out1) else e {
        kl = BrErrKind(e)
    }
    Assert(kl == 3)
    if c := d_lim.Cause() {
        Assert(BrErrKind(c) == 3)
    } else {
        Assert(false)
    }

    // Corrupt vectors
    for bad in [
        BtBadWbits,
        BtBadEmptyFill,
        BtBadMetaResv,
        BtBadMskipTop,
        BtBadMnibTop,
        BtBadDistNonpos,
    ] {
        var kc := 0
        _ = Brotli(a, bad, 4096) else e {
            kc = BrErrKind(e)
        }
        Assert(kc == 1)
    }

    // Fuzz regression: stream fails TooLarge at lim_out before hitting later Corrupt
    fuzz_rej := b"\x5b\xff\x00\x01\x40\x0a\x00\xab\x16\x7b\xac\x00\x48\x4e\xdf\xed\x01\x92\x03"
    var kf1 := 0
    _ = Brotli(a, fuzz_rej, 65536) else e {
        kf1 = BrErrKind(e)
    }
    Assert(kf1 == 3)
    var kf2 := 0
    _ = BrStreamDecodeLim(a, sys.io, fuzz_rej, 1, 1, 1, 65536) else e {
        kf2 = BrErrKind(e)
    }
    Assert(kf2 == 3)

    // Truncated at empty input and every proper prefix of compressed streams
    var ke := 0
    _ = Brotli(a, b"", 4096) else e {
        ke = BrErrKind(e)
    }
    Assert(ke == 2)
    for k in 0..BtDictXforms.Len() {
        var kt := 0
        _ = Brotli(a, BtDictXforms[0..k], 4096) else e {
            kt = BrErrKind(e)
        }
        Assert(kt == 2)
    }
}

BrStreamDecodeLim(
    a: &Arena,
    io: Io,
    comp: []u8,
    in_step: int,
    rbuf_len: int,
    out_step: int,
    max_out: int,
): Error![]u8 from a {
    var src := BrPieceSrc(data: comp, off: 0, step: in_step)
    var rbuf := try a.Slice[u8](if rbuf_len > 0 { rbuf_len } else { 1 })
    var r := (&BrPiecePort).Reader(io, mut src, mut rbuf[..])
    var dec := BrotliDecoder.New(a)
    if err := dec.Cause() {
        fail err
    }
    var out := try a.Slice[u8](256)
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
        if max_out >= 0 && n + got > max_out {
            fail TooLarge
        }
        if n + got > out.Len() {
            var nc := out.Len() * 2
            for nc < n + got {
                nc = nc * 2
            }
            next := try a.Slice[u8](nc)
            (mut next[0..n]).CopyFrom(out[0..n])
            out = next
        }
        (mut out[n..n + got]).CopyFrom(chunk[0..got])
        n += got
    }
}

FuzzBrotliTarget(sys: &System, data: []u8) {
    a := sys.arena
    lim_out := 8192
    var ok1 := true
    var err1 := 0
    b1 := Brotli(a, data, lim_out) else e {
        ok1 = false
        err1 = BrErrKind(e)
        b""
    }
    var ok2 := true
    var err2 := 0
    b2 := BrStreamDecodeLim(a, sys.io, data, 1, 1, 1, lim_out) else e {
        ok2 = false
        err2 = BrErrKind(e)
        b""
    }
    if ok1 && ok2 {
        Assert(BrEq(b1, b2))
    } else if !ok1 && !ok2 {
        Assert(err1 == err2)
    } else {
        Assert(false)
    }
}

test "Brotli: Fuzz target" (sys: &System) {
    testing.FuzzSys(sys, FuzzBrotliTarget)
}
