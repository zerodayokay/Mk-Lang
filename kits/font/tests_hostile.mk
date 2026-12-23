// Why: a font file comes from anywhere, and a reader that trusts one number
// in it reads outside the file or never ends.
//
// What: files cut at every byte, every byte changed, and fonts built to nest,
// to overlap and to count too high. fuzz_font goes on from there.
//
// How: Exercise uses everything a program could ask of a font. It must come
// back with an answer or a named error, never with a panic.

import std.math
import std.testing
import std.text

// Exercise calls the whole reader on data and counts the glyphs that drew.
Exercise(a: &Arena, data: []u8): Error!int {
    var drawn := 0
    n := try Faces(data)
    for i in 0..math.Min(n, 3) {
        f := try Face.Open(data, i)
        for v in [Feature.Color, Feature.MarkPositions, Feature.Variations] {
            _ = f.LeavesOut(v)
        }
        for c in ['x', 'A', '\u{c0}', '\u{f041}', '\u{ffff}', '\u{10ffff}'] {
            if g := f.Glyph(c) {
                Assert(g > 0 && g < f.Count())
            }
        }
        for script in [text.Script.Latin, text.Script.Greek] {
            k := f.Kerning(a, script) else continue
            for l in 0..12 {
                for r in 0..12 {
                    _ = k.Between(l, r)
                }
            }
        }
        rows := f.RowFit(a, 13.0) else { Zero[RowFit]() }
        for g in 0..math.Min(f.Count(), 40) {
            var work := try a.Sub()
            defer work.Free()
            _ = f.Advance(g) else { 0 }
            o := f.Outline(&work, g) else continue
            Assert(o.points.Len() <= MaxPoints)
            for shape in [o, try o.Fit(&work, &rows)] {
                d := Drawing(size: 13.0, x: 0.25, y: 0.0)
                box := shape.Box(&d) else continue
                // A glyph can span the whole range of coordinates.
                Assert(box.width * box.height <= MaxPixels)
                part := Box(
                    left: box.left,
                    top: box.top,
                    width: math.Min(box.width, 300),
                    height: math.Min(box.height, 300),
                )
                out := try work.Slice[u8](part.width * part.height)
                try shape.Draw(&work, &d, part, mut out[..], part.width)
                drawn += 1
            }
        }
        faces := [f]
        _ = SetLine(a, &faces, "xA o\u{c0}\u{5d0}x\u{300}", 13.0, text.Direction.Auto) else continue
    }
    return drawn
}

// Survives is Exercise with any named error allowed.
Survives(a: &Arena, data: []u8): int {
    var work := a.Sub().Must()
    defer work.Free()
    return Exercise(&work, data) else { -1 }
}

// Rich is a file with every table this kit reads.
Rich(a: &Arena): OutOfMemory![]u8 from a {
    var m := try BasicMaker(a)
    sub := try ListedPairs(a, GlyphA, &[(g: GlyphX, shift: 7, advance: -30)])
    m.gpos = try PairLookups(a, &[try Nest(a, &[2, 0, 1], &[sub])])
    m.kern = try Words(a, &[0, 1, 0, 20, 1, 1, 0, 0, 0, GlyphA, GlyphX, -100])
    return try m.File()
}

test "a sound font draws, and one cut anywhere is refused or draws" (sys: &System) {
    a := sys.arena
    data := Rich(a).Must()
    Assert(Survives(a, data) == 2 * BasicGlyphs)
    for n in 0..data.Len() {
        _ = Survives(a, data[..n])
    }
    Assert(Survives(a, data[..11]) == -1)
}

test "any byte can be wrong" (sys: &System) {
    a := sys.arena
    data := Rich(a).Must()
    bad := a.Slice[u8](data.Len()).Must()
    bad.CopyFrom(data)
    for i in 0..data.Len() {
        for v in [0, 1, 0x7F, 0x80, 0xFF] {
            bad[i] = Cast[u8](v)
            _ = Survives(a, bad[..])
        }
        bad[i] = data[i]
    }
}

test "parts of parts end" (sys: &System) {
    a := sys.arena
    // A glyph that is its own part.
    var m := BasicMaker(a).Must()
    m.Add(500, Words(a, &[-1, 0, 0, 0, 0, 0x0003, BasicGlyphs, 0, 0]).Must()).Must()
    // Each level has 8 of the one below: 8 to the power of levels in all.
    for i in 0..7 {
        var w := List[int].New(a)
        for x in [-1, 0, 0, 0, 0] {
            w.Push(x).Must()
        }
        below := if i == 0 { GlyphX } else { BasicGlyphs + i }
        for k in 0..8 {
            for x in [if k < 7 { 0x0023 } else { 0x0003 }, below, 1, 1] {
                w.Push(x).Must()
            }
        }
        m.Add(500, Words(a, w[..]).Must()).Must()
    }
    f := Face.Open(m.File().Must(), 0).Must()
    Assert(OutlineFault(a, &f, BasicGlyphs) == "large")
    Assert(OutlineFault(a, &f, BasicGlyphs + 3) == "")
    Assert(OutlineFault(a, &f, BasicGlyphs + 7) == "large")
    // One part on each level.
    var deep := BasicMaker(a).Must()
    for i in 0..9 {
        below := if i == 0 { GlyphX } else { BasicGlyphs + i - 1 }
        deep.Add(500, Words(a, &[-1, 0, 0, 0, 0, 0x0003, below, 0, 0]).Must()).Must()
    }
    g := Face.Open(deep.File().Must(), 0).Must()
    Assert(OutlineFault(a, &g, BasicGlyphs + 7) == "")
    Assert(OutlineFault(a, &g, BasicGlyphs + 8) == "large")
}

