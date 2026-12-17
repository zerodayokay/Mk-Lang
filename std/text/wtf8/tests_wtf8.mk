// Why: std.text.wtf8 must preserve arbitrary UTF-16 code units including
// lone surrogates, uphold WTF-8 well-formedness on Concat/Join, and implement
// ECMA-262 surrogate-preserving normalization across all four forms.
//
// What: unit tests for Wtf8.From, FromStr, Str, ToUtf8Lossy, Utf16Len,
// CodePoints, Eq, Hash, Format, FromUtf16, ToUtf16, Concat, Join, and
// NormalizeWtf8 (Nfc, Nfd, Nfkc, Nfkd).
//
// How: verifies invalid UTF-8 and unmerged adjacent surrogate rejection,
// lossless []u16 round-trips, high+low merging across Concat and empty-sep Join,
// and NFD/NFC/NFKD/NFKC isolation around lone surrogates.

import std.core
import std.simd
import std.text

MustWtf8(bytes: []u8): Wtf8 from bytes {
    return Wtf8.From(bytes) else {
        Assert(false)
        return Wtf8.FromStr("")
    }
}

CanFromWtf8(bytes: []u8): bool {
    _ = Wtf8.From(bytes) else return false
    return true
}

test "Wtf8.From validation rejects ill-formed UTF-8 and unmerged pairs" {
    ok_cases := [
        "hello",
        "\u{1F600}",
    ]
    for s in ok_cases {
        w := MustWtf8(s.AsBytes())
        ws := w.Str() else { "" }
        Assert(ws == s)
        Assert(w.Eq(&Wtf8.FromStr(s)))
    }

    // Standalone high surrogate U+D83D (ED A0 BD) and low surrogate U+DE00 (ED B8 80).
    hi := [u8(0xED), u8(0xA0), u8(0xBD)]
    lo := [u8(0xED), u8(0xB8), u8(0x80)]
    w_hi := MustWtf8(&hi)
    w_lo := MustWtf8(&lo)
    Assert(w_hi.Str().IsNone())
    Assert(w_lo.Str().IsNone())
    Assert(w_hi.Len() == 3)
    Assert(w_hi.Utf16Len() == 1)

    // Reversed pair (low then high) is valid WTF-8.
    rev := [u8(0xED), u8(0xB8), u8(0x80), u8(0xED), u8(0xA0), u8(0xBD)]
    w_rev := MustWtf8(&rev)
    Assert(w_rev.Utf16Len() == 2)

    // Adjacent high+low surrogate bytes (ED A0 BD ED B8 80) MUST fail Wtf8.From.
    unmerged := [u8(0xED), u8(0xA0), u8(0xBD), u8(0xED), u8(0xB8), u8(0x80)]
    Assert(!CanFromWtf8(&unmerged))

    // Truncated / invalid byte must also fail.
    bad_byte := [u8(0xFF)]
    Assert(!CanFromWtf8(&bad_byte))
}

test "FromUtf16 and ToUtf16 lossless round-trip and CodePoints" (sys: &System) {
    var ar := try Arena.New(sys.heap)
    defer ar.Free()

    units := [
        u16(0x0041),
        u16(0x00E9),
        u16(0xD83D), u16(0xDE00), // valid surrogate pair -> U+1F600
        u16(0xD800),              // lone high surrogate followed by BMP 'Z'
        u16(0x005A),
        u16(0xDC01),              // lone low surrogate
        u16(0xDFFF), u16(0xD801), // reversed pair (low then high)
        u16(0xFFFF),
    ]
    w := try FromUtf16(&ar, &units)
    Assert(w.Str().IsNone())
    Assert(w.Utf16Len() == units.Len())
    back := try ToUtf16(&ar, w)
    Assert(simd.Equal16(back, &units))

    // Check CodePoints sequence.
    var cps := List[u32].New(&ar)
    var it := w.CodePoints()
    for true {
        match it.Next() {
            some(cp) { try cps.Push(cp) }
            none { break }
        }
    }
    expected_cps := [
        u32(0x0041),
        u32(0x00E9),
        u32(0x1F600),
        u32(0xD800),
        u32(0x005A),
        u32(0xDC01),
        u32(0xDFFF),
        u32(0xD801),
        u32(0xFFFF),
    ]
    Assert(cps.Len() == expected_cps.Len())
    for idx in 0..expected_cps.Len() {
        Assert(cps.Items()[idx] == expected_cps[idx])
    }

    // Lossy UTF-8, Format, and Hash consistency.
    lossy := try w.ToUtf8Lossy(&ar)
    Assert(lossy == "A\u{00E9}\u{1F600}\u{FFFD}Z\u{FFFD}\u{FFFD}\u{FFFD}\u{FFFF}")

    var txt := Text.New(&ar)
    var tw := txt.Writer()
    try Print(mut tw, "{w}", (w))
    Assert(txt.Done() == lossy)

    var h1 := core.NewHasher()
    w.Hash(mut h1)
    var h2 := core.NewHasher()
    w2 := try FromUtf16(&ar, &units)
    w2.Hash(mut h2)
    Assert(core.HashFinish(mut h1) == core.HashFinish(mut h2))
}

