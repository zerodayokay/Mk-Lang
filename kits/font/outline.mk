// Why: a glyph is stored as packed points, or as other glyphs moved and
// turned, and a wrong file can nest those without end.
//
// What: Point, Outline with Segments, Segment, and Face.Outline.
//
// How: points and flags are read as the format packs them. The parts of a
// composite glyph are read in place and then transformed, so nothing is
// copied. Nesting, the number of parts and the number of points have limits,
// which bound the work of any file. Points are f64, where a composite's
// scales are exact.

import std.math

/// The most points one glyph may have, those of its parts included.
export const MaxPoints: int = 65535
/// The most parts one glyph may have, at any depth.
export const MaxParts: int = 1024

const MaxDepth: int = 8

/// A point of an outline in font units, x to the right and y up.
export struct Point {
    export x: f64
    export y: f64
    /// Whether the outline passes through the point. If not, it bends the
    /// curve between its neighbours.
    export on: bool
}

/// The closed contours of one glyph, as TrueType stores them: between two
/// neighbours that are both not on the outline, the point halfway is.
export plain view struct Outline {
    /// Font units per em, as Face.units.
    export units: int
    export points: []Point
    /// For each contour the index behind its last point.
    export ends: []int
}

/// A line, or a curve of the second degree, from a to c.
export struct Segment {
    export a: Point
    /// The point that bends the curve; halfway on a line.
    export b: Point
    export c: Point
    export line: bool
}

struct Loader {
    points: List[Point]
    ends: List[int]
    parts: int
}

/// The outline of a glyph, in font units. A glyph without one, such as a
/// space, has no contours.
///
/// Fails with BadFont where the glyph breaks the format, and TooLarge over
/// MaxPoints or MaxParts. O(points); the outline is in a.
export Face.Outline(&self, a: &Arena, glyph: int): Error!Outline from a {
    var l := Loader(points: List[Point].New(a), ends: List[int].New(a), parts: 0)
    shift := Cast[f64](try self.Load(mut l, glyph, 0))
    if shift != 0.0 {
        for i in 0..l.points.Len() {
            l.points[i].x += shift
        }
    }
    Loader(points, ends, ..) := l
    return Outline(units: self.units, points: points.Done()[..], ends: ends.Done()[..])
}

// Where glyph's bytes are: empty for a glyph without an outline.
Face.Find(&self, glyph: int): BadFont!Bytes from self.glyf {
    try self.CheckGlyph(glyph)
    var from_ := 0
    var to := 0
    if self.long_loca {
        from_ = try self.loca.U32(4 * glyph)
        to = try self.loca.U32(4 * glyph + 4)
    } else {
        from_ = 2 * (try self.loca.U16(2 * glyph))
        to = 2 * (try self.loca.U16(2 * glyph + 2))
    }
    if from_ > to || to > self.glyf.d.Len() {
        fail BadFont(table: Table.Loca, at: if self.long_loca { 4 * glyph } else { 2 * glyph })
    }
    return Bytes(d: self.glyf.d[from_..to], table: Table.Glyf)
}

// Load adds glyph's contours and returns how far they are from where they
// belong: the width table has the last word on where an outline starts.
Face.Load(&self, l: mut Loader, glyph: int, depth: int): Error!int {
    g := try self.Find(glyph)
    if g.d.Len() == 0 {
        return 0
    }
    contours := try g.I16(0)
    left := try g.I16(2)
    if contours >= 0 {
        try LoadSimple(&g, l, contours)
    } else {
        if depth == MaxDepth {
            fail TooLarge
        }
        if shift := try self.LoadParts(&g, l, depth) {
            return shift
        }
    }
    return (self.Bearing(glyph) else { left }) - left
}

const OnCurve: int = 0x01
const ShortX: int = 0x02
const ShortY: int = 0x04
const Repeat: int = 0x08
const SameX: int = 0x10
const SameY: int = 0x20

