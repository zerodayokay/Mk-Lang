// Why: a non-unicode RegExp can match one surrogate of a pair, so a match span
// can end or start between the two surrogates that WTF-8 stores as one 4-byte
// scalar; the matched text must still be exactly the UTF-16 units spanned.
//
// What: tests that Match.SliceWtf8 returns the WTF-8 encoding of
// units[start..end] for matches from every Exec entry point, over inputs with
// supplementary scalars, lone surrogates, and 2- and 3-byte characters.
//
// How: inputs and expected results are written as hexadecimal UTF-16 units;
// each slice is compared with a literal expectation and with
// wtf8.FromUtf16 over the spanned units.

import std.mem
import std.text.wtf8

// HexUnits parses space-separated hexadecimal UTF-16 code units.
HexUnits(a: &Arena, s: str): OutOfMemory![]u16 from a {
    var out := List[u16].New(a)
    var cur: u32 = 0
    var have := false
    for ch in s.AsBytes() {
        if ch == b' ' {
            if have {
                try out.Push(Trunc[u16](cur))
            }
            cur = 0
            have = false
        } else {
            d := if ch >= b'0' && ch <= b'9' {
                u32(ch - b'0')
            } else if ch >= b'A' && ch <= b'F' {
                u32(ch - b'A') + 10
            } else {
                u32(ch - b'a') + 10
            }
            cur = cur * 16 + d
            have = true
        }
    }
    if have {
        try out.Push(Trunc[u16](cur))
    }
    return out.Done()[..]
}

// SliceHoldsSpan reports whether m's WTF-8 slice of w is exactly the WTF-8
// encoding of the units m spans in units.
SliceHoldsSpan(a: &Arena, m: &Match, w: wtf8.Wtf8, units: []u16): bool {
    if m.start < 0 || m.end > units.Len() || m.start > m.end {
        return false
    }
    got := m.SliceWtf8(a, w) else return false
    want := wtf8.FromUtf16(a, units[m.start..m.end]) else return false
    return got.Eq(&want)
}

// SliceIsUnits reports whether m's WTF-8 slice of w encodes exactly the hex units want.
SliceIsUnits(a: &Arena, m: &Match, w: wtf8.Wtf8, want: str): bool {
    wu := HexUnits(a, want) else return false
    ww := wtf8.FromUtf16(a, wu) else return false
    got := m.SliceWtf8(a, w) else return false
    return got.Eq(&ww)
}

struct SliceCase {
    pat: str
    flags: str
    input: str
    want: str
}

SliceCases(): [14]SliceCase {
    return [
        // The match ends between the two surrogates of U+1F600.
        SliceCase(pat: ".", flags: "", input: "D83D DE00", want: "D83D"),
        // The match starts between them.
        SliceCase(pat: "\\uDE00", flags: "", input: "D83D DE00", want: "DE00"),
        // Both ends split, in adjacent scalars, with nothing between.
        SliceCase(
            pat: "\\uDE00\\uD83D",
            flags: "",
            input: "D83D DE00 D83D DE00",
            want: "DE00 D83D",
        ),
        // Both ends split, in scalars apart.
        SliceCase(
            pat: "\\uDE00x\\uD83D",
            flags: "",
            input: "D83D DE00 0078 D83D DE00",
            want: "DE00 0078 D83D",
        ),
        // 2- and 3-byte characters before and inside the match.
        SliceCase(
            pat: "\\u00E9\\uD83D",
            flags: "",
            input: "20AC 00E9 D83D DE00",
            want: "00E9 D83D",
        ),
        SliceCase(
            pat: "\\uDE00\\u20AC\\u00E9",
            flags: "",
            input: "0061 D83D DE00 20AC 00E9 0062",
            want: "DE00 20AC 00E9",
        ),
        // An empty match between the two surrogates.
        SliceCase(pat: "(?<=\\uD83D)", flags: "", input: "D83D DE00", want: ""),
        // Lone surrogates next to a supplementary scalar.
        SliceCase(
            pat: "\\uDC00\\uD83D",
            flags: "",
            input: "DC00 D83D DE00 D800",
            want: "DC00 D83D",
        ),
        SliceCase(
            pat: "\\uDE00\\uD800",
            flags: "",
            input: "DC00 D83D DE00 D800",
            want: "DE00 D800",
        ),
        SliceCase(
            pat: "\\uD800\\uDBFF",
            flags: "",
            input: "0061 D800 DBFF DFFF 0062",
            want: "D800 DBFF",
        ),
        SliceCase(
            pat: "\\uDFFF[\\s\\S]",
            flags: "",
            input: "0061 D800 DBFF DFFF 0062",
            want: "DFFF 0062",
        ),
        // Under u a pair is one character and every span is aligned.
        SliceCase(pat: ".", flags: "u", input: "D83D DE00", want: "D83D DE00"),
        SliceCase(
            pat: "\\p{Surrogate}.",
            flags: "u",
            input: "0061 DC00 D83D DE00",
            want: "DC00 D83D DE00",
        ),
        SliceCase(pat: "b+", flags: "", input: "00E9 0062 0062 20AC", want: "0062 0062"),
    ]
}

