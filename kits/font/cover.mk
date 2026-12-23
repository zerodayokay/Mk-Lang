// Why: small text is readable only when each pixel gets exactly the share of
// ink that the outline puts on it.
//
// What: Drawing, Box, Outline.Box, Outline.Draw, MaxPixels.
//
// How: each edge adds the area to its right to the pixels it passes, signed by
// its direction, and a sum along the row turns the areas into coverage (the
// accumulation buffer of Raph Levien's font-rs). That is the exact area of
// each pixel under the outline, with curves cut into lines that stay within a
// hundredth of a pixel. Where contours overlap, the pixels on a shared edge
// can get a little too much. Contours that run against each other cancel out,
// as in every counter of a letter.

import std.math

/// The most pixels of one drawing.
export const MaxPixels: int = 1 << 26

const MaxSize: f64 = 1.0e6

// An outline that reaches less than this into a pixel does so by rounding.
const Sliver: f64 = 1.0e-6

/// How an outline is put on pixels.
export struct Drawing {
    /// Pixels per em.
    export size: f64
    /// Where the pen stands inside its pixel, from 0 to below 1: to the right
    /// and down.
    export x: f64
    export y: f64
}

/// A rectangle of pixels, relative to the pen's pixel: columns to the right,
/// rows down, so top is negative above the baseline.
export struct Box {
    export left: int
    export top: int
    export width: int
    export height: int
}

// Spot is a place on the pixels, y down.
struct Spot {
    x: f64
    y: f64
}

Drawing.Place(&self, units: int, p: Point): Spot {
    k := self.size / Cast[f64](units)
    return Spot(x: self.x + p.x * k, y: self.y - p.y * k)
}

/// The pixels an outline touches; empty for a glyph without one.
///
/// Fails with TooLarge for a size that is not a positive number or a box
/// over MaxPixels. O(points).
export Outline.Box(&self, d: &Drawing): Error!Box {
    if !(d.size > 0.0) || !(d.size <= MaxSize) || !(math.Abs(d.x) <= 1.0e6) || !(math.Abs(d.y) <= 1.0e6) {
        fail TooLarge
    }
    if self.points.Len() == 0 {
        return Box(left: 0, top: 0, width: 0, height: 0)
    }
    var x0 := math.Inf
    var y0 := math.Inf
    var x1 := -math.Inf
    var y1 := -math.Inf
    for p in self.points {
        s := d.Place(self.units, p)
        x0 = math.Min(x0, s.x)
        y0 = math.Min(y0, s.y)
        x1 = math.Max(x1, s.x)
        y1 = math.Max(y1, s.y)
    }
    left := math.Floor(x0 + Sliver)
    top := math.Floor(y0 + Sliver)
    width := math.Max(math.Ceil(x1 - Sliver) - left, 1.0)
    height := math.Max(math.Ceil(y1 - Sliver) - top, 1.0)
    if !(math.Abs(left) < 1.0e9) || !(math.Abs(top) < 1.0e9) || !(width * height <= Cast[f64](MaxPixels)) {
        fail TooLarge
    }
    return Box(
        left: Cast[int](left),
        top: Cast[int](top),
        width: Cast[int](width),
        height: Cast[int](height),
    )
}

/// Writes how much of each pixel of box the outline covers, from 0 to 255:
/// box.width bytes for each of box.height rows, each row stride bytes behind
/// the one before. What lies outside box is cut off. The bytes are shares of
/// area, to mix ink and ground with.
///
/// Panics when out has no room for the rows. O(pixels + rows each edge
/// passes); a holds 4 bytes for each pixel meanwhile.
export Outline.Draw(
    &self,
    a: &Arena,
    d: &Drawing,
    box: Box,
    out: mut []u8,
    stride: int,
): OutOfMemory!void {
    w := box.width
    h := box.height
    if w <= 0 || h <= 0 {
        return
    }
    Assert(stride >= w && out.Len() >= (h - 1) * stride + w)
    var work := try a.Sub()
    defer work.Free()
    var acc := try work.Slice[f32]((w + 1) * h)
    var ink := Ink(acc, w, h)
    // The box's corner is where the pixels of ink begin.
    var pen := *d
    pen.x -= Cast[f64](box.left)
    pen.y -= Cast[f64](box.top)
    for s in self.Segments() {
        from_ := pen.Place(self.units, s.a)
        to := pen.Place(self.units, s.c)
        if s.line {
            ink.Line(from_, to)
        } else {
            ink.Curve(from_, pen.Place(self.units, s.b), to)
        }
    }
    for row in 0..h {
        from_ := ink.acc[row * (w + 1)..(row + 1) * (w + 1)]
        to := mut out[row * stride..row * stride + w]
        var sum: f32 = 0.0
        for i in 0..w {
            sum += from_[i]
            to[i] = Cast[u8](math.Min(math.Abs(Cast[f64](sum)), 1.0) * 255.0 + 0.5)
        }
    }
}

