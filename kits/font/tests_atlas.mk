// Why: a place that is wrong by one pixel, or shared by two glyphs, shows
// pieces of other letters.
//
// What: places against drawings of their own, reuse, room, changed parts.
//
// How: every glyph is drawn alone and compared with what the atlas holds at
// its place, after all others are in it too.

import std.math

// Same reports whether the atlas shows the outline at the place for the pen.
SamePixels(a: &Arena, atlas: &Atlas, width: int, p: &Place, o: &Outline, size: f64, x: f64): bool {
    column := math.Floor(x)
    (box, px) := Drawn(a, o, &Drawing(size, x: x - column, y: 0.0)).Must()
    if p.width != box.width || p.height != box.height || p.to_x != Cast[int](column) + box.left || p.to_y != 50 + box.top {
        return false
    }
    all := atlas.Pixels()
    for row in 0..p.height {
        for i in 0..p.width {
            if all[(p.from_y + row) * width + p.from_x + i] != px[row * p.width + i] {
                return false
            }
        }
    }
    return true
}

test "an atlas gives back what it was given" (sys: &System) {
    a := sys.arena
    f := Face.Open(Basic(a).Must(), 0).Must()
    var atlas := Atlas.New(a, 128, 256).Must()
    off := Zero[RowFit]()
    var places := List[(p: Place, g: int, size: f64, x: f64, fit: bool)].New(a)
    for size in [11.0, 13.0, 21.5] {
        rows := f.RowFit(a, size).Must()
        for g in [GlyphX, GlyphO, GlyphA, GlyphAgrave, GlyphP] {
            for x in [5.0, 9.25, -3.5, 7.75] {
                for fit in [false, true] {
                    p := atlas.Glyph(
                        &f,
                        3,
                        g,
                        size,
                        if fit { &rows } else { &off },
                        x,
                        50.3,
                    ).Must().Must()
                    places.Push((p, g, size, x, fit)).Must()
                }
            }
        }
    }
    for e in places {
        rows := if e.fit { f.RowFit(a, e.size).Must() } else { off }
        o := f.Outline(a, e.g).Must().Fit(a, &rows).Must()
        Assert(SamePixels(a, &atlas, 128, &e.p, &o, e.size, e.x))
        // Again it is the same place, for other whole columns too.
        q := atlas.Glyph(&f, 3, e.g, e.size, &rows, e.x + 100.0, 50.0).Must().Must()
        Assert(q.from_x == e.p.from_x && q.from_y == e.p.from_y && q.to_x == e.p.to_x + 100)
        for other in places {
            apart := other.p.from_x >= e.p.from_x + e.p.width + 1 || e.p.from_x >= other.p.from_x + other.p.width + 1
            below := other.p.from_y >= e.p.from_y + e.p.height + 1 || e.p.from_y >= other.p.from_y + other.p.height + 1
            same := other.p.from_x == e.p.from_x && other.p.from_y == e.p.from_y
            Assert(apart || below || (same && other.g == e.g && other.size == e.size && other.fit == e.fit))
        }
    }
}

test "an atlas tells what changed and when it is full" (sys: &System) {
    a := sys.arena
    f := Face.Open(Basic(a).Must(), 0).Must()
    var atlas := Atlas.New(a, 40, 30).Must()
    off := Zero[RowFit]()
    Assert(atlas.Changed().IsNone())
    p := atlas.Glyph(&f, 0, GlyphX, 20.0, &off, 0.0, 0.0).Must().Must()
    c := atlas.Changed().Must()
    Assert(c.left == p.from_x && c.top == p.from_y && c.width == p.width && c.height == p.height)
    Assert(atlas.Changed().IsNone())
    // Known glyphs and glyphs without pixels change nothing.
    _ = atlas.Glyph(&f, 0, GlyphX, 20.0, &off, 3.0, 0.0).Must()
    s := atlas.Glyph(&f, 0, GlyphSpace, 20.0, &off, 3.0, 0.0).Must().Must()
    Assert(s.width == 0 && atlas.Changed().IsNone())
    // Another face is another glyph.
    _ = atlas.Glyph(&f, 1, GlyphX, 20.0, &off, 0.0, 0.0).Must().Must()
    Assert(atlas.Changed().IsSome())
    // Two new ones: the rectangle holds both and nothing else.
    q := atlas.Glyph(&f, 20, GlyphX, 20.0, &off, 0.0, 0.0).Must().Must()
    r := atlas.Glyph(&f, 21, GlyphX, 20.0, &off, 0.0, 0.0).Must().Must()
    both := atlas.Changed().Must()
    Assert(both.left == q.from_x && both.width == r.from_x + r.width - q.from_x && r.from_x > q.from_x)
    Assert(both.top == q.from_y && both.height == q.height)
    var n := 0
    for atlas.Glyph(&f, 2 + n, GlyphX, 20.0, &off, 0.0, 0.0).Must().IsSome() {
        n += 1
    }
    // Two shelves of four, and four were there.
    Assert(n == 4)
    // What is there stays usable.
    Assert(atlas.Glyph(&f, 1, GlyphX, 20.0, &off, 0.0, 0.0).Must().IsSome())
    atlas.Clear()
    all := atlas.Changed().Must()
    Assert(all.width == 40 && all.height == 30)
    for v in atlas.Pixels() {
        Assert(v == 0)
    }
    Assert(atlas.Glyph(&f, 9, GlyphX, 20.0, &off, 0.0, 0.0).Must().IsSome())
    // Larger than the whole atlas.
    Assert(atlas.Glyph(&f, 0, GlyphX, 200.0, &off, 0.0, 0.0).Must().IsNone())
}

test "an atlas refuses glyphs and sizes that are none" (sys: &System) {
    a := sys.arena
    f := Face.Open(Basic(a).Must(), 0).Must()
    var atlas := Atlas.New(a, 40, 30).Must()
    off := Zero[RowFit]()
    _ = atlas.Glyph(&f, 0, GlyphX, 10.0, &off, 0.0, 0.0).Must()
    Assert(PlaceFault(mut atlas, &f, GlyphX + 65536, 10.0) == "bad")
    Assert(PlaceFault(mut atlas, &f, -1, 10.0) == "bad")
    for size in [0.0, -1.0, 1024.0, math.Nan, math.Inf] {
        Assert(PlaceFault(mut atlas, &f, GlyphX, size) == "large")
    }
}

PlaceFault(atlas: mut Atlas, f: &Face, glyph: int, size: f64): str {
    off := Zero[RowFit]()
    _ = atlas.Glyph(f, 0, glyph, size, &off, 0.0, 0.0) else e return Fault(e)
    return ""
}