LoadSimple(g: &Bytes, l: mut Loader, contours: int): Error!void {
    if contours == 0 {
        return
    }
    base := l.points.Len()
    var last := -1
    for i in 0..contours {
        end := try g.U16(10 + 2 * i)
        if end < last {
            fail BadFont(table: Table.Glyf, at: 10 + 2 * i)
        }
        last = end
        // Contours without a point are allowed, and count like one.
        if base + end + 1 > MaxPoints || l.ends.Len() == MaxPoints {
            fail TooLarge
        }
        try l.ends.Push(base + end + 1)
    }
    n := last + 1
    var at := 10 + 2 * contours
    at += 2 + (try g.U16(at))
    flags := at
    // The flags are packed, so a first pass finds where the coordinates are.
    var wide := 0
    var i := 0
    for i < n {
        f := try g.U8(at)
        at += 1
        var times := 1
        if f & Repeat != 0 {
            times += try g.U8(at)
            at += 1
        }
        if times > n - i {
            fail BadFont(table: Table.Glyf, at)
        }
        wide += times * CoordinateSize(f, ShortX, SameX)
        i += times
    }
    var xs := at
    var ys := at + wide
    at = flags
    i = 0
    var x := 0
    var y := 0
    for i < n {
        f := try g.U8(at)
        at += 1
        var times := 1
        if f & Repeat != 0 {
            times += try g.U8(at)
            at += 1
        }
        i += times
        for _ in 0..times {
            x += try Coordinate(g, xs, f, ShortX, SameX)
            y += try Coordinate(g, ys, f, ShortY, SameY)
            xs += CoordinateSize(f, ShortX, SameX)
            ys += CoordinateSize(f, ShortY, SameY)
            try l.points.Push(Point(x: Cast[f64](x), y: Cast[f64](y), on: f & OnCurve != 0))
        }
    }
}

// CoordinateSize is how many bytes the step to a point takes on one axis.
CoordinateSize(f: int, short: int, same: int): int {
    return if f & short != 0 { 1 } else if f & same != 0 { 0 } else { 2 }
}

Coordinate(g: &Bytes, at: int, f: int, short: int, same: int): BadFont!int {
    if f & short != 0 {
        v := try g.U8(at)
        return if f & same != 0 { v } else { -v }
    }
    return if f & same != 0 { 0 } else { try g.I16(at) }
}

const WordArgs: int = 0x0001
const OffsetArgs: int = 0x0002
const OneScale: int = 0x0008
const MoreParts: int = 0x0020
const TwoScales: int = 0x0040
const FourScales: int = 0x0080
const PartsWidth: int = 0x0200
const ScaledOffset: int = 0x0800