test "SliceWtf8 holds exactly the spanned UTF-16 units from ExecWtf8" (sys: &System) {
    a := sys.arena
    for c in SliceCases() {
        units := HexUnits(a, c.input).Must()
        w := wtf8.FromUtf16(a, units).Must()
        re := Compile(a, c.pat, c.flags).Must()
        m := re.ExecWtf8(a, w, 0).Must().Must()
        Assert(SliceIsUnits(a, &m, w, c.want))
        Assert(SliceHoldsSpan(a, &m, w, units))
        mb := re.ExecWtf8WithBudget(a, w, 0, DefaultStepBudget).Must().Must()
        Assert(SliceIsUnits(a, &mb, w, c.want))
    }
}

test "SliceWtf8 over a match from ExecUtf16 uses the UTF-16 span" (sys: &System) {
    a := sys.arena
    for c in SliceCases() {
        units := HexUnits(a, c.input).Must()
        w := wtf8.FromUtf16(a, units).Must()
        re := Compile(a, c.pat, c.flags).Must()
        m := re.ExecUtf16(a, units, 0).Must().Must()
        Assert(SliceIsUnits(a, &m, w, c.want))
        mb := re.ExecUtf16WithBudget(a, units, 0, DefaultStepBudget).Must().Must()
        Assert(SliceHoldsSpan(a, &mb, w, units))
    }
}

test "SliceWtf8 over matches from Exec and ExecWithBudget on str input" (sys: &System) {
    a := sys.arena
    re_hi := Compile(a, ".", "").Must()
    m_hi := re_hi.Exec(a, "\u{1F600}", 0).Must().Must()
    Assert(SliceIsUnits(a, &m_hi, wtf8.Wtf8.FromStr("\u{1F600}"), "D83D"))
    re_lo := Compile(a, "\\uDE00.", "").Must()
    m_lo := re_lo.ExecWithBudget(a, "\u{00E9}\u{1F600}z", 0, DefaultStepBudget).Must().Must()
    Assert(SliceIsUnits(a, &m_lo, wtf8.Wtf8.FromStr("\u{00E9}\u{1F600}z"), "DE00 007A"))
    re_both := Compile(a, "\\uDF00[\\s\\S]*\\uD83C", "").Must()
    s := "\u{1F300}\u{20AC}\u{1F301}"
    m_both := re_both.Exec(a, s, 0).Must().Must()
    Assert(m_both.start == 1 && m_both.end == 4)
    Assert(SliceIsUnits(a, &m_both, wtf8.Wtf8.FromStr(s), "DF00 20AC D83C"))
}

