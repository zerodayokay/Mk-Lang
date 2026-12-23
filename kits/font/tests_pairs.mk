// Why: a wrong distance between two letters is seen at once and looks like a
// wrong letter.
//
// What: both pair forms of `GPOS`, extensions, classes, several lookups,
// scripts, and `kern` as Windows and as Apple write it.
//
// How: tables of a few numbers whose answers are written beside them.

import std.text

// Nest is a table that begins with head and an offset for each block.
Nest(a: &Arena, head: []int, blocks: [][]u8): OutOfMemory![]u8 from a {
    var w := List[int].New(a)
    for x in head {
        try w.Push(x)
    }
    var at := 2 * (head.Len() + blocks.Len())
    for b in blocks {
        try w.Push(at)
        at += b.Len()
    }
    return try Join(a, &[try Words(a, w[..]), try Join(a, blocks)])
}

// PairLookups is a `GPOS` table: by default its `kern` feature uses every
// lookup, and in Greek only the last.
PairLookups(a: &Arena, lookups: [][]u8): OutOfMemory![]u8 from a {
    n := lookups.Len()
    scripts := try Words(a, &[
        2, 0x4446, 0x4C54, 14, 0x6772, 0x656B, 26,
        4, 0, 0, 0xFFFF, 1, 0,
        4, 0, 0, 0xFFFF, 1, 1,
    ])
    var w := List[int].New(a)
    for x in [2, 0x6B65, 0x726E, 14, 0x6B65, 0x726E, 18 + 2 * n, 0, n] {
        try w.Push(x)
    }
    for i in 0..n {
        try w.Push(i)
    }
    for x in [0, 1, n - 1] {
        try w.Push(x)
    }
    return try Nest(a, &[1, 0], &[scripts, try Words(a, w[..]), try Nest(a, &[n], lookups)])
}

// ListedPairs is form 1 for the one left glyph; rights go up. The first value
// has a shift and an advance, the second one an advance that is not used.
ListedPairs(
    a: &Arena,
    left: int,
    pairs: [](g: int, shift: int, advance: int),
): OutOfMemory![]u8 from a {
    var w := List[int].New(a)
    for x in [1, 12, 0x5, 0x4, 1, 18, 1, 1, left, pairs.Len()] {
        try w.Push(x)
    }
    for p in pairs {
        for x in [p.g, p.shift, p.advance, 999] {
            try w.Push(x)
        }
    }
    return try Words(a, w[..])
}

FaceWith(a: &Arena, kern: []u8 into a, gpos: []u8 into a): Error!Face from a {
    var m := try BasicMaker(a)
    m.kern = kern
    m.gpos = gpos
    return try Face.Open(try m.File(), 0)
}

test "listed pairs move, others do not" (sys: &System) {
    a := sys.arena
    sub := ListedPairs(
        a,
        GlyphA,
        &[(g: GlyphX, shift: 7, advance: -30), (g: GlyphH, shift: 0, advance: 12)],
    ).Must()
    far := Join(a, &[Words(a, &[1, 2, 0, 12, 0, 0]).Must(), sub]).Must()
    for lookup in [Nest(a, &[2, 0, 1], &[sub]).Must(), Nest(a, &[9, 0, 1], &[far]).Must()] {
        f := FaceWith(a, "".AsBytes(), PairLookups(a, &[lookup]).Must()).Must()
        k := f.Kerning(a, text.Script.Latin).Must()
        Assert(k.Tables() == 1)
        x := k.Between(GlyphA, GlyphX)
        Assert(x.advance == -30 && x.shift == 7)
        Assert(k.Between(GlyphA, GlyphH).advance == 12)
        for pair in [
            (l: GlyphX, r: GlyphA),
            (l: GlyphA, r: GlyphO),
            (l: GlyphA, r: 0),
            (l: -1, r: 70000),
        ] {
            m := k.Between(pair.l, pair.r)
            Assert(m.advance == 0 && m.shift == 0)
        }
    }
}

test "classes stand for many glyphs" (sys: &System) {
    a := sys.arena
    // Left: glyphs 2 to 5, of which 4 is in class 1, and 5 in one that has no
    // values. Right: 7 is in class 2, 8 and 9 in class 1.
    sub := Words(a, &[
        2, 28, 0x4, 0, 38, 48, 2, 3,
        0, 0, -5, 0, -20, -40,
        2, 1, 2, 5, 0,
        1, 4, 2, 1, 2,
        2, 2, 7, 7, 2, 8, 9, 1,
    ]).Must()
    f := FaceWith(
        a,
        "".AsBytes(),
        PairLookups(a, &[Nest(a, &[2, 0, 1], &[sub]).Must()]).Must(),
    ).Must()
    k := f.Kerning(a, text.Script.Common).Must()
    cases := [
        (l: 4, r: 7, want: -40), (l: 4, r: 8, want: -20), (l: 4, r: 9, want: -20),
        (l: 4, r: 1, want: 0), (l: 2, r: 7, want: -5), (l: 3, r: 7, want: -5),
        (l: 2, r: 8, want: 0), (l: 5, r: 7, want: 0), (l: 5, r: 8, want: 0), (l: 1, r: 7, want: 0),
    ]
    for c in cases {
        Assert(k.Between(c.l, c.r).advance == c.want)
    }
}

