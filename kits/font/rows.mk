// Why: at 11 to 16 pixels the top of an x and the bars of an e fall between
// two rows, and a whole line of text then looks gray and blurred.
//
// What: RowFit, Face.RowFit and Outline.Fit.
//
// How: two steps, both only up and down. The font's own letters tell the
// heights that most letters share: the baseline, the top of x and of H, of d,
// and the foot of p, with the small overshoot of round letters. Each goes to
// the nearest row. Then every flat stroke of a glyph gets a whole number of
// rows: against a shared height when it touches one, else at the nearest free
// place. What is between two such heights is stretched evenly. Widths stay as
// they are, so text keeps its rhythm and can start at any part of a pixel.
// The font's own instructions are not used.

import std.math

// Zones is the most shared heights, Stops the most fixed heights of a glyph.
const Zones: int = 5
const Stops: int = 32

/// The rows that the common heights of a face go to at one size, from
/// Face.RowFit. The zero value moves nothing.
export struct RowFit {
    // Pixels per font unit.
    k: f64
    // A flat piece shorter than this is no stroke, and a stroke no thicker
    // than thick.
    flat: f64
    thick: f64
    n: int
    zones: [5]Zone
}

// Zone is a height with its overshoot, low to high, and its row.
struct Zone {
    low: f64
    high: f64
    row: f64
}

/// Finds the rows for a face at size pixels per em. Worth it below about 24
/// pixels, for a baseline on a whole row (Drawing.y 0). A font without the
/// Latin letters x and o gets the zero value. O(points of seven letters); a
/// holds their outlines meanwhile.
export Face.RowFit(&self, a: &Arena, size: f64): Error!RowFit {
    var fit := Zero[RowFit]()
    var work := try a.Sub()
    defer work.Free()
    x := (try self.Reach(&work, 'x')) else return fit
    o := (try self.Reach(&work, 'o')) else return fit
    if !(size > 0.0) || !(size <= MaxSize) || x.top <= 0.0 {
        return fit
    }
    em := Cast[f64](self.units)
    fit.k = size / em
    fit.flat = em * 0.02
    fit.thick = em * 0.2
    if p := try self.Reach(&work, 'p') {
        fit.Add(p.foot, p.foot, math.Round(p.foot * fit.k))
    }
    fit.Add(o.foot, 0.0, 0.0)
    // A small x is better a little too tall than too low.
    low := math.Max(math.Floor(x.top * fit.k + 0.6), 1.0)
    fit.Add(x.top, o.top, low)
    if h := try self.Reach(&work, 'H') {
        high := math.Max(math.Round(h.top * fit.k), low + 1.0)
        round := (try self.Reach(&work, 'O')) else { h }
        fit.Add(h.top, round.top, high)
        if d := try self.Reach(&work, 'd') {
            fit.Add(d.top, d.top, math.Max(math.Round(d.top * fit.k), high))
        }
    }
    return fit
}

// Add appends a zone, unless it does not lie above those before it.
RowFit.Add(mut self, a: f64, b: f64, row: f64) {
    low := math.Min(a, b)
    if self.n > 0 && low <= self.zones[self.n - 1].high {
        return
    }
    self.zones[self.n] = Zone(low, high: math.Max(a, b), row)
    self.n += 1
}

// Reach is how far a letter goes below and above the baseline.
Face.Reach(&self, a: &Arena, c: char): Error!?(foot: f64, top: f64) {
    g := self.Glyph(c) else return none
    o := try self.Outline(a, g)
    if o.points.Len() == 0 {
        return none
    }
    var foot := math.Inf
    var top := -math.Inf
    for p in o.points {
        foot = math.Min(foot, p.y)
        top = math.Max(top, p.y)
    }
    return some((foot, top))
}

// Edge is a flat piece of an outline between two x, with ink above or below.
struct Edge {
    y: f64
    from: f64
    to: f64
    ink_above: bool
    // The contour is a dot, such as a full stop.
    dot: bool
}

// Stop is a height in font units and the row it goes to.
struct Stop {
    y: f64
    row: f64
}

struct StopList {
    n: int
    s: [32]Stop
}

/// The outline with its heights and flat strokes on whole rows, for a drawing
/// at the size the rows were made for. O(points + flat pieces squared); the
/// result is in a.
export Outline.Fit(self, a: &Arena, rows: &RowFit): OutOfMemory!Outline from self, a {
    if rows.n == 0 || self.points.Len() == 0 {
        return self
    }
    var work := try a.Sub()
    defer work.Free()
    stops := rows.Stop(try self.Edges(&work, rows))
    points := try a.Slice[Point](self.points.Len())
    for i, p in self.points {
        points[i] = Point(x: p.x, y: stops.Row(p.y, rows.k) / rows.k, on: p.on)
    }
    return Outline(units: self.units, points: points[..], ends: self.ends)
}

// The most flat pieces that are looked at. A letter has about ten.
const MaxEdges: int = 128

