// Why: str.ToLower, str.ToUpper and std.text's FoldCase copy ASCII runs a
// vector at a time and map other scalars by table, growing their output when
// a mapping lengthens a scalar; each scalar must map the same whatever path
// and position meet it, for any bytes str.From accepts. std.text is formed on
// x86_64-freestanding, where std.testing is not, so the fuzz target over
// arbitrary bytes lives in this hosted module's tests.
// What: TcFzScalar, TcFzMap, TcFzValid, TcFzSame and TcFzCheck (the fuzz
// target over byte strings, valid UTF-8 or not), TcFzScalars (dictionary
// tokens for the mutation loop), and the test block fuzz_textcase_bytes,
// which runs the target over std/testdata/fuzz/fuzz_textcase_bytes.
// How: str.From's verdict must equal a scalar-at-a-time decoder's of its
// own; for accepted text each mapping must be well-formed UTF-8 and the
// concatenation of each scalar mapped alone, and ToLower and ToUpper must
// keep the scalar count and map their result to itself. The same checks
// run deterministically in std/text/tests_fuzz_textcase.mk, and against the
// UCD in std/textcase_oracle_test.go.

import std.text

// TcFzScalars are a cased scalar of each encoded length whose mapping
// changes: one that keeps its length, one that shrinks, one that grows, one
// of four bytes. mk test --fuzz takes its dictionary from this file's
// constants, so these reach the mutation loop as tokens.
const TcFzScalars = ["\u{C0}", "\u{2C7E}", "\u{23A}", "\u{1E900}"]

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
    return text.FoldCase(a, s) else { Panic("out of memory") }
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

// TcFzCheck is the fuzz target: data is any bytes.
TcFzCheck(sys: &System, data: []u8) {
    valid := TcFzValid(data).ok
    s := str.From(data) else {
        Assert(!valid)
        return
    }
    Assert(valid)
    for mode in 0..3 {
        TcFzSame(sys.arena, s, mode)
    }
}

test "fuzz_textcase_bytes" (sys: &System) {
    FuzzSys(sys, TcFzCheck)
}
