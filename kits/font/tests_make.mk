// Why: tests need fonts whose every number is known, and no font of the
// system may be copied into the repository.
//
// What: Maker with File, Simple and Packed for glyphs, Map4 and Map12 for
// character maps, Words and Ints for anything else, and Basic, a small font
// that most tests start from.
//
// How: each table is a list of 16-bit numbers. The outlines are boxes, one
// slanted letter and one circle, so areas are known without a second reader.

import std.binary

Words(a: &Arena, xs: []int): OutOfMemory![]u8 from a {
    out := try a.Slice[u8](2 * xs.Len())
    for i, x in xs {
        out[2 * i] = Trunc[u8](x >> 8)
        out[2 * i + 1] = Trunc[u8](x)
    }
    return out[..]
}

Join(a: &Arena, parts: [][]u8): OutOfMemory![]u8 from a {
    var out := List[u8].New(a)
    for p in parts {
        for b in p {
            try out.Push(b)
        }
    }
    return out.Done()[..]
}

struct Dot {
    x: int
    y: int
    on: bool
}

At(x: int, y: int): Dot {
    return Dot(x, y, on: true)
}

Off(x: int, y: int): Dot {
    return Dot(x, y, on: false)
}

// Simple is a glyph with 16-bit steps; ends has the last point of each contour.
Simple(a: &Arena, dots: []Dot, ends: []int): OutOfMemory![]u8 from a {
    return try Encode(a, dots, ends, false)
}

// Packed is the same glyph with every short form that fits.
Packed(a: &Arena, dots: []Dot, ends: []int): OutOfMemory![]u8 from a {
    return try Encode(a, dots, ends, true)
}

Encode(a: &Arena, dots: []Dot, ends: []int, short: bool): OutOfMemory![]u8 from a {
    var x0 := 32767
    var y0 := 32767
    var x1 := -32768
    var y1 := -32768
    for d in dots {
        x0 = if d.x < x0 { d.x } else { x0 }
        y0 = if d.y < y0 { d.y } else { y0 }
        x1 = if d.x > x1 { d.x } else { x1 }
        y1 = if d.y > y1 { d.y } else { y1 }
    }
    var out := List[u8].New(a)
    try {
        Put(mut out, &[ends.Len(), x0, y0, x1, y1])
        Put(mut out, ends)
        Put(mut out, &[0])
    }
    var flags := List[int].New(a)
    var xs := List[u8].New(a)
    var ys := List[u8].New(a)
    var x := 0
    var y := 0
    for d in dots {
        var f := if d.on { OnCurve } else { 0 }
        f |= try Step(mut xs, d.x - x, short, ShortX, SameX)
        f |= try Step(mut ys, d.y - y, short, ShortY, SameY)
        x = d.x
        y = d.y
        try flags.Push(f)
    }
    var i := 0
    for i < flags.Len() {
        var n := 1
        for short && n < 256 && i + n < flags.Len() && flags[i + n] == flags[i] {
            n += 1
        }
        try out.Push(Cast[u8](flags[i] | (if n > 1 { Repeat } else { 0 })))
        if n > 1 {
            try out.Push(Cast[u8](n - 1))
        }
        i += n
    }
    for b in xs {
        try out.Push(b)
    }
    for b in ys {
        try out.Push(b)
    }
    if out.Len() % 2 == 1 {
        try out.Push(0)
    }
    return out.Done()[..]
}

Put(out: mut List[u8], xs: []int): OutOfMemory!void {
    for x in xs {
        try out.Push(Trunc[u8](x >> 8))
        try out.Push(Trunc[u8](x))
    }
}

Step(out: mut List[u8], d: int, short: bool, one: int, same: int): OutOfMemory!int {
    if short && d == 0 { return same }
    if short && d > -256 && d < 256 {
        try out.Push(Cast[u8](if d < 0 { -d } else { d }))
        return if d > 0 { one | same } else { one }
    }
    try Put(mut out, &[d])
    return 0
}

