// Why: str.ToLower, str.ToUpper and FoldCase copy ASCII runs a vector at a
// time and map other scalars by table, growing their output when a mapping
// lengthens a scalar; each scalar must map the same whatever path and
// position meet it, for any bytes str.From accepts.
// What: TcFzScalar, TcFzMap, TcFzValid, TcFzSame, TcFzCheckIn (the check
// over byte strings, valid UTF-8 or not) and TcFzStale; a test block that
// runs the check on a cased scalar at every offset of ASCII text up to 200
// bytes long, and one that maps a cased scalar between ASCII runs into arena
// memory filled with 0xFF, so every output byte the mapping leaves unwritten
// shows.
// How: str.From's verdict must equal a scalar-at-a-time decoder's of its
// own; for accepted text each mapping must be well-formed UTF-8 and the
// concatenation of each scalar mapped alone, and ToLower and ToUpper must
// keep the scalar count and map their result to itself. std.text is formed
// on x86_64-freestanding, where std.testing is not, so the fuzz target
// fuzz_textcase_bytes, the same check over the inputs in
// std/testdata/fuzz/fuzz_textcase_bytes, is std.testing's
// (std/testing/tests_fuzz_textcase.mk). The exhaustive check against the
// UCD is std/textcase_oracle_test.go.

// TcFzScalar decodes the UTF-8 scalar at b[i..]: its value and length, or
// length 0 when the bytes there are no well-formed scalar (a stray
// continuation, an overlong form, a surrogate, past U+10FFFF, truncated).
TcFzScalar(b: []u8, i: int): (v: u32, n: int) {
    c := u32(b[i])
    if c < 0x80 {
        return (v: c, n: 1)
    }
    var need := 0
    var v: u32 = 0
    var least: u32 = 0
    if c >= 0xC2 && c <= 0xDF {
        need = 1
        v = c & 0x1F
        least = 0x80
    } else if c >= 0xE0 && c <= 0xEF {
        need = 2
        v = c & 0x0F
        least = 0x800
    } else if c >= 0xF0 && c <= 0xF4 {
        need = 3
        v = c & 0x07
        least = 0x10000
    } else {
        return (v: 0, n: 0)
    }
    if i + need >= b.Len() {
        return (v: 0, n: 0)
    }
    for k in 1..need + 1 {
        d := u32(b[i + k])
        if (d & 0xC0) != 0x80 {
            return (v: 0, n: 0)
        }
        v = (v << 6) | (d & 0x3F)
    }
    if v < least || v > 0x10FFFF || (v >= 0xD800 && v <= 0xDFFF) {
        return (v: 0, n: 0)
    }
    return (v, n: need + 1)
}

// TcFzMap maps s in a: mode 0 is ToLower, 1 ToUpper, 2 FoldCase.
TcFzMap(a: &Arena, s: str, mode: int): str from a {
    if mode == 0 {
        return s.ToLower(a) else { Panic("out of memory") }
    }
    if mode == 1 {
        return s.ToUpper(a) else { Panic("out of memory") }
    }
    return FoldCase(a, s) else { Panic("out of memory") }
}

// TcFzValid reports whether b is well-formed UTF-8 by TcFzScalar, and
// counts its scalars.
TcFzValid(b: []u8): (ok: bool, scalars: int) {
    var i := 0
    var k := 0
    for i < b.Len() {
        d := TcFzScalar(b, i)
        if d.n == 0 {
            return (ok: false, scalars: k)
        }
        i += d.n
        k += 1
    }
    return (ok: true, scalars: k)
}

// TcFzSame maps s whole by mode and checks the result: well-formed UTF-8,
// the concatenation of each scalar of s mapped alone, and for ToLower and
// ToUpper one scalar out per scalar in and a fixed point of a second
// mapping.
TcFzSame(a: &Arena, s: str, mode: int) {
    out := TcFzMap(a, s, mode)
    b := s.AsBytes()
    vo := TcFzValid(out.AsBytes())
    Assert(vo.ok)
    var i := 0
    var j := 0
    for i < b.Len() {
        d := TcFzScalar(b, i)
        Assert(d.n > 0)
        m := TcFzMap(a, s[i..i + d.n], mode)
        Assert(j + m.Len() <= out.Len())
        Assert(out[j..j + m.Len()] == m)
        i += d.n
        j += m.Len()
    }
    Assert(j == out.Len())
    if mode < 2 {
        Assert(vo.scalars == TcFzValid(b).scalars)
        Assert(TcFzMap(a, out, mode) == out)
    }
}

