// Why: coverage is an area, so it has one right answer for every pixel.
//
// What: boxes, slopes and curves at whole and broken places, cut drawings,
// fitted rows, contrast.
//
// How: boxes have shares of a pixel that are plain products. For any other
// shape the areas of all pixels must add up to the area of the outline, which
// a formula gives, and a glyph drawn in two halves must be the glyph.

import std.math

// Drawn is an outline's pixels without a gap between the rows.
Drawn(a: &Arena, o: &Outline, d: &Drawing): Error!(box: Box, px: []u8) from a {
    box := try o.Box(d)
    px := try a.Slice[u8](box.width * box.height)
    try o.Draw(a, d, box, mut px[..], box.width)
    return (box, px: px[..])
}

BoxFault(o: &Outline, size: f64): str {
    _ = o.Box(&Drawing(size, x: 0.0, y: 0.0)) else e return Fault(e)
    return ""
}

// Area is what the segments enclose, in square units.
Area(o: &Outline): f64 {
    var sum := 0.0
    for s in o.Segments() {
        sum += (s.a.x * s.c.y - s.c.x * s.a.y) / 2.0
        if !s.line {
            // A curve and its chord enclose two thirds of its triangle.
            sum += ((s.b.x - s.a.x) * (s.c.y - s.a.y) - (s.c.x - s.a.x) * (s.b.y - s.a.y)) / 3.0
        }
    }
    return math.Abs(sum)
}

test "a box covers the share of each pixel it takes" (sys: &System) {
    a := sys.arena
    f := Face.Open(Basic(a).Must(), 0).Must()
    x := f.Outline(a, GlyphX).Must()
    // 0.5 to 5 pixels wide and 0 to 5 high, the pen in the corner.
    (box, px) := Drawn(a, &x, &Drawing(size: 10.0, x: 0.0, y: 0.0)).Must()
    Assert(box.left == 0 && box.top == -5 && box.width == 5 && box.height == 5)
    for row in 0..5 {
        Assert(px[row * 5] == 128)
        for i in 1..5 {
            Assert(px[row * 5 + i] == 255)
        }
    }
    // A quarter pixel to the right and half a pixel down.
    (box: moved, px: py) := Drawn(a, &x, &Drawing(size: 10.0, x: 0.25, y: 0.5)).Must()
    Assert(moved.left == 0 && moved.top == -5 && moved.width == 6 && moved.height == 6)
    Assert(py[0] == 32 && py[1] == 128 && py[5] == 32)
    Assert(py[6] == 64 && py[7] == 255 && py[11] == 64)
    Assert(py[30] == 32 && py[31] == 128)
}

test "a flat slope gives each pixel its own share" (sys: &System) {
    a := sys.arena
    var m := BasicMaker(a).Must()
    m.Add(500, Simple(a, &[At(0, 0), At(1000, 100), At(1000, 0)], &[2]).Must()).Must()
    f := Face.Open(m.File().Must(), 0).Must()
    o := f.Outline(a, BasicGlyphs).Must()
    // Ten pixels wide and one high, from 0.3 on.
    (box, px) := Drawn(a, &o, &Drawing(size: 10.0, x: 0.3, y: 0.0)).Must()
    Assert(box.width == 11 && box.height == 1)
    for i, v in px {
        x := Cast[f64](i)
        want := if i == 0 { 0.0245 } else if i == 10 { 0.2955 } else { (x + 0.2) / 10.0 }
        Assert(math.Abs(Cast[f64](v) - want * 255.0) < 0.51)
    }
}

test "the pixels add up to the area" (sys: &System) {
    a := sys.arena
    f := Face.Open(Basic(a).Must(), 0).Must()
    for g in [GlyphO, GlyphA, GlyphAgrave, GlyphP] {
        o := f.Outline(a, g).Must()
        for size in [7.0, 11.0, 13.5, 16.0, 40.0, 200.0] {
            for at in [0.0, 0.25, 0.6] {
                (box, px) := Drawn(a, &o, &Drawing(size, x: at, y: at / 2.0)).Must()
                var sum := 0.0
                for v in px {
                    sum += Cast[f64](v) / 255.0
                }
                want := Area(&o) * (size / 1000.0) * (size / 1000.0)
                // Each pixel is rounded by at most half a step, and a curve
                // stays within a hundredth of a pixel of its lines.
                round := Cast[f64](box.width + box.height) * 2.0 * (0.5 / 255.0 + 0.01)
                Assert(math.Abs(sum - want) <= round)
            }
        }
    }
}

test "a contour inside another cuts a hole whatever its start" (sys: &System) {
    a := sys.arena
    var m := BasicMaker(a).Must()
    m.Add(500, Simple(
        a,
        &[
            At(0, 0), At(0, 400), At(400, 400), At(400, 0),
            At(100, 100), At(300, 100), At(300, 300), At(100, 300),
        ],
        &[3, 7],
    ).Must()).Must()
    f := Face.Open(m.File().Must(), 0).Must()
    o := f.Outline(a, BasicGlyphs).Must()
    (box, px) := Drawn(a, &o, &Drawing(size: 10.0, x: 0.0, y: 0.0)).Must()
    Assert(box.width == 4 && box.height == 4)
    for i, v in px {
        hole := i / 4 >= 1 && i / 4 < 3 && i % 4 >= 1 && i % 4 < 3
        Assert(v == (if hole { 0 } else { 255 }))
    }
}

