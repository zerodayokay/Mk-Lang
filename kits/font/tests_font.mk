// Why: every number a font gives must be the one in its file, and every form
// of the format must give the same.
//
// What: headers, metrics, maps of characters, widths, outlines, composites.
//
// How: fonts from tests_make.mk, changed at one place for each test.

import std.math

// Swapped is d with the 16-bit number at at replaced.
Swapped(a: &Arena, d: []u8, at: int, x: int): OutOfMemory![]u8 from a {
    out := try a.Slice[u8](d.Len())
    out.CopyFrom(d)
    out[at] = Trunc[u8](x >> 8)
    out[at + 1] = Trunc[u8](x)
    return out[..]
}

// Extents of an outline: left, foot, right, top.
Edges4(o: &Outline): [4]f64 {
    var e: [4]f64 = [math.Inf, math.Inf, -math.Inf, -math.Inf]
    for p in o.points {
        e[0] = math.Min(e[0], p.x)
        e[1] = math.Min(e[1], p.y)
        e[2] = math.Max(e[2], p.x)
        e[3] = math.Max(e[3], p.y)
    }
    return e
}

IsAt(o: &Outline, x0: f64, y0: f64, x1: f64, y1: f64): bool {
    e := Edges4(o)
    return e[0] == x0 && e[1] == y0 && e[2] == x1 && e[3] == y1
}

// Fault is a short name for a way to fail.
Fault(e: Error): str {
    return match e {
        BadFont(..) { "bad" }
        Unsupported(..) { "unsupported" }
        TooLarge { "large" }
        OutOfMemory { "memory" }
    }
}

// OpenFault is how opening a font fails, or "".
OpenFault(data: []u8, index: int): str {
    _ = Face.Open(data, index) else e return Fault(e)
    return ""
}

OutlineFault(a: &Arena, f: &Face, glyph: int): str {
    _ = f.Outline(a, glyph) else e return Fault(e)
    return ""
}

test "a font opens and gives its numbers" (sys: &System) {
    a := sys.arena
    data := Basic(a).Must()
    Assert(Faces(data).Must() == 1)
    f := Face.Open(data, 0).Must()
    Assert(f.units == 1000 && f.Count() == BasicGlyphs)
    Assert(f.metrics.ascent == 900 && f.metrics.descent == -250 && f.metrics.gap == 30)
    Assert(f.metrics.x_height == 0 && f.metrics.cap_height == 0)
    Assert(f.Advance(GlyphSpace).Must() == 250 && f.Advance(GlyphH).Must() == 700)
    Assert(f.Glyph('A').Must() == GlyphA && f.Glyph('x').Must() == GlyphX)
    Assert(f.Glyph('\u{c0}').Must() == GlyphAgrave)
    for c in ['B', '\u{0}', '\u{ffff}', '\u{10ffff}'] {
        Assert(f.Glyph(c).IsNone())
    }
    for wrong in [-1, BasicGlyphs, 1 << 40] {
        Assert(OutlineFault(a, &f, wrong) == "bad")
        _ = f.Advance(wrong) else continue
        Assert(false)
    }
    Assert(f.LeavesOut(Feature.Substitution) == false)
}

test "outlines have the points of the file" (sys: &System) {
    a := sys.arena
    f := Face.Open(Basic(a).Must(), 0).Must()
    Assert(f.Outline(a, GlyphSpace).Must().points.Len() == 0)
    x := f.Outline(a, GlyphX).Must()
    Assert(x.units == 1000 && x.points.Len() == 4 && x.ends.Len() == 1 && x.ends[0] == 4)
    Assert(IsAt(&x, 50.0, 0.0, 500.0, 500.0))
    letter := f.Outline(a, GlyphA).Must()
    Assert(letter.points[1].x == 320.0 && letter.points[1].y == 700.0 && letter.points[1].on)
}