BoxGlyph(a: &Arena, x0: int, y0: int, x1: int, y1: int): OutOfMemory![]u8 from a {
    return try Simple(a, &[At(x0, y0), At(x0, y1), At(x1, y1), At(x1, y0)], &[3])
}

struct CharGlyph {
    c: int
    g: int
}

Given(c: char, g: int): CharGlyph {
    return CharGlyph(c: Cast[int](Cast[u32](c)), g)
}

// Map4 is a `cmap` with one table of form 4, a range for each character.
Map4(a: &Arena, platform: int, encoding: int, xs: []CharGlyph): OutOfMemory![]u8 from a {
    n := xs.Len() + 1
    var w := List[int].New(a)
    for x in [0, 1, platform, encoding, 0, 12, 4, 16 + 8 * n, 0, 2 * n, 0, 0, 0] {
        try w.Push(x)
    }
    for x in xs {
        try w.Push(x.c)
    }
    try w.Push(0xFFFF)
    try w.Push(0)
    for x in xs {
        try w.Push(x.c)
    }
    try w.Push(0xFFFF)
    for x in xs {
        try w.Push(x.g - x.c)
    }
    try w.Push(1)
    for _ in 0..n {
        try w.Push(0)
    }
    return try Words(a, w.Done()[..])
}

// Map12 is a `cmap` with one table of form 12, a range for each character.
Map12(a: &Arena, xs: []CharGlyph): OutOfMemory![]u8 from a {
    var w := List[int].New(a)
    n := xs.Len()
    for x in [0, 1, 3, 10, 0, 12, 12, 0, 0, 16 + 12 * n, 0, 0, 0, n] {
        try w.Push(x)
    }
    for x in xs {
        for v in [x.c >> 16, x.c, x.c >> 16, x.c, 0, x.g] {
            try w.Push(v)
        }
    }
    return try Words(a, w.Done()[..])
}

struct Width {
    advance: int
    bearing: int
}

// Maker holds the tables that File puts together.
view struct Maker {
    a: &Arena
    glyphs: List[[]u8]
    widths: List[Width]
    long_loca: bool
    map: []u8
    kern: []u8
    gpos: []u8
}

Maker.New(a: &Arena): OutOfMemory!Maker from a {
    return Maker(
        a,
        glyphs: List[[]u8].New(a),
        widths: List[Width].New(a),
        long_loca: false,
        map: "".AsBytes(),
        kern: "".AsBytes(),
        gpos: "".AsBytes(),
    )
}

// Add appends a glyph whose bearing is its left edge.
Maker.Add(mut self, advance: int, glyph: []u8 into self): OutOfMemory!void {
    left := binary.Big.I16(glyph, 2) else { 0 }
    try self.glyphs.Push(glyph)
    try self.widths.Push(Width(advance, bearing: int(left)))
}

plain view struct Named {
    tag: str
    d: []u8
}

Maker.File(&self): OutOfMemory![]u8 from self.a {
    a := self.a
    n := self.glyphs.Len()
    var loca := List[int].New(a)
    var glyf := List[u8].New(a)
    var hmtx := List[int].New(a)
    for i in 0..n + 1 {
        if self.long_loca {
            try loca.Push(glyf.Len() >> 16)
            try loca.Push(glyf.Len())
        } else {
            try loca.Push(glyf.Len() / 2)
        }
        if i < n {
            for b in self.glyphs[i] {
                try glyf.Push(b)
            }
            try hmtx.Push(self.widths[i].advance)
            try hmtx.Push(self.widths[i].bearing)
        }
    }
    head := try Words(a, &[
        1, 0, 0, 0, 0, 0, 0x5F0F, 0x3CF5, 0, 1000,
        0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
        if self.long_loca { 1 } else { 0 }, 0,
    ])
    maxp := try Words(a, &[1, 0, n, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0])
    hhea := try Words(a, &[1, 0, 900, -250, 30, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, n])
    tables := [
        Named(tag: "GPOS", d: self.gpos),
        Named(tag: "cmap", d: self.map),
        Named(tag: "glyf", d: glyf.Done()[..]),
        Named(tag: "head", d: head),
        Named(tag: "hhea", d: hhea),
        Named(tag: "hmtx", d: try Words(a, hmtx.Done()[..])),
        Named(tag: "kern", d: self.kern),
        Named(tag: "loca", d: try Words(a, loca.Done()[..])),
        Named(tag: "maxp", d: maxp),
    ]
    return try Collect(a, &tables)
}