test "points are counted over all parts" (sys: &System) {
    a := sys.arena
    var m := BasicMaker(a).Must()
    m.long_loca = true
    // 20000 points that take less than 200 bytes, as part three and four times.
    var glyph := List[u8].New(a)
    for x in [0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0x4E, 0x1F, 0, 0] {
        glyph.Push(Cast[u8](x)).Must()
    }
    var left := 20000
    for left > 0 {
        n := math.Min(left, 256)
        glyph.Push(Cast[u8](OnCurve | Repeat | SameX | SameY)).Must()
        glyph.Push(Cast[u8](n - 1)).Must()
        left -= n
    }
    m.Add(500, glyph.Done()[..]).Must()
    for parts in [3, 4] {
        var w := List[int].New(a)
        for x in [-1, 0, 0, 0, 0] {
            w.Push(x).Must()
        }
        for i in 0..parts {
            for x in [if i + 1 < parts { 0x0023 } else { 0x0003 }, BasicGlyphs, 0, 0] {
                w.Push(x).Must()
            }
        }
        m.Add(500, Words(a, w[..]).Must()).Must()
    }
    f := Face.Open(m.File().Must(), 0).Must()
    Assert(f.Outline(a, BasicGlyphs + 1).Must().points.Len() == 60000)
    Assert(OutlineFault(a, &f, BasicGlyphs + 2) == "large")
}

test "flags and ends that do not fit together are refused" (sys: &System) {
    a := sys.arena
    var m := BasicMaker(a).Must()
    square := [At(0, 0), At(0, 9), At(9, 9), At(9, 0)]
    m.Add(500, Simple(a, &square, &[3, 1]).Must()).Must()
    // Three points, and one flag for five.
    all := OnCurve | Repeat | SameX | SameY
    m.Add(500, Words(a, &[1, 0, 0, 0, 0, 2, 0, all << 8 | 4]).Must()).Must()
    m.Add(500, Words(a, &[1, 0, 0, 0, 0, 2, 0, all << 8 | 2]).Must()).Must()
    f := Face.Open(m.File().Must(), 0).Must()
    Assert(OutlineFault(a, &f, BasicGlyphs) == "bad")
    Assert(OutlineFault(a, &f, BasicGlyphs + 1) == "bad")
    Assert(OutlineFault(a, &f, BasicGlyphs + 2) == "")
}

test "counts that no file can have are refused at once" (sys: &System) {
    a := sys.arena
    var m := BasicMaker(a).Must()
    // 32767 contours, a last point of 65535 and no points.
    m.Add(500, Words(a, &[0x7FFF, 0, 0, 0, 0, 0, 0]).Must()).Must()
    m.Add(500, Words(a, &[1, 0, 0, 0, 0, 0xFFFF, 0, 0]).Must()).Must()
    m.Add(500, Words(a, &[2, 0, 0, 0, 0, 9, 4, 0, 0]).Must()).Must()
    m.map = Join(
        a,
        &[Words(a, &[0, 1, 3, 10, 0, 12, 12, 0, 0, 16, 0, 0, 0xFFFF, 0xFFFF]).Must()],
    ).Must()
    f := Face.Open(m.File().Must(), 0).Must()
    for i in 0..3 {
        Assert(OutlineFault(a, &f, BasicGlyphs + i) != "")
    }
    Assert(f.Glyph('x').IsNone())
}

test "lookups that share bytes are counted" (sys: &System) {
    a := sys.arena
    // 3000 lookups that are one place in the file, each with 60000 tables.
    var w := List[int].New(a)
    for x in [1, 0, 10, 30, 6060, 1, 0x4446, 0x4C54, 8, 4, 0, 0, 0xFFFF, 1, 0] {
        w.Push(x).Must()
    }
    for x in [1, 0x6B65, 0x726E, 8, 0, 3000] {
        w.Push(x).Must()
    }
    for i in 0..3000 {
        w.Push(i).Must()
    }
    for w.Len() < 3030 {
        w.Push(0).Must()
    }
    w.Push(3000).Must()
    for _ in 0..3000 {
        w.Push(6002).Must()
    }
    for x in [1, 0, 60000] {
        w.Push(x).Must()
    }
    for _ in 0..60000 {
        w.Push(0).Must()
    }
    f := FaceWith(a, "".AsBytes(), Words(a, w[..]).Must()).Must()
    _ = f.Kerning(a, text.Script.Latin) else e {
        Assert(Fault(e) == "large")
        return
    }
    Assert(false)
}

FontHistory(sys: &System, data: []u8) {
    _ = Survives(sys.arena, data)
}

test "fuzz_font" (sys: &System) {
    testing.FuzzSys(sys, FontHistory)
}