// TcFzCheckIn checks data's verdict from str.From and, when accepted, its
// mappings in each mode, in a.
TcFzCheckIn(a: &Arena, data: []u8) {
    valid := TcFzValid(data).ok
    s := str.From(data) else {
        Assert(!valid)
        return
    }
    Assert(valid)
    for mode in 0..3 {
        TcFzSame(a, s, mode)
    }
}

// TcFzScalars are a scalar of each encoded length whose mapping changes:
// one that keeps its length, one that shrinks, one that grows, one of four
// bytes.
const TcFzScalars = ["\u{C0}", "\u{2C7E}", "\u{23A}", "\u{1E900}"]

test "a cased scalar at every offset of ASCII text up to 200 bytes long" (sys: &System) {
    var a := try Arena.New(sys.heap)
    defer a.Free()
    var buf: [208]u8 = [0; 208]
    text := "The Quick Brown Fox Jumps Over The Lazy Dog, 0123456789 @[`{~ "
    for n in 0..201 {
        for at in 0..n + 1 {
            for sc in TcFzScalars {
                sb := sc.AsBytes()
                for k in 0..at {
                    buf[k] = text.Byte(k % text.Len())
                }
                for k in 0..sb.Len() {
                    buf[at + k] = sb[k]
                }
                for k in at..n {
                    buf[sb.Len() + k] = text.Byte(k % text.Len())
                }
                TcFzCheckIn(&a, buf[0..n + sb.Len()])
                a.Reset()
            }
        }
    }
}

// TcFzStale fills the next 512 bytes a hands out with 0xFF, never a UTF-8
// byte, and resets a, so a mapping's output lands on stale bytes.
TcFzStale(a: mut Arena) {
    junk := a.Slice[u8](512) else { Panic("out of memory") }
    for k in 0..junk.Len() {
        junk[k] = 0xFF
    }
    a.Reset()
}

test "a cased scalar between ASCII runs maps into an arena holding stale bytes" (sys: &System) {
    var a := try Arena.New(sys.heap)
    defer a.Free()
    var buf: [168]u8 = [0; 168]
    // 32 ASCII, U+00E9, 60 ASCII: the last vector block is ASCII, the one
    // before it holds the scalar.
    for k in 0..32 {
        buf[k] = 0x61
    }
    buf[32] = 0xC3
    buf[33] = 0xA9
    for k in 34..94 {
        buf[k] = 0x62
    }
    s := str.From(buf[0..94]) else { Panic("encode") }
    TcFzStale(mut a)
    up := s.ToUpper(&a) else { Panic("out of memory") }
    ub := up.AsBytes()
    Assert(ub.Len() == 94 && TcFzValid(ub).ok)
    for k in 0..94 {
        want: u8 = if k < 32 { 0x41 } else if k == 32 { 0xC3 } else if k == 33 { 0x89 } else { 0x42 }
        Assert(ub[k] == want)
    }
    a.Reset()
    // Every split of up to 80 ASCII bytes before and after each cased
    // scalar, in each mode.
    text := "The Quick Brown Fox Jumps Over The Lazy Dog, 0123456789 @[`{~ "
    for p in 0..81 {
        for q in 0..81 {
            for sc in TcFzScalars {
                sb := sc.AsBytes()
                for k in 0..p {
                    buf[k] = text.Byte(k % text.Len())
                }
                for k in 0..sb.Len() {
                    buf[p + k] = sb[k]
                }
                for k in 0..q {
                    buf[p + sb.Len() + k] = text.Byte((p + k) % text.Len())
                }
                t := str.From(buf[0..p + sb.Len() + q]) else { Panic("encode") }
                for mode in 0..3 {
                    TcFzStale(mut a)
                    TcFzSame(&a, t, mode)
                    a.Reset()
                }
            }
        }
    }
}