test "Concat and Join merge adjacent high+low surrogates cleanly" (sys: &System) {
    var ar := try Arena.New(sys.heap)
    defer ar.Free()

    w_hi := try FromUtf16(&ar, &[u16(0x0041), u16(0xD83D)])
    w_lo := try FromUtf16(&ar, &[u16(0xDE00), u16(0x0042)])
    joined := try Concat(&ar, w_hi, w_lo)
    js := joined.Str() else { "" }
    Assert(js == "A\u{1F600}B")
    Assert(joined.Eq(&Wtf8.FromStr("A\u{1F600}B")))
    Assert(simd.Equal16(
        try ToUtf16(&ar, joined),
        &[u16(0x0041), u16(0xD83D), u16(0xDE00), u16(0x0042)],
    ))

    // Non-merging Concat (low + high).
    rev := try Concat(&ar, w_lo, w_hi)
    Assert(rev.Str().IsNone())
    Assert(simd.Equal16(
        try ToUtf16(&ar, rev),
        &[u16(0xDE00), u16(0x0042), u16(0x0041), u16(0xD83D)],
    ))

    // Join across an empty piece with empty separator still merges.
    empty := Wtf8.FromStr("")
    parts := [w_hi, empty, w_lo]
    j_empty := try Join(&ar, &parts, empty)
    jes := j_empty.Str() else { "" }
    Assert(jes == "A\u{1F600}B")

    // Join with non-empty separator preserves the separation around each surrogate.
    sep_ok := Wtf8.FromStr("-")
    j_dash := try Join(&ar, &[w_hi, w_lo], sep_ok)
    Assert(j_dash.Str().IsNone())
    Assert(simd.Equal16(
        try ToUtf16(&ar, j_dash),
        &[u16(0x0041), u16(0xD83D), u16(0x002D), u16(0xDE00), u16(0x0042)],
    ))
}

test "NormalizeWtf8 follows ECMA-262 surrogate isolation across Nfc/Nfd/Nfkc/Nfkd" (sys: &System) {
    var ar := try Arena.New(sys.heap)
    defer ar.Free()

    // ['e', U+0301, lone D800, U+00E9, lone DC00, U+FB01]
    in_units := [u16(0x0065), u16(0x0301), u16(0xD800), u16(0x00E9), u16(0xDC00), u16(0xFB01)]
    w := try FromUtf16(&ar, &in_units)

    w_nfc := try NormalizeWtf8(&ar, w, text.Form.Nfc)
    Assert(simd.Equal16(
        try ToUtf16(&ar, w_nfc),
        &[u16(0x00E9), u16(0xD800), u16(0x00E9), u16(0xDC00), u16(0xFB01)],
    ))

    w_nfd := try NormalizeWtf8(&ar, w, text.Form.Nfd)
    Assert(simd.Equal16(
        try ToUtf16(&ar, w_nfd),
        &[
            u16(0x0065),
            u16(0x0301),
            u16(0xD800),
            u16(0x0065),
            u16(0x0301),
            u16(0xDC00),
            u16(0xFB01),
        ],
    ))

    w_nfkc := try NormalizeWtf8(&ar, w, text.Form.Nfkc)
    Assert(simd.Equal16(
        try ToUtf16(&ar, w_nfkc),
        &[u16(0x00E9), u16(0xD800), u16(0x00E9), u16(0xDC00), u16(0x0066), u16(0x0069)],
    ))

    w_nfkd := try NormalizeWtf8(&ar, w, text.Form.Nfkd)
    Assert(simd.Equal16(
        try ToUtf16(&ar, w_nfkd),
        &[
            u16(0x0065),
            u16(0x0301),
            u16(0xD800),
            u16(0x0065),
            u16(0x0301),
            u16(0xDC00),
            u16(0x0066),
            u16(0x0069),
        ],
    ))

    // Lone surrogate acts as a barrier preventing 'e' + U+0301 composition and Hangul L+V composition.
    sep_acc := try FromUtf16(
        &ar,
        &[u16(0x0065), u16(0xD800), u16(0x0301), u16(0x1100), u16(0xDC00), u16(0x1161)],
    )
    sep_nfc := try NormalizeWtf8(&ar, sep_acc, text.Form.Nfc)
    Assert(simd.Equal16(
        try ToUtf16(&ar, sep_nfc),
        &[u16(0x0065), u16(0xD800), u16(0x0301), u16(0x1100), u16(0xDC00), u16(0x1161)],
    ))

    // Fast path (valid UTF-8) matches text.Normalize exactly.
    pure := Wtf8.FromStr("e\u{0301}\u{FB01}")
    pure_nfkc := try NormalizeWtf8(&ar, pure, text.Form.Nfkc)
    pns := pure_nfkc.Str() else { "" }
    Assert(pns == "\u{00E9}fi")
}