// Collect is a font file of the tables that are not empty.
Collect(a: &Arena, tables: []Named): OutOfMemory![]u8 from a {
    var n := 0
    for t in tables {
        n += if t.d.Len() > 0 { 1 } else { 0 }
    }
    var out := List[u8].New(a)
    try Put(mut out, &[1, 0, n, 0, 0, 0])
    var at := 12 + 16 * n
    for t in tables {
        if t.d.Len() == 0 { continue }
        for b in t.tag.AsBytes() {
            try out.Push(b)
        }
        try Put(mut out, &[0, 0, at >> 16, at, t.d.Len() >> 16, t.d.Len()])
        at += (t.d.Len() + 3) / 4 * 4
    }
    for t in tables {
        for b in t.d {
            try out.Push(b)
        }
        for out.Len() % 4 != 0 {
            try out.Push(0)
        }
    }
    return out.Done()[..]
}

// The glyphs of Basic. All letters stand on boxes but the A and the o.
const GlyphSpace: int = 1
const GlyphX: int = 2
const GlyphO: int = 3
const GlyphA: int = 4
const GlyphAccent: int = 5
const GlyphAgrave: int = 6
const GlyphH: int = 7
const GlyphP: int = 8
const GlyphD: int = 9
const BasicGlyphs: int = 10

// BasicMaker has a letter for each shape: 1000 units per em, x 500 high, H 700
// and d 740 high, p 200 below the line, o 10 beyond both of its lines.
BasicMaker(a: &Arena): OutOfMemory!Maker from a {
    var m := try Maker.New(a)
    try {
        m.Add(600, try BoxGlyph(a, 100, 0, 500, 700))
        m.Add(250, "".AsBytes())
        m.Add(550, try BoxGlyph(a, 50, 0, 500, 500))
        m.Add(600, try Simple(
            a,
            &[Off(40, -10), Off(40, 510), Off(560, 510), Off(560, -10)],
            &[3],
        ))
        m.Add(640, try Simple(a, &[At(20, 0), At(320, 700), At(620, 0)], &[2]))
        m.Add(0, try BoxGlyph(a, -200, 750, -100, 850))
        // The A as it is, then the accent moved to its top.
        m.Add(640, try Words(a, &[
            -1, 20, 0, 620, 850,
            0x0023, GlyphA, 0, 0,
            0x0003, GlyphAccent, 470, 0,
        ]))
        m.Add(700, try BoxGlyph(a, 80, 0, 620, 700))
        m.Add(600, try BoxGlyph(a, 80, -200, 550, 500))
        m.Add(600, try BoxGlyph(a, 50, 0, 520, 740))
        m.map = Map4(a, 3, 1, &[
            Given(' ', GlyphSpace),
            Given('A', GlyphA),
            Given('H', GlyphH),
            Given('d', GlyphD),
            Given('o', GlyphO),
            Given('p', GlyphP),
            Given('x', GlyphX),
            CharGlyph(c: 0xC0, g: GlyphAgrave),
            CharGlyph(c: 0x300, g: GlyphAccent),
        ])
    }
    return m
}

Basic(a: &Arena): OutOfMemory![]u8 from a {
    m := try BasicMaker(a)
    return try m.File()
}