test "SliceWtf8 over every global match from ExecAllWtf8" (sys: &System) {
    a := sys.arena
    inputs := [
        "D83D DE00",
        "0061 D83D DE00 0062",
        "D83D DE00 D83D DE00",
        "DC00 D83D DE00 D800",
        "20AC 00E9 DBFF DFFF 0078 D800 DC00",
        "D800 0061 DFFF",
        "",
    ]
    pats := [
        ".",
        "[\\s\\S]{2}",
        "[\\s\\S]{3}",
        "\\uDE00[\\s\\S]?",
        "",
        "(?:)|\\uD83D",
        "[\\uDC00-\\uDFFF]",
    ]
    flag_sets := ["g", "gu"]
    var checked := 0
    var split := 0
    for inp in inputs {
        units := HexUnits(a, inp).Must()
        w := wtf8.FromUtf16(a, units).Must()
        for p in pats {
            for f in flag_sets {
                re := Compile(a, p, f).Must()
                ms := re.ExecAllWtf8(a, w, DefaultStepBudget).Must()
                for m in ms {
                    Assert(SliceHoldsSpan(a, &m, w, units))
                    checked += 1
                    if m.start > 0 && m.start < units.Len() && units[m.start] >= 0xDC00 && units[m.start] <= 0xDFFF && units[m.start - 1] >= 0xD800 && units[m.start - 1] <= 0xDBFF {
                        split += 1
                    }
                }
            }
        }
    }
    Assert(checked > 100)
    Assert(split > 10)
}

test "SliceWtf8 of an out-of-range span is empty" (sys: &System) {
    a := sys.arena
    re := Compile(a, "[\\s\\S]{3}", "").Must()
    long := wtf8.Wtf8.FromStr("abc\u{1F600}")
    m := re.ExecWtf8(a, long, 2).Must().Must()
    Assert(m.start == 2 && m.end == 5)
    short := wtf8.Wtf8.FromStr("ab")
    Assert(m.SliceWtf8(a, short).Must().IsEmpty())
}

test "byte_start and byte_end of a match that splits a pair" (sys: &System) {
    a := sys.arena
    w := wtf8.Wtf8.FromStr("x\u{1F600}y")
    m_hi := Compile(a, "x.", "").Must().ExecWtf8(a, w, 0).Must().Must()
    Assert(m_hi.start == 0 && m_hi.end == 2 && m_hi.byte_start == 0 && m_hi.byte_end == 5)
    m_lo := Compile(a, "\\uDE00y", "").Must().ExecWtf8(a, w, 0).Must().Must()
    Assert(m_lo.start == 2 && m_lo.end == 4 && m_lo.byte_start == 5 && m_lo.byte_end == 6)
    m_u := Compile(a, ".y", "u").Must().ExecWtf8(a, w, 0).Must().Must()
    Assert(m_u.start == 1 && m_u.end == 4 && m_u.byte_start == 1 && m_u.byte_end == 6)
}

// SliceOverFullArena slices m of w in an arena that cannot take another byte, and
// reports whether the slice succeeded and, when it did, holds want.
SliceOverFullArena(
    sys: &System,
    m: &Match,
    w: wtf8.Wtf8,
    want: str,
): OutOfMemory!(ok: bool, same: bool) {
    f := mem.Failing.NewFrom(sys.heap.Alloc(), 1)
    var ar := try Arena.NewIn(f.Alloc())
    defer ar.Free()
    var n := 0
    for n < 1000 {
        _ = ar.Slice[u8](64) else break
        n += 1
    }
    Assert(n < 1000 && f.Failed() == 1)
    got := m.SliceWtf8(&ar, w) else return (ok: false, same: false)
    return (ok: true, same: got.Eq(&wtf8.Wtf8.FromStr(want)))
}

test "SliceWtf8 allocates nothing for an aligned span and fails cleanly for a split one" (sys: &System) {
    a := sys.arena
    s := "\u{1F600}aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\u{1F600}"
    w := wtf8.Wtf8.FromStr(s)
    m_al := Compile(a, "a+", "").Must().ExecWtf8(a, w, 0).Must().Must()
    r_al := SliceOverFullArena(
        sys,
        &m_al,
        w,
        "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
    ).Must()
    Assert(r_al.ok && r_al.same)
    m_sp := Compile(a, "\\uDE00a+\\uD83D", "").Must().ExecWtf8(a, w, 0).Must().Must()
    Assert(m_sp.start == 1 && m_sp.end == 103)
    r_sp := SliceOverFullArena(sys, &m_sp, w, "").Must()
    Assert(!r_sp.ok)
}