test "a composite glyph moves and scales its parts" (sys: &System) {
    a := sys.arena
    f := Face.Open(Basic(a).Must(), 0).Must()
    o := f.Outline(a, GlyphAgrave).Must()
    Assert(o.points.Len() == 7 && o.ends.Len() == 2 && o.ends[0] == 3 && o.ends[1] == 7)
    accent := Outline(units: 1000, points: o.points[3..], ends: o.ends)
    Assert(IsAt(&accent, 270.0, 750.0, 370.0, 850.0))

    // Each case: flags, arguments and scales, then the box that comes out of
    // the box from 0 to 100 by 0 to 200.
    cases := [
        (words: [0x000B, 10, -20, 0x2000, 0, 0, 0], box: [10.0, -20.0, 60.0, 80.0]),
        (words: [0x0043, 10, 0, 0x2000, 0x6000, 0, 0], box: [10.0, 0.0, 60.0, 300.0]),
        // A quarter turn: x becomes y, y becomes -x.
        (words: [0x0083, 0, 0, 0, 0x4000, -0x4000, 0], box: [-200.0, 0.0, 0.0, 100.0]),
        // The offset is scaled only when the glyph says so.
        (words: [0x080B, 10, -20, 0x2000, 0, 0, 0], box: [5.0, -10.0, 55.0, 90.0]),
    ]
    for c in cases {
        var m := BasicMaker(a).Must()
        m.Add(500, BoxGlyph(a, 0, 0, 100, 200).Must()).Must()
        part := m.glyphs.Len() - 1
        w := c.words
        glyph := Words(
            a,
            &[-1, Cast[int](c.box[0]), 0, 0, 0, w[0], part, w[1], w[2], w[3], w[4], w[5], w[6]],
        ).Must()
        m.Add(500, glyph).Must()
        g := Face.Open(m.File().Must(), 0).Must()
        got := g.Outline(a, part + 1).Must()
        Assert(IsAt(&got, c.box[0], c.box[1], c.box[2], c.box[3]))
    }
}

test "a part can hang on a point" (sys: &System) {
    a := sys.arena
    var m := BasicMaker(a).Must()
    // Point 0 of the accent, its lower left corner, goes to the top of the A.
    m.Add(
        640,
        Words(a, &[-1, 20, 0, 0, 0, 0x0023, GlyphA, 0, 0, 0x0000, GlyphAccent, 0x0100]).Must(),
    ).Must()
    f := Face.Open(m.File().Must(), 0).Must()
    o := f.Outline(a, BasicGlyphs).Must()
    Assert(o.points[3].x == 320.0 && o.points[3].y == 700.0 && o.points[5].x == 420.0)
    // A point that is not there.
    m.Add(
        640,
        Words(a, &[-1, 20, 0, 0, 0, 0x0023, GlyphA, 0, 0, 0x0000, GlyphAccent, 0x0300]).Must(),
    ).Must()
    g := Face.Open(m.File().Must(), 0).Must()
    Assert(OutlineFault(a, &g, BasicGlyphs + 1) == "bad")
}

test "short and repeated points read as long ones" (sys: &System) {
    a := sys.arena
    var dots := List[Dot].New(a)
    for i in 0..300 {
        dots.Push(Dot(x: i * 7 % 900, y: if i % 5 == 0 { i } else { 0 }, on: i % 3 != 0)).Must()
    }
    for i in 0..300 {
        dots.Push(At(1000 + 300 * (i % 2), 40)).Must()
    }
    ends := [299, 599]
    var m := BasicMaker(a).Must()
    m.long_loca = true
    m.Add(500, Simple(a, dots[..], &ends).Must()).Must()
    m.Add(500, Packed(a, dots[..], &ends).Must()).Must()
    Assert(m.glyphs[BasicGlyphs + 1].Len() < m.glyphs[BasicGlyphs].Len() / 2)
    f := Face.Open(m.File().Must(), 0).Must()
    x := f.Outline(a, BasicGlyphs).Must()
    y := f.Outline(a, BasicGlyphs + 1).Must()
    Assert(x.points.Len() == 600 && y.points.Len() == 600)
    for i, d in dots {
        for p in [x.points[i], y.points[i]] {
            Assert(p.x == Cast[f64](d.x) && p.y == Cast[f64](d.y) && p.on == d.on)
        }
    }
}

test "the width table says where an outline starts" (sys: &System) {
    a := sys.arena
    var m := BasicMaker(a).Must()
    m.widths[GlyphX].bearing = 70
    f := Face.Open(m.File().Must(), 0).Must()
    o := f.Outline(a, GlyphX).Must()
    Assert(IsAt(&o, 70.0, 0.0, 520.0, 500.0))
    // A composite starts where its own number says, or where its part does.
    for own in [false, true] {
        m = BasicMaker(a).Must()
        flags := if own { 0x0203 } else { 0x0003 }
        m.Add(550, Words(a, &[-1, 50, 0, 500, 500, flags, GlyphX, 0, 0]).Must()).Must()
        m.widths[BasicGlyphs].bearing = 90
        m.widths[GlyphX].bearing = 70
        g := Face.Open(m.File().Must(), 0).Must()
        p := g.Outline(a, BasicGlyphs).Must()
        left := if own { 70.0 } else { 90.0 }
        Assert(IsAt(&p, left, 0.0, left + 450.0, 500.0))
    }
}