/// A table that makes thin ink stronger, as desktop systems do: the coverage c
/// from 0 to 1 becomes c (1 + amount) / (1 + amount c). An amount of 0.5 comes
/// close to their text, dark on light and light on dark; 0 changes nothing.
/// Amounts outside 0 to 16 count as the nearer of the two. O(1).
export Contrast(amount: f64): [256]u8 {
    var t: [256]u8 = [0; 256]
    k := if amount > 0.0 { math.Min(amount, 16.0) } else { 0.0 }
    for i in 0..256 {
        c := Cast[f64](i) / 255.0
        t[i] = Cast[u8](255.0 * c * (1.0 + k) / (1.0 + k * c) + 0.5)
    }
    return t
}

// Ink sums the area right of each edge, w + 1 columns for each of h rows.
view struct Ink {
    acc: mut []f32
    w: int
    h: int
}

// The farthest a line may be from the curve it stands for, in pixels.
const CurveError: f64 = 0.01
const MaxLines: int = 256

Ink.Curve(mut self, a: Spot, b: Spot, c: Spot) {
    // n lines are off by at most a quarter of the second difference over n².
    bend := math.Hypot(a.x - 2.0 * b.x + c.x, a.y - 2.0 * b.y + c.y)
    n := Cast[int](math.Min(math.Ceil(math.Sqrt(bend / (4.0 * CurveError))), Cast[f64](MaxLines)))
    var p := a
    for i in 1..n {
        t := Cast[f64](i) / Cast[f64](n)
        u := 1.0 - t
        q := Spot(
            x: u * u * a.x + 2.0 * u * t * b.x + t * t * c.x,
            y: u * u * a.y + 2.0 * u * t * b.y + t * t * c.y,
        )
        self.Line(p, q)
        p = q
    }
    self.Line(p, c)
}

Ink.Line(mut self, a: Spot, b: Spot) {
    if a.y == b.y {
        return
    }
    down := a.y < b.y
    (p, q) := if down { (p: a, q: b) } else { (p: b, q: a) }
    if q.y <= 0.0 || p.y >= Cast[f64](self.h) {
        return
    }
    slope := (q.x - p.x) / (q.y - p.y)
    first := math.Max(p.y, 0.0)
    last := math.Min(q.y, Cast[f64](self.h))
    var y := first
    var x := p.x + (first - p.y) * slope
    for row in Cast[int](math.Floor(first))..Cast[int](math.Ceil(last)) {
        ny := math.Min(Cast[f64](row + 1), last)
        nx := if ny == q.y { q.x } else { p.x + (ny - p.y) * slope }
        d := if down { ny - y } else { y - ny }
        self.Strip(row, d, math.Min(x, nx), math.Max(x, nx))
        x = nx
        y = ny
    }
}

// Strip adds one row's piece of an edge, d high, from l to r.
Ink.Strip(mut self, row: int, d: f64, l: f64, r: f64) {
    w := Cast[f64](self.w)
    to := mut self.acc[row * (self.w + 1)..(row + 1) * (self.w + 1)]
    if r <= 0.0 {
        to[0] += Cast[f32](d)
        return
    }
    if l >= w {
        return
    }
    if l < 0.0 || r > w {
        // Left of the box all of it counts, right of it nothing does.
        k := d / (r - l)
        if l < 0.0 {
            to[0] += Cast[f32](-l * k)
        }
        Spread(to, (math.Min(r, w) - math.Max(l, 0.0)) * k, math.Max(l, 0.0), math.Min(r, w))
        return
    }
    Spread(to, d, l, r)
}

// Spread divides the area right of a slanted piece among the pixels it passes.
Spread(to: mut []f32, d: f64, l: f64, r: f64) {
    i := Cast[int](math.Floor(l))
    end := Cast[int](math.Ceil(r))
    start := l - Cast[f64](i)
    if end <= i + 1 {
        right := (start + r - Cast[f64](i)) / 2.0
        to[i] += Cast[f32](d * (1.0 - right))
        if right > 0.0 {
            to[i + 1] += Cast[f32](d * right)
        }
        return
    }
    // The covered share grows as a parabola in the first and the last pixel
    // and straight between them; each pixel gets what is new in it.
    k := 1.0 / (r - l)
    head := 0.5 * k * (1.0 - start) * (1.0 - start)
    rest := r - Cast[f64](end - 1)
    tail := 0.5 * k * rest * rest
    to[i] += Cast[f32](d * head)
    if end == i + 2 {
        to[i + 1] += Cast[f32](d * (1.0 - head - tail))
    } else {
        second := k * (1.5 - start)
        to[i + 1] += Cast[f32](d * (second - head))
        for x in i + 2..end - 1 {
            to[x] += Cast[f32](d * k)
        }
        to[end - 1] += Cast[f32](d * (1.0 - second - Cast[f64](end - i - 3) * k - tail))
    }
    to[end] += Cast[f32](d * tail)
}