// Edges finds the flat pieces. The points that bend a curve lie flat beside
// its highest and lowest place, so round strokes have them too.
Outline.Edges(&self, a: &Arena, rows: &RowFit): OutOfMemory![]Edge from a {
    var out := List[Edge].New(a)
    // Ink lies to the right of a contour in TrueType. Some fonts are the
    // other way round, which the sign of the area tells.
    var area := 0.0
    var first := 0
    for end in self.ends {
        for i in first..end {
            p := self.points[i]
            q := self.points[if i + 1 < end { i + 1 } else { first }]
            area += p.x * q.y - q.x * p.y
        }
        first = end
    }
    first = 0
    for end in self.ends {
        dot := Extent(self.points[first..end]) <= rows.thick
        for i in first..end {
            p := self.points[i]
            q := self.points[if i + 1 < end { i + 1 } else { first }]
            if math.Abs(p.y - q.y) * 8.0 > math.Abs(q.x - p.x) || math.Abs(q.x - p.x) < rows.flat {
                continue
            }
            if out.Len() == MaxEdges {
                return out.Done()[..]
            }
            try out.Push(Edge(
                y: (p.y + q.y) / 2.0,
                from: math.Min(p.x, q.x),
                to: math.Max(p.x, q.x),
                ink_above: (q.x > p.x) == (area > 0.0),
                dot,
            ))
        }
        first = end
    }
    return out.Done()[..]
}

// Extent is the larger of a contour's width and height.
Extent(points: []Point): f64 {
    var x0 := math.Inf
    var y0 := math.Inf
    var x1 := -math.Inf
    var y1 := -math.Inf
    for p in points {
        x0 = math.Min(x0, p.x)
        y0 = math.Min(y0, p.y)
        x1 = math.Max(x1, p.x)
        y1 = math.Max(y1, p.y)
    }
    return math.Max(x1 - x0, y1 - y0)
}

// Stop decides the fixed heights of a glyph from its flat pieces.
RowFit.Stop(&self, edges: []Edge): StopList {
    var stops := Zero[StopList]()
    // Strokes that touch a shared height come first, for they cannot give way.
    for shared in [true, false] {
        for e in edges {
            if !e.ink_above {
                continue
            }
            top := Above(edges, &e, self.thick) else continue
            // A dot looks small beside letters when it loses a part of a row.
            extra := if e.dot { 0.25 } else { 0.0 }
            rows := math.Max(math.Round((top - e.y) * self.k + extra), 1.0)
            var foot := math.Nan
            for z in self.zones[..self.n] {
                if top >= z.low - self.flat / 4.0 && top <= z.high + self.flat / 4.0 {
                    foot = z.row - rows
                } else if e.y >= z.low - self.flat / 4.0 && e.y <= z.high + self.flat / 4.0 {
                    foot = z.row
                }
            }
            if shared == math.IsNan(foot) {
                continue
            }
            if shared {
                _ = stops.Add(e.y, foot, top, foot + rows, 1.0)
                continue
            }
            middle := self.Plain((e.y + top) / 2.0) - rows / 2.0
            near := math.Round(middle)
            other := if middle > near { near + 1.0 } else { near - 1.0 }
            if !stops.Add(e.y, near, top, near + rows, 1.0) {
                _ = stops.Add(e.y, other, top, other + rows, 1.0)
            }
        }
    }
    for z in self.zones[..self.n] {
        _ = stops.Add(z.low, z.row, z.high, z.row, 0.0)
    }
    return stops
}

// Above is the height of the nearest edge above e that ends its ink.
Above(edges: []Edge, e: &Edge, thick: f64): ?f64 {
    var best := math.Inf
    for t in edges {
        if !t.ink_above && t.y > e.y && t.y < best && t.from < e.to && t.to > e.from {
            best = t.y
        }
    }
    return if best - e.y <= thick { some(best) } else { none }
}

// Plain is a height's row by the shared heights alone.
RowFit.Plain(&self, y: f64): f64 {
    var s := Zero[StopList]()
    for z in self.zones[..self.n] {
        _ = s.Add(z.low, z.row, z.high, z.row, 0.0)
    }
    return s.Row(y, self.k)
}

// Add takes two heights that belong together, unless they cross one that is
// there or come nearer to it than apart rows.
StopList.Add(mut self, y0: f64, row0: f64, y1: f64, row1: f64, apart: f64): bool {
    if self.n + 2 > Stops {
        return false
    }
    var at := 0
    for at < self.n && self.s[at].y < y0 {
        at += 1
    }
    if at < self.n && (self.s[at].y <= y1 || self.s[at].row < row1 + apart) {
        return self.n > at + 1 && self.s[at].y == y0 && self.s[at + 1].y == y1
    }
    if at > 0 && self.s[at - 1].row > row0 - apart {
        return false
    }
    var i := self.n
    for i > at {
        i -= 1
        self.s[i + 2] = self.s[i]
    }
    self.s[at] = Stop(y: y0, row: row0)
    self.s[at + 1] = Stop(y: y1, row: row1)
    self.n += 2
    return true
}

// Row is where a height goes: on a stop, or evenly between two of them, or at
// the plain scale k outside all.
StopList.Row(&self, y: f64, k: f64): f64 {
    if self.n == 0 {
        return y * k
    }
    if y <= self.s[0].y {
        return self.s[0].row + (y - self.s[0].y) * k
    }
    for i in 1..self.n {
        b := self.s[i]
        if y <= b.y {
            a := self.s[i - 1]
            return if b.y > a.y { a.row + (y - a.y) / (b.y - a.y) * (b.row - a.row) } else { b.row }
        }
    }
    return self.s[self.n - 1].row + (y - self.s[self.n - 1].y) * k
}
