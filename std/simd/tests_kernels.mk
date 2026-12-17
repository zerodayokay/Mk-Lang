// Why: std.simd's public JSON, regex, and UTF-16 kernels must produce exact
// results across AVX-512BW, AVX2, 128-bit baseline, and scalar fallback paths.
//
// What: unit tests for JsonNextSpecial, JsonUnescapeStr, RegexFindPair,
// RegexFindPreAlt2, RegexFindPreAltN, RegexDfaScan, and Utf8To16Step.
//
// How: deterministic inputs spanning short tails and long >128-byte buffers
// exercised through the public std.simd entry points.

test "simd json kernels" {
    var buf: [200]u8 = [0x61; 200]
    buf[137] = 0x22
    Assert(JsonNextSpecial(&buf, 0) == 137)
    Assert(JsonNextSpecial(&buf, 138) == 200)
    buf[70] = 0x5C
    Assert(JsonNextSpecial(&buf, 0) == 70)
    buf[10] = 0x0A
    Assert(JsonNextSpecial(&buf, 0) == 10)
    Assert(JsonNextSpecial(&buf, 11) == 70)

    raw_json := "\"hello\\n\\u0041\\uD83D\\uDE00!\""
    var out: [64]u8 = [0; 64]
    dec := JsonUnescapeStr(mut out, raw_json, 1, 6, raw_json.Len() - 1)
    Assert(dec.ok)
    Assert(dec.s == "hello\nA\u{1F600}!")
}

test "simd regex kernels" {
    var hay: [160]u8 = [0x2E; 160]
    hay[110] = 0x61
    hay[111] = 0x62
    hay[112] = 0x63
    hay[113] = 0x64
    pat: [4]u8 = [0x61, 0x62, 0x63, 0x64]
    Assert(RegexFindPair(&hay, &pat, 0, 3, 0) == 110)
    Assert(RegexFindPair(&hay, &pat, 0, 3, 111) == -1)

    var a_off: [8]u8 = [0, 1, 0, 0, 0, 0, 0, 0]
    var a_want: [8]u8 = [0x78, 0x79, 0, 0, 0, 0, 0, 0]
    var b_off: [8]u8 = [0, 1, 0, 0, 0, 0, 0, 0]
    var b_want: [8]u8 = [0x61, 0x62, 0, 0, 0, 0, 0, 0]
    Assert(RegexFindPreAlt2(&hay, 0, 1, 2, 2, a_off, a_want, b_off, b_want) == 110)

    var lens: [4]u8 = [2, 2, 0, 0]
    var offs: [16]u8 = [0, 1, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]
    var wants: [16]u8 = [0x7A, 0x7A, 0, 0, 0x61, 0x62, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]
    var folds: [16]u8 = [0; 16]
    Assert(RegexFindPreAltN(&hay, 0, 1, 2, false, lens, offs, wants, folds) == 110)

    // Simple DFA matching one or more 'a' (class 1).
    var cls: [256]u8 = [0; 256]
    cls[0x61] = 1
    // Stride 2; state 2 = start (on 1 -> 4|match), state 4 = match (on 1 -> 4|match).
    var trans: [8]u32 = [0, 0, 0, 0x80000004, 0, 0x80000004, 0, 0]
    inp: [4]u8 = [0x61, 0x61, 0x61, 0x62]
    Assert(RegexDfaScan(&inp, 0, &cls, &trans, 2, 0, false) == 2)
    Assert(RegexDfaScan(&inp, 0, &cls, &trans, 2, 0, true) == 0)
}

test "simd utf16 step kernel" {
    if Target.os != Os.Freestanding {
        // "A" (0x41) + "é" (0xC3 0xA9) + "€" (0xE2 0x82 0xAC) + padding ASCII
        b: [16]u8 = [
            0x41,
            0xC3,
            0xA9,
            0xE2,
            0x82,
            0xAC,
            0x42,
            0x43,
            0x44,
            0x45,
            0x46,
            0x47,
            0x48,
            0x49,
            0x4A,
            0x4B,
        ]
        v := Vec[u8, 16].FromArray(b)
        st := Utf8To16Step(v)
        Assert(st.read >= 6 && st.wrote >= 3)
        arr := st.units.ToArray()
        Assert(arr[0] == 0x0041)
        Assert(arr[1] == 0x00E9)
        Assert(arr[2] == 0x20AC)
    }
}