test "each form of character map finds the same glyphs" (sys: &System) {
    a := sys.arena
    xs := [Given('A', GlyphA), Given('x', GlyphX), Given('\u{1f600}', GlyphO)]
    // Form 6 holds a run of neighbours: x, y and p would not fit one.
    six := Words(a, &[0, 1, 0, 3, 0, 12, 6, 16, 0, 0x41, 3, GlyphA, 0, GlyphX]).Must()
    // Form 4 through a list of glyphs: the range A to C, delta 1.
    listed := Words(a, &[
        0, 1, 3, 1, 0, 12, 4, 38, 0, 4, 0, 0, 0, 0x43, 0xFFFF, 0, 0x41, 0xFFFF,
        1, 1, 4, 0, GlyphA - 1, 0, GlyphX - 1,
    ]).Must()
    cases := [
        (map: Map4(a, 3, 1, xs[..2]).Must(), a: 'A', x: 'x'),
        (map: Map4(a, 0, 3, xs[..2]).Must(), a: 'A', x: 'x'),
        (map: Map12(a, &xs).Must(), a: 'A', x: 'x'),
        (map: six, a: 'A', x: 'C'),
        (map: listed, a: 'A', x: 'C'),
        // A symbol font has its characters at U+F000 too.
        (map: Map4(a, 3, 0, &[CharGlyph(c: 0xF041, g: GlyphA), CharGlyph(c: 0xF078, g: GlyphX)]).Must(), a: 'A', x: 'x'),
    ]
    for c in cases {
        var m := BasicMaker(a).Must()
        m.map = c.map
        f := Face.Open(m.File().Must(), 0).Must()
        Assert(f.Glyph(c.a).Must() == GlyphA && f.Glyph(c.x).Must() == GlyphX)
        Assert(f.Glyph('B').IsNone() && f.Glyph('@').IsNone())
    }
    var m := BasicMaker(a).Must()
    m.map = Map12(a, &xs).Must()
    f := Face.Open(m.File().Must(), 0).Must()
    Assert(f.Glyph('\u{1f600}').Must() == GlyphO && f.Glyph('\u{1f601}').IsNone())
    // A table of an unknown kind alone is named, not guessed at.
    m.map = Map4(a, 1, 0, xs[..2]).Must()
    Assert(match Face.Open(m.File().Must(), 0) {
        err(Unsupported(what)) { what == Feature.CharacterMap }
        _ { false }
    })
}

// Moved is a font whose tables are by bytes further on, for a place in a
// collection: its offsets count from the start of the whole file.
Moved(a: &Arena, one: []u8, by: int): OutOfMemory![]u8 from a {
    var out := try Join(a, &[one])
    for i in 0..int(one[5]) {
        at := 12 + 16 * i + 10
        out = try Swapped(a, out, at, (int(one[at]) << 8 | int(one[at + 1])) + by)
    }
    return out
}

test "a collection holds several fonts" (sys: &System) {
    a := sys.arena
    var m := BasicMaker(a).Must()
    one := m.File().Must()
    m.widths[GlyphH].advance = 777
    other := m.File().Must()
    head := Words(a, &[0x7474, 0x6366, 1, 0, 0, 2, 0, 20, 0, 20 + one.Len()]).Must()
    data := Join(
        a,
        &[head, Moved(a, one, 20).Must(), Moved(a, other, 20 + one.Len()).Must()],
    ).Must()
    Assert(Faces(data).Must() == 2)
    for i, width in [700, 777] {
        f := Face.Open(data, i).Must()
        Assert(f.Count() == BasicGlyphs && f.Advance(GlyphH).Must() == width)
    }
    Assert(OpenFault(data, 2) == "bad" && OpenFault(data, -1) == "bad")
    Assert(OpenFault(one, 1) == "bad")
    // No font at all, and more than the file has room for.
    for n in [0, 0x7FFF] {
        Assert(OpenFault(Swapped(a, data, 10, n).Must(), 0) == "bad")
    }
}

test "line metrics come from the table the font names" (sys: &System) {
    a := sys.arena
    data := Basic(a).Must()
    // hhea at zero: OS/2 has the word, first its own line, then its limits.
    var os2: [48]int = [0; 48]
    os2[0] = 4
    os2[13] = 50
    os2[14] = 300
    os2[34] = 810
    os2[35] = -190
    os2[36] = 90
    os2[37] = 1000
    os2[38] = 300
    os2[43] = 480
    os2[44] = 690
    for asks in [false, true] {
        os2[31] = if asks { 0x80 } else { 0 }
        with := WithTable(a, data, "OS/2", Words(a, &os2).Must()).Must()
        m := Face.Open(with, 0).Must().metrics
        Assert(m.ascent == (if asks { 810 } else { 900 }) && m.descent == (if asks { -190 } else { -250 }))
        Assert(m.gap == (if asks { 90 } else { 30 }) && m.x_height == 480 && m.cap_height == 690)
        Assert(m.strikeout_size == 50 && m.strikeout == 275)
    }
}

