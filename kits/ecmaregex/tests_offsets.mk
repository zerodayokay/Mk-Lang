// Why: global matches can share a byte offset even at distinct UTF-16 indices.
// What: check ExecAllWtf8 endpoints, advancement and capture spans.
// How: the coverage test counts work on dense ASCII matches. For mixed widths,
// compare each endpoint with an independent lookup from the start of the input
// and compare the matches with individual UTF-16 searches.

import std.text.wtf8

test "ExecAllWtf8 dense ASCII offsets" (sys: &System) {
    a := sys.arena
    var t := Text.New(a)
    for _ in 0..256 {
        try t.Push("a")
    }
    input := wtf8.Wtf8.FromStr(t.Done())
    re := try Compile(a, ".", "g")
    ms := try re.ExecAllWtf8(a, input, DefaultStepBudget)
    Assert(ms.Len() == 256)
    for i in 0..ms.Len() {
        m := ms[i]
        Assert(m.start == i && m.end == i + 1)
        Assert(m.byte_start == i && m.byte_end == i + 1)
    }
}

// Wtf8UnitBoundary points to the start of a split pair. The byte fields of
// Match round the split up to the end of the four-byte sequence.
ReferenceByte(bytes: []u8, index: int): int {
    (at, split) := Wtf8UnitBoundary(bytes, index)
    Assert(at >= 0)
    return if split { at + 4 } else { at }
}

SameCapture(got: ?Span, want: ?Span): bool {
    g := got else return want.IsNone()
    w := want else return false
    return g.start == w.start && g.end == w.end
}

test "ExecAllWtf8 offsets across gaps, sticky and empty matches and split pairs" (sys: &System) {
    a := sys.arena
    units := try HexUnits(a, "0061 D83D DE00 D83D DE00 00E9 D800 20AC DC00 0061 D83D DE00")
    w := try wtf8.FromUtf16(a, units)
    patterns := [
        "",
        ".",
        "a",
        "\\uDE00\\uD83D",
        "(?<x>.)|$",
        "(?<=(?<x>.))",
        "(?=(?<x>..))",
    ]
    for flags in ["", "g", "gy", "gu", "guy", "gv", "gvy"] {
        for pat in patterns {
            re := try Compile(a, pat, flags)
            ms := try re.ExecAllWtf8(a, w, DefaultStepBudget)
            var index := 0
            for m in ms {
                want := (try re.ExecUtf16(a, units, index)).Must()
                Assert(m.start == want.start && m.end == want.end)
                Assert(m.next_index == want.next_index && m.steps_used == want.steps_used)
                Assert(m.byte_start == ReferenceByte(w.AsBytes(), want.start))
                Assert(m.byte_end == ReferenceByte(w.AsBytes(), want.end))
                Assert(SameCapture(m.Group(0), want.Group(0)))
                Assert(SameCapture(m.Group(1), want.Group(1)))
                Assert(SameCapture(m.Named("x"), want.Named("x")))
                index = if want.end > want.start {
                    want.end
                } else {
                    AdvanceStringIndex(units, want.end, re.Flags().IsUnicode())
                }
            }
            Assert((try re.ExecUtf16(a, units, index)).IsNone())
        }
    }
}
