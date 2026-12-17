// Why: AsciiCasePrefix's vector forms stop at the first block holding a
// byte from 0x80 on and may end with one overlapping block over the last N
// bytes; a count or a written byte that is not the scalar form's leaves
// output the caller takes as written holding whatever was there before.
// What: a test per width (16, 32 and 64 lanes) and one through the dispatch
// against AsciiCasePrefixScalar, with a scalar of one to four bytes at every
// offset of every length 0 to 194 (three 64-lane blocks and two bytes past),
// mapping both ways, into destinations holding 0xFF; and one on 32 ASCII
// bytes, U+00E9 and 60 more, whose last block at 16 and 32 lanes is ASCII
// while one before it is not.
// How: the wide forms are called directly, as tests_scan.mk's are, so each
// width runs on any machine. 0xFF is no byte a mapping writes, so a byte a
// form leaves unwritten differs from the scalar form's. The count must also
// be the offset of the first byte from 0x80 on. Helper names start with Cc,
// because every file of std/simd is one module.

// CcText fills src with ASCII of both cases and puts sc's bytes at p, those
// past src's end left out.
CcText(src: mut []u8, p: int, sc: []u8) {
    text := StrBytes("The Quick Brown Fox Jumps Over The Lazy Dog, 0123456789 @[`{~ ")
    for k in 0..src.Len() {
        src[k] = text[k % text.Len()]
    }
    for k in 0..sc.Len() {
        if p + k < src.Len() {
            src[p + k] = sc[k]
        }
    }
}

// CcRun is the form of width w over src's first n bytes into dst: 16, 32 or
// 64 lanes, or the dispatch for 0, which takes n from dst's length.
CcRun[const upper: bool](w: int, dst: mut []u8, src: []u8, n: int): int {
    if w == 16 {
        return AsciiCasePrefixN[16, upper](dst, src, n)
    }
    if w == 32 {
        return AsciiCasePrefixN[32, upper](dst, src, n)
    }
    if w == 64 {
        return AsciiCasePrefixN[64, upper](dst, src, n)
    }
    return AsciiCasePrefix[upper](dst, src)
}

// CcCheck runs the scalar form and the form of width w over src into
// destinations of d bytes holding 0xFF, and asserts the same count, the
// offset of src's first byte from 0x80 on, and the same destination bytes.
CcCheck[const upper: bool](w: int, src: []u8, d: int, want: mut []u8, got: mut []u8) {
    n := if d < src.Len() { d } else { src.Len() }
    var first := 0
    for first < n && src[first] < 0x80 {
        first += 1
    }
    for k in 0..d {
        want[k] = 0xFF
        got[k] = 0xFF
    }
    k := AsciiCasePrefixScalar[upper](mut want[0..d], src, n)
    Assert(k == first)
    Assert(CcRun[upper](w, mut got[0..d], src, n) == k)
    for j in 0..d {
        Assert(got[j] == want[j])
    }
}

// CcEvery checks the form of width w with each scalar at every offset of
// every length 0 to 194, both ways, and through the dispatch also into a
// destination one byte shorter than the text.
CcEvery(w: int) {
    scalars: [4][4]u8 = [
        [0x51, 0, 0, 0],
        [0xC3, 0xA9, 0, 0],
        [0xE2, 0xB1, 0xBE, 0],
        [0xF0, 0x9E, 0xA4, 0x80],
    ]
    var src: [200]u8 = [0; 200]
    var want: [200]u8 = [0; 200]
    var got: [200]u8 = [0; 200]
    for n in 0..195 {
        for p in 0..n + 1 {
            for s in 0..4 {
                CcText(mut src[0..n], p, scalars[s][0..s + 1])
                CcCheck[false](w, src[0..n], n, mut want, mut got)
                CcCheck[true](w, src[0..n], n, mut want, mut got)
                if w == 0 && n > 0 {
                    CcCheck[true](w, src[0..n], n - 1, mut want, mut got)
                }
            }
        }
    }
}

test "ascii case copy: 16 lanes: a scalar of 1 to 4 bytes at every offset of every length to 194 equals the scalar form" {
    CcEvery(16)
}

test "ascii case copy: 32 lanes: a scalar of 1 to 4 bytes at every offset of every length to 194 equals the scalar form" {
    CcEvery(32)
}

test "ascii case copy: 64 lanes: a scalar of 1 to 4 bytes at every offset of every length to 194 equals the scalar form" {
    CcEvery(64)
}

test "ascii case copy: the dispatch: a scalar of 1 to 4 bytes at every offset of every length to 194 equals the scalar form" {
    CcEvery(0)
}

test "ascii case copy: 32 ASCII bytes, U+00E9, 60 more: each form counts 32 and leaves the bytes from the scalar on unwritten" {
    var src: [94]u8 = [0x62; 94]
    for k in 0..32 {
        src[k] = 0x61
    }
    src[32] = 0xC3
    src[33] = 0xA9
    for w in [0, 16, 32, 64] {
        var dst: [94]u8 = [0xFF; 94]
        Assert(CcRun[true](w, mut dst, &src, 94) == 32)
        for j in 0..94 {
            want: u8 = if j < 32 { 0x41 } else { 0xFF }
            Assert(dst[j] == want)
        }
    }
}