// LoadParts adds the parts of a composite glyph. One of them can say that the
// whole has its width, and so its distance.
Face.LoadParts(&self, g: &Bytes, l: mut Loader, depth: int): Error!?int {
    var shift: ?int = none
    base := l.points.Len()
    var at := 10
    for true {
        l.parts += 1
        if l.parts > MaxParts {
            fail TooLarge
        }
        flags := try g.U16(at)
        part := try g.U16(at + 2)
        at += 4
        var p := 0
        var q := 0
        if flags & WordArgs != 0 {
            p = if flags & OffsetArgs != 0 { try g.I16(at) } else { try g.U16(at) }
            q = if flags & OffsetArgs != 0 { try g.I16(at + 2) } else { try g.U16(at + 2) }
            at += 4
        } else {
            p = try g.U8(at)
            q = try g.U8(at + 1)
            if flags & OffsetArgs != 0 {
                p = if p > 127 { p - 256 } else { p }
                q = if q > 127 { q - 256 } else { q }
            }
            at += 2
        }
        // x' = xx x + yx y, y' = xy x + yy y
        var xx := 1.0
        var xy := 0.0
        var yx := 0.0
        var yy := 1.0
        if flags & OneScale != 0 {
            xx = try Scale(g, at)
            yy = xx
            at += 2
        } else if flags & TwoScales != 0 {
            xx = try Scale(g, at)
            yy = try Scale(g, at + 2)
            at += 4
        } else if flags & FourScales != 0 {
            xx = try Scale(g, at)
            xy = try Scale(g, at + 2)
            yx = try Scale(g, at + 4)
            yy = try Scale(g, at + 6)
            at += 8
        }
        first := l.points.Len()
        own := try self.Load(l, part, depth + 1)
        if flags & PartsWidth != 0 {
            shift = some(own)
        }
        for i in first..l.points.Len() {
            o := l.points[i]
            l.points[i].x = xx * o.x + yx * o.y
            l.points[i].y = xy * o.x + yy * o.y
        }
        var dx := Cast[f64](p)
        var dy := Cast[f64](q)
        if flags & OffsetArgs == 0 {
            // The part moves so that its point q meets point p of the glyph.
            if p >= first - base || q >= l.points.Len() - first {
                fail BadFont(table: Table.Glyf, at)
            }
            dx = l.points[base + p].x - l.points[first + q].x
            dy = l.points[base + p].y - l.points[first + q].y
        } else if flags & ScaledOffset != 0 {
            dx *= math.Hypot(xx, xy)
            dy *= math.Hypot(yx, yy)
        }
        if dx != 0.0 || dy != 0.0 {
            for i in first..l.points.Len() {
                l.points[i].x += dx
                l.points[i].y += dy
            }
        }
        if flags & MoreParts == 0 {
            break
        }
    }
    return shift
}

// Scale reads a number with 14 bits behind the point.
Scale(g: &Bytes, at: int): BadFont!f64 {
    return Cast[f64](try g.I16(at)) / 16384.0
}

/// The segments of an outline, from Outline.Segments.
export view struct Segments {
    o: Outline
    contour: int
    first: int
    next: int
    left: int
    from: Point
    start: Point
}

/// Walks the lines and curves of every contour in order. Each contour is
/// closed: its last segment ends where its first began. O(1).
export Outline.Segments(&self): Segments from self.points {
    p := Point(x: 0.0, y: 0.0, on: true)
    return Segments(o: *self, contour: 0, first: 0, next: 0, left: 0, from: p, start: p)
}

/// The next segment, or none behind the last. O(1).
export Segments.Next(mut self): ?Segment {
    for self.left == 0 {
        if self.contour == self.o.ends.Len() {
            return none
        }
        end := self.o.ends[self.contour]
        n := end - self.first
        self.contour += 1
        if n < 2 {
            // A single point is a place for marks and draws nothing.
            self.first = end
            continue
        }
        p := self.o.points[self.first]
        last := self.o.points[end - 1]
        // left counts the points not yet passed, and the way back to start.
        self.left = n
        self.next = self.first
        if p.on {
            self.start = p
            self.next = self.first + 1
        } else if last.on {
            self.start = last
        } else {
            self.start = Halfway(p, last)
            self.left = n + 1
        }
        self.from = self.start
        self.first = end
    }
    return some(self.Step())
}

Segments.Step(mut self): Segment {
    a := self.from
    self.left -= 1
    if self.left == 0 {
        self.from = self.start
        return Segment(a, b: Halfway(a, self.start), c: self.start, line: true)
    }
    p := self.o.points[self.next]
    self.next += 1
    if p.on {
        self.from = p
        return Segment(a, b: Halfway(a, p), c: p, line: true)
    }
    if self.left == 1 {
        self.left = 0
        self.from = self.start
        return Segment(a, b: p, c: self.start, line: false)
    }
    q := self.o.points[self.next]
    if q.on {
        self.next += 1
        self.left -= 1
        self.from = q
    } else {
        self.from = Halfway(p, q)
    }
    return Segment(a, b: p, c: self.from, line: false)
}

Halfway(a: Point, b: Point): Point {
    return Point(x: (a.x + b.x) / 2.0, y: (a.y + b.y) / 2.0, on: true)
}