test "a drawing cut into parts is the drawing" (sys: &System) {
    a := sys.arena
    f := Face.Open(Basic(a).Must(), 0).Must()
    for g in [GlyphO, GlyphA] {
        o := f.Outline(a, g).Must()
        d := Drawing(size: 37.0, x: 0.3, y: 0.7)
        (box: whole, px) := Drawn(a, &o, &d).Must()
        // One pixel more on every side, in parts of 5 by 7 with wide rows.
        for top in 0..(whole.height + 2) / 7 + 1 {
            for left in 0..(whole.width + 2) / 5 + 1 {
                part := Box(
                    left: whole.left - 1 + 5 * left,
                    top: whole.top - 1 + 7 * top,
                    width: 5,
                    height: 7,
                )
                var out := a.Slice[u8](9 * 7).Must()
                for i in 0..out.Len() {
                    out[i] = 77
                }
                o.Draw(a, &d, part, mut out[..], 9).Must()
                for row in 0..7 {
                    for i in 0..9 {
                        x := part.left - whole.left + i
                        y := part.top - whole.top + row
                        want := if i >= 5 {
                            77
                        } else if x < 0 || y < 0 || x >= whole.width || y >= whole.height {
                            0
                        } else {
                            int(px[y * whole.width + x])
                        }
                        got := int(out[row * 9 + i])
                        Assert(got - want <= 1 && want - got <= 1 && (i < 5 || got == 77))
                    }
                }
            }
        }
    }
}

test "a drawing without a sensible size is refused" (sys: &System) {
    a := sys.arena
    f := Face.Open(Basic(a).Must(), 0).Must()
    o := f.Outline(a, GlyphA).Must()
    for size in [0.0, -1.0, math.Nan, math.Inf, 1.0e5, 1.0e300] {
        Assert(BoxFault(&o, size) == "large")
    }
    // An outline without pixels has an empty box, and nothing is written.
    space := f.Outline(a, GlyphSpace).Must()
    d := Drawing(size: 10.0, x: 0.0, y: 0.0)
    box := space.Box(&d).Must()
    Assert(box.width == 0 && box.height == 0)
    var none_: [0]u8 = []
    space.Draw(a, &d, box, mut none_[..], 0).Must()
}

test "fitted letters fill whole rows" (sys: &System) {
    a := sys.arena
    f := Face.Open(Basic(a).Must(), 0).Must()
    for size in [9.0, 11.0, 12.0, 13.0, 14.5, 16.0, 16.25, 19.5, 21.0, 22.75] {
        rows := f.RowFit(a, size).Must()
        d := Drawing(size, x: 0.0, y: 0.0)
        var tops: [3]int = [0; 3]
        for i, g in [GlyphX, GlyphO, GlyphH] {
            o := f.Outline(a, g).Must().Fit(a, &rows).Must()
            (box, px) := Drawn(a, &o, &d).Must()
            tops[i] = box.top
            // Both ends of the letter lie on rows: no row is half full, and
            // the round letter stands on the line like the others.
            Assert(box.top + box.height == 0)
            middle := box.width / 2
            for row in 0..box.height {
                Assert(px[row * box.width + middle] >= (if g == GlyphO { 190 } else { 255 }))
            }
        }
        Assert(tops[0] == tops[1] && tops[2] < tops[0])
        // The letter keeps its place across.
        plain_box := f.Outline(a, GlyphH).Must().Box(&d).Must()
        fitted := f.Outline(a, GlyphH).Must().Fit(a, &rows).Must().Box(&d).Must()
        Assert(plain_box.left == fitted.left && plain_box.width == fitted.width)
    }
}

test "a bar gets whole rows wherever it is" (sys: &System) {
    a := sys.arena
    var m := BasicMaker(a).Must()
    for y in [180, 251, 322, 410] {
        m.Add(500, BoxGlyph(a, 50, y, 500, y + 68).Must()).Must()
    }
    f := Face.Open(m.File().Must(), 0).Must()
    for size in [11.0, 13.0, 16.0, 24.0] {
        rows := f.RowFit(a, size).Must()
        for i in 0..4 {
            plain_shape := f.Outline(a, BasicGlyphs + i).Must()
            o := plain_shape.Fit(a, &rows).Must()
            d := Drawing(size, x: 0.0, y: 0.0)
            (box, px) := Drawn(a, &o, &d).Must()
            // 68 units are 0.7 to 1.6 pixels: one full row, or two.
            Assert(box.height == (if size > 23.0 { 2 } else { 1 }))
            for row in 0..box.height {
                Assert(px[row * box.width + box.width / 2] == 255)
            }
            // It goes to a near row.
            middle := -(Cast[f64](box.top) + Cast[f64](box.height) / 2.0)
            Assert(math.Abs(middle - (plain_shape.points[0].y + 34.0) * size / 1000.0) <= 1.2)
        }
    }
}

test "rows that fit nothing change nothing" (sys: &System) {
    a := sys.arena
    var m := BasicMaker(a).Must()
    m.map = Map4(a, 3, 1, &[Given('H', GlyphH)]).Must()
    f := Face.Open(m.File().Must(), 0).Must()
    rows := f.RowFit(a, 11.0).Must()
    o := f.Outline(a, GlyphO).Must()
    same := o.Fit(a, &rows).Must()
    for i, p in o.points {
        Assert(same.points[i].x == p.x && same.points[i].y == p.y)
    }
}

test "contrast keeps the ends and the order" () {
    plain_table := Contrast(0.0)
    strong := Contrast(0.5)
    for i in 0..256 {
        Assert(int(plain_table[i]) == i && int(strong[i]) >= i)
        Assert(i == 0 || strong[i] >= strong[i - 1])
    }
    Assert(strong[0] == 0 && strong[255] == 255 && strong[128] == 153)
    Assert(Contrast(-3.0)[100] == 100 && Contrast(math.Nan)[255] == 255)
}
