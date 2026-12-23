// Why: a surface draws the same few hundred glyphs again and again, and a
// graphics adapter wants them in one picture.
//
// What: Atlas with Glyph, Pixels, Changed and Clear, and Place.
//
// How: glyphs stand on shelves: rows of the picture, each as high as its first
// glyph, filled from left to right. A new glyph goes to the lowest shelf that
// it fits on without wasting more than a third of its height. The pen's place
// inside a pixel is rounded to quarters, so a glyph has at most four pictures
// of one size. One free column and row lie between glyphs, for samplers that
// mix neighbours.

import std.math

// Steps of the pen inside a pixel, and of a size inside a pixel.
const PenSteps: int = 4
const SizeSteps: int = 64

/// The largest size in pixels per em of a glyph in an atlas.
export const MaxAtlasSize: int = 1023

/// Where a glyph is in the atlas and where it goes on the surface.
export struct Place {
    /// The glyph's pixels in the atlas.
    export from_x: int
    export from_y: int
    export width: int
    export height: int
    /// The surface's pixel for its first one.
    export to_x: int
    export to_y: int
}

/// A picture that collects glyphs, one byte of coverage for each pixel. It
/// lives in the arena that it was made in.
export view struct Atlas {
    a: &Arena
    width: int
    height: int
    pixels: mut []u8
    shelves: List[Shelf]
    glyphs: Map[u64, Slot]
    changed: Box
}

struct Shelf {
    y: int
    height: int
    used: int
}

struct Slot {
    x: int
    y: int
    box: Box
}

/// An empty atlas of width times height pixels in a. Panics unless both are
/// from 1 to 16384. It grows only by a few words for each glyph.
export Atlas.New(a: &Arena, width: int, height: int): OutOfMemory!Atlas from a {
    Assert(width > 0 && width <= 16384 && height > 0 && height <= 16384)
    return Atlas(
        a,
        width,
        height,
        pixels: try a.Slice[u8](width * height),
        shelves: List[Shelf].New(a),
        glyphs: Map[u64, Slot].New(a),
        changed: Zero[Box](),
    )
}

/// The place of a glyph for a pen at x and y on the surface, in pixels; it is
/// drawn first when the atlas does not have it. The baseline goes to the
/// nearest whole row.
///
/// number tells the faces of one atlas apart, from 0 to 32767. rows is what
/// Face.RowFit gave for size, or its zero value to draw the plain outline. A
/// glyph without an outline has a place without pixels.
///
/// none when there is no room: draw what is placed, then Clear and go on, or
/// use a second atlas. Fails as Face.Outline, and with TooLarge over
/// MaxAtlasSize. O(1) for a glyph that is there.
export Atlas.Glyph(
    mut self,
    face: &Face,
    number: int,
    glyph: int,
    size: f64,
    rows: &RowFit,
    x: f64,
    y: f64,
): Error!?Place {
    Assert(number >= 0 && number < 32768)
    if !(size > 0.0) || !(size <= Cast[f64](MaxAtlasSize)) || !(math.Abs(x) < 1.0e9) || !(math.Abs(y) < 1.0e9) {
        fail TooLarge
    }
    try face.CheckGlyph(glyph)
    steps := Cast[int](math.Round(x * Cast[f64](PenSteps)))
    step := steps & (PenSteps - 1)
    column := (steps - step) / PenSteps
    row := Cast[int](math.Round(y))
    scaled := math.Max(Cast[int](math.Round(size * Cast[f64](SizeSteps))), 1)
    fitted := if rows.n > 0 { 1 } else { 0 }
    // 15 bits, 16, 16, 2 and 1.
    key := Cast[u64]((((number << 16 | glyph & 0xFFFF) << 16 | scaled) << 2 | step) << 1 | fitted)
    if s := self.glyphs.Get(&key) {
        return some(s.At(column, row))
    }
    var work := try self.a.Sub()
    defer work.Free()
    o := try (try face.Outline(&work, glyph)).Fit(&work, rows)
    d := Drawing(
        size: Cast[f64](scaled) / Cast[f64](SizeSteps),
        x: Cast[f64](step) / Cast[f64](PenSteps),
        y: 0.0,
    )
    box := try o.Box(&d)
    var slot := Slot(x: 0, y: 0, box)
    if box.width > 0 {
        (sx, sy) := (try self.Room(box.width, box.height)) else return none
        slot.x = sx
        slot.y = sy
        try o.Draw(&work, &d, box, mut self.pixels[sy * self.width + sx..], self.width)
        self.Touch(sx, sy, box.width, box.height)
    }
    try self.glyphs.Set(key, slot)
    return some(slot.At(column, row))
}

Slot.At(&self, column: int, row: int): Place {
    return Place(
        from_x: self.x,
        from_y: self.y,
        width: self.box.width,
        height: self.box.height,
        to_x: column + self.box.left,
        to_y: row + self.box.top,
    )
}

// Room finds a free rectangle and takes it.
Atlas.Room(mut self, width: int, height: int): OutOfMemory!?(sx: int, sy: int) {
    w := width + 1
    h := height + 1
    if width > self.width {
        return none
    }
    var best := -1
    var top := 0
    for i in 0..self.shelves.Len() {
        s := self.shelves[i]
        top = s.y + s.height
        fits := s.height >= h && s.used + width <= self.width && s.height - h <= h / 3 + 1
        if fits && (best < 0 || s.height < self.shelves[best].height) {
            best = i
        }
    }
    if best < 0 {
        if top + height > self.height {
            return none
        }
        best = self.shelves.Len()
        try self.shelves.Push(Shelf(y: top, height: h, used: 0))
    }
    at := self.shelves[best].used
    self.shelves[best].used = at + w
    return some((sx: at, sy: self.shelves[best].y))
}

Atlas.Touch(mut self, x: int, y: int, w: int, h: int) {
    c := self.changed
    if c.width == 0 {
        self.changed = Box(left: x, top: y, width: w, height: h)
        return
    }
    left := math.Min(c.left, x)
    top := math.Min(c.top, y)
    self.changed = Box(
        left,
        top,
        width: math.Max(c.left + c.width, x + w) - left,
        height: math.Max(c.top + c.height, y + h) - top,
    )
}

/// All coverage, rows from the top, each as long as the atlas is wide. O(1).
export Atlas.Pixels(&self): []u8 from self {
    return self.pixels[..]
}

/// The rectangle that covers every pixel written since the last call, for the
/// upload to an adapter, or none. O(1).
export Atlas.Changed(mut self): ?Box {
    c := self.changed
    self.changed = Zero[Box]()
    return if c.width > 0 { some(c) } else { none }
}

/// Forgets all glyphs. Places given before are no longer valid.
/// O(pixels).
export Atlas.Clear(mut self) {
    for i in 0..self.pixels.Len() {
        self.pixels[i] = 0
    }
    self.shelves.Clear()
    self.glyphs.Clear()
    self.changed = Box(left: 0, top: 0, width: self.width, height: self.height)
}
