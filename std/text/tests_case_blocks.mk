// Why: str.ToLower, str.ToUpper and FoldCase hand ASCII runs to
// std.simd.AsciiCasePrefix, whose vector forms work in blocks of 16, 32 or
// 64 bytes, by CPU, and may end on one block overlapping the last bytes; a
// scalar that is not ASCII must end the run wherever it falls against those
// blocks, or the result holds bytes no mapping wrote.
// What: a test that maps a scalar of one to four bytes at every offset of
// texts one byte either side of 1, 2, 3 and 4 blocks of each width long, in
// each mode; and one that maps 32 ASCII bytes, U+00C9 and 60 more, whose
// last block at 16 and 32 lanes is ASCII while one before it is not, and
// checks every output byte in each mode.
// How: each mapping lands on arena bytes TcFzStale filled with 0xFF, which
// no mapping writes, and TcFzSame (tests_fuzz_textcase.mk) requires
// well-formed UTF-8 equal to the scalars mapped one at a time. Helper names
// start with TcBk, because every file of std.text is one module.

// TcBkScalars are a cased scalar of each UTF-8 length; U+023A lowercases
// to three bytes.
const TcBkScalars = ["Q", "\u{C0}", "\u{2C7E}", "\u{23A}", "\u{1E900}"]

test "case blocks: a scalar of 1 to 4 bytes at every offset of texts about 1 to 4 vector blocks long maps as its scalars do, in each mode" (sys: &System) {
    var a := try Arena.New(sys.heap)
    defer a.Free()
    var buf: [264]u8 = [0; 264]
    text := "The Quick Brown Fox Jumps Over The Lazy Dog, 0123456789 @[`{~ "
    lens := [
        15,
        16,
        17,
        31,
        32,
        33,
        47,
        48,
        49,
        63,
        64,
        65,
        95,
        96,
        97,
        127,
        128,
        129,
        191,
        192,
        193,
        255,
        256,
        257,
    ]
    for n in lens {
        for sc in TcBkScalars {
            sb := sc.AsBytes()
            ascii := n - sb.Len()
            for p in 0..ascii + 1 {
                for k in 0..ascii {
                    at := if k < p { k } else { k + sb.Len() }
                    buf[at] = text.Byte(k % text.Len())
                }
                for k in 0..sb.Len() {
                    buf[p + k] = sb[k]
                }
                t := str.From(buf[0..n]) else { Panic("encode") }
                for mode in 0..3 {
                    TcFzStale(mut a)
                    TcFzSame(&a, t, mode)
                    a.Reset()
                }
            }
        }
    }
}

test "case blocks: 32 ASCII bytes, U+00C9, 60 more map into stale arena bytes, each byte as its mode maps it" (sys: &System) {
    var a := try Arena.New(sys.heap)
    defer a.Free()
    var buf: [94]u8 = [0x62; 94]
    for k in 0..32 {
        buf[k] = 0x41
    }
    buf[32] = 0xC3
    buf[33] = 0x89
    s := str.From(&buf) else { Panic("encode") }
    // Mode 1 is ToUpper; ToLower and FoldCase both give the lowercase text.
    for mode in 0..3 {
        up := mode == 1
        TcFzStale(mut a)
        ob := TcFzMap(&a, s, mode).AsBytes()
        Assert(ob.Len() == 94 && TcFzValid(ob).ok)
        for k in 0..94 {
            want: u8 = if k == 32 {
                0xC3
            } else if k == 33 {
                if up { 0x89 } else { 0xA9 }
            } else if k < 32 {
                if up { 0x41 } else { 0x61 }
            } else {
                if up { 0x42 } else { 0x62 }
            }
            Assert(ob[k] == want)
        }
        a.Reset()
    }
}