// WithTable is the file with one more table.
WithTable(
    a: &Arena,
    data: []u8 into a,
    tag: str into a,
    d: []u8 into a,
): OutOfMemory![]u8 from a {
    var tables := List[Named].New(a)
    try tables.Push(Named(tag, d))
    for i in 0..int(data[5]) {
        at := 12 + 16 * i
        from_ := int(data[at + 9]) << 16 | int(data[at + 10]) << 8 | int(data[at + 11])
        size := int(data[at + 13]) << 16 | int(data[at + 14]) << 8 | int(data[at + 15])
        name := str.From(data[at..at + 4]).Must()
        try tables.Push(Named(tag: name, d: data[from_..from_ + size]))
    }
    return try Collect(a, tables[..])
}

// TableAt is where a table starts in a file with one font.
TableAt(data: []u8, tag: str): int {
    for i in 0..int(data[5]) {
        at := 12 + 16 * i
        if str.From(data[at..at + 4]).Must() == tag {
            return int(data[at + 9]) << 16 | int(data[at + 10]) << 8 | int(data[at + 11])
        }
    }
    Assert(false)
    return 0
}

test "glyphs behind the last width have that width" (sys: &System) {
    a := sys.arena
    data := Basic(a).Must()
    // Three widths, then a bearing for each glyph from the fourth on.
    short := Swapped(a, data, TableAt(data, "hhea") + 34, 3).Must()
    bearing := TableAt(data, "hmtx") + 12 + 2 * (GlyphH - 3)
    f := Face.Open(Swapped(a, short, bearing, 33).Must(), 0).Must()
    Assert(f.Advance(GlyphSpace).Must() == 250)
    for g in [GlyphX, GlyphO, GlyphH, GlyphD] {
        Assert(f.Advance(g).Must() == 550)
    }
    o := f.Outline(a, GlyphH).Must()
    Assert(IsAt(&o, 33.0, 0.0, 573.0, 700.0))
}

test "a header with impossible numbers is refused" (sys: &System) {
    a := sys.arena
    data := Basic(a).Must()
    head := TableAt(data, "head")
    for units in [0, 15, 16385] {
        Assert(OpenFault(Swapped(a, data, head + 18, units).Must(), 0) == "bad")
    }
    Assert(OpenFault(Swapped(a, data, head + 12, 0).Must(), 0) == "bad")
    Assert(OpenFault(Swapped(a, data, head + 50, 2).Must(), 0) == "bad")
    hhea := TableAt(data, "hhea")
    for widths in [0, BasicGlyphs + 1] {
        Assert(OpenFault(Swapped(a, data, hhea + 34, widths).Must(), 0) == "bad")
    }
    Assert(OpenFault(Swapped(a, data, TableAt(data, "maxp") + 4, 0).Must(), 0) == "bad")
    // A font of cubic outlines, and one that is packed.
    cubic := Collect(a, &[Named(tag: "CFF ", d: "outlines".AsBytes())]).Must()
    Assert(OpenFault(cubic, 0) == "unsupported")
    Assert(OpenFault("wOF2............".AsBytes(), 0) == "unsupported")
    Assert(OpenFault(
        "%PDF-1.7........".AsBytes(),
        0,
    ) == "bad" && OpenFault("".AsBytes(), 0) == "bad")
}

test "a contour is the same from any of its points" (sys: &System) {
    a := sys.arena
    ring := [At(0, 0), Off(0, 400), At(200, 500), Off(400, 400), Off(400, 0), At(300, -50)]
    var m := BasicMaker(a).Must()
    for start in 0..ring.Len() {
        var dots := List[Dot].New(a)
        for i in 0..ring.Len() {
            dots.Push(ring[(start + i) % ring.Len()]).Must()
        }
        m.Add(500, Simple(a, dots[..], &[ring.Len() - 1]).Must()).Must()
    }
    f := Face.Open(m.File().Must(), 0).Must()
    first := f.Outline(a, BasicGlyphs).Must()
    for start in 0..ring.Len() {
        o := f.Outline(a, BasicGlyphs + start).Must()
        var n := 0
        var before: ?Point = none
        var begin: ?Point = none
        for s in o.Segments() {
            if p := before {
                Assert(p.x == s.a.x && p.y == s.a.y)
            } else {
                begin = some(s.a)
            }
            Assert(s.a.on && s.c.on)
            // The way back may be a line without a length.
            n += if s.line && s.a.x == s.c.x && s.a.y == s.c.y { 0 } else { 1 }
            before = some(s.c)
        }
        Assert(n == 4 && before.Must().x == begin.Must().x && before.Must().y == begin.Must().y)
        Assert(math.Abs(Area(&o) - Area(&first)) < 1.0e-6)
    }
}