test "a list of ranges numbers its glyphs" (sys: &System) {
    a := sys.arena
    // Left glyphs 2, 4 and 5 are numbers 0, 1 and 2, each with one pair.
    sub := Words(a, &[
        1, 16, 0x4, 0, 3, 32, 38, 44,
        2, 2, 2, 2, 0, 4, 5, 1,
        1, 9, -2, 1, 9, -4, 1, 9, -5,
    ]).Must()
    f := FaceWith(
        a,
        "".AsBytes(),
        PairLookups(a, &[Nest(a, &[2, 0, 1], &[sub]).Must()]).Must(),
    ).Must()
    k := f.Kerning(a, text.Script.Latin).Must()
    for c in [
        (l: 2, want: -2),
        (l: 3, want: 0),
        (l: 4, want: -4),
        (l: 5, want: -5),
        (l: 6, want: 0),
    ] {
        Assert(k.Between(c.l, 9).advance == c.want)
    }
}

test "tables of one lookup are tried in turn and lookups add up" (sys: &System) {
    a := sys.arena
    first := ListedPairs(a, GlyphA, &[(g: GlyphX, shift: 0, advance: -30)]).Must()
    second := ListedPairs(
        a,
        GlyphA,
        &[(g: GlyphX, shift: 0, advance: -900), (g: GlyphH, shift: 0, advance: -8)],
    ).Must()
    third := ListedPairs(a, GlyphA, &[(g: GlyphX, shift: 3, advance: -2)]).Must()
    gpos := PairLookups(
        a,
        &[Nest(a, &[2, 0, 2], &[first, second]).Must(), Nest(a, &[2, 0, 1], &[third]).Must()],
    ).Must()
    f := FaceWith(a, "".AsBytes(), gpos).Must()
    k := f.Kerning(a, text.Script.Cyrillic).Must()
    x := k.Between(GlyphA, GlyphX)
    Assert(k.Tables() == 3 && x.advance == -32 && x.shift == 3)
    Assert(k.Between(GlyphA, GlyphH).advance == -8)
    // Greek has a feature of its own.
    greek := f.Kerning(a, text.Script.Greek).Must()
    Assert(greek.Tables() == 1 && greek.Between(GlyphA, GlyphX).advance == -2)
}

test "the old table counts when the new one has no pairs" (sys: &System) {
    a := sys.arena
    pairs := [2, 0, 0, 0, GlyphX, GlyphA, 25, GlyphA, GlyphX, -30]
    var w := List[int].New(a)
    for x in [0, 1, 0, 6 + 2 * pairs.Len(), 1] {
        w.Push(x).Must()
    }
    for x in pairs {
        w.Push(x).Must()
    }
    windows_form := Words(a, w[..]).Must()
    w.Clear()
    for x in [1, 0, 0, 1, 0, 8 + 2 * pairs.Len(), 0, 0] {
        w.Push(x).Must()
    }
    for x in pairs {
        w.Push(x).Must()
    }
    apple_form := Words(a, w[..]).Must()
    sub := ListedPairs(a, GlyphA, &[(g: GlyphX, shift: 0, advance: -99)]).Must()
    for kern in [windows_form, apple_form] {
        f := FaceWith(a, kern, "".AsBytes()).Must()
        k := f.Kerning(a, text.Script.Latin).Must()
        Assert(k.Tables() == 1 && k.Between(GlyphA, GlyphX).advance == -30)
        Assert(k.Between(GlyphX, GlyphA).advance == 25 && k.Between(GlyphX, GlyphX).advance == 0)
        both := FaceWith(
            a,
            kern,
            PairLookups(a, &[Nest(a, &[2, 0, 1], &[sub]).Must()]).Must(),
        ).Must()
        Assert(both.Kerning(a, text.Script.Latin).Must().Between(GlyphA, GlyphX).advance == -99)
        // Its lookup is not one of pairs.
        other := FaceWith(
            a,
            kern,
            PairLookups(a, &[Nest(a, &[1, 0, 1], &[sub]).Must()]).Must(),
        ).Must()
        Assert(other.Kerning(a, text.Script.Latin).Must().Between(GlyphA, GlyphX).advance == -30)
    }
}

test "lists of the old table add up unless one replaces the others" (sys: &System) {
    a := sys.arena
    for replaces in [false, true] {
        // Two lists, and one of least distances that does not count.
        how := if replaces { 0x9 } else { 0x1 }
        kern := Words(a, &[
            0, 3,
            0, 20, 1, 1, 0, 0, 0, GlyphA, GlyphX, -30,
            0, 20, how, 1, 0, 0, 0, GlyphA, GlyphX, -5,
            0, 20, 3, 1, 0, 0, 0, GlyphA, GlyphX, -500,
        ]).Must()
        f := FaceWith(a, kern, "".AsBytes()).Must()
        k := f.Kerning(a, text.Script.Latin).Must()
        Assert(k.Tables() == 2)
        Assert(k.Between(GlyphA, GlyphX).advance == (if replaces { -5 } else { -35 }))
    }
}
