// Why: text needs widths, line metrics and outlines, and a font file says
// where each of them is only through tables that may be wrong.
//
// What: Faces, Face.Open, Face.Metrics, Face.Advance, Face.Count and
// Face.LeavesOut.
//
// How: Open checks the headers and takes a slice for each table, so a later
// read stays inside its table. It reads no glyph: a bad one fails when it is
// used. Checksums are not compared, because many sound fonts have wrong ones.

import std.math

/// Heights of a line and of its letters, in font units, up from the baseline.
/// Divide by Face.units and multiply with the pixels per em.
export struct Metrics {
    /// From the baseline to the top of a line.
    export ascent: int
    /// From the baseline to the bottom of a line, negative below it.
    export descent: int
    /// Extra space between two lines.
    export gap: int
    /// The height of a small x, 0 when the font does not say.
    export x_height: int
    /// The height of a capital H, 0 when the font does not say.
    export cap_height: int
    /// The middle of the underline, and its thickness.
    export underline: int
    export underline_size: int
    /// The middle of the line that strikes text out, and its thickness.
    export strikeout: int
    export strikeout_size: int
}

/// One font of a file: a view of the bytes given to Face.Open, which must
/// outlive it. It holds no memory of its own, so copying it is cheap.
export plain view struct Face {
    /// Font units per em: the size in pixels is that of this many units.
    export units: int
    /// What the font says about its lines.
    export metrics: Metrics
    glyphs: int
    widths: int
    long_loca: bool
    dir: Tables
    map_form: int
    map: Bytes
    loca: Bytes
    glyf: Bytes
    hmtx: Bytes
    kern: Bytes
    gpos: Bytes
}

const Collection: int = 0x7474_6366
const TrueType: int = 0x0001_0000
const AppleTrueType: int = 0x7472_7565
const Cubic: int = 0x4F54_544F
const Woff: int = 0x774F_4646
const Woff2: int = 0x774F_4632

/// The number of fonts in a file: 1, or more in a collection (`.ttc`).
/// Face.Open takes an index below it. O(1); allocates nothing.
export Faces(data: []u8): Error!int {
    all := Bytes(d: data, table: Table.Directory)
    if try all.U32(0) != Collection {
        return 1
    }
    n := try all.U32(8)
    if n == 0 || n > (data.Len() - 12) / 4 {
        fail BadFont(table: Table.Directory, at: 8)
    }
    return n
}

/// Opens font index of the file in data; 0 for a file with one font.
///
/// Fails with BadFont for bytes that are no font or whose headers do not
/// fit together, and Unsupported for a font without quadratic outlines or
/// without a character map for Unicode. The glyphs are checked when they are
/// used. O(tables); allocates nothing.
export Face.Open(data: []u8, index: int): Error!Face from data {
    all := Bytes(d: data, table: Table.Directory)
    var start := 0
    if try all.U32(0) == Collection {
        if index < 0 || index >= (try Faces(data)) {
            fail BadFont(table: Table.Directory, at: 8)
        }
        start = try all.U32(12 + 4 * index)
    } else if index != 0 {
        fail BadFont(table: Table.Directory, at: 0)
    }
    kind := try all.U32(start)
    if kind == Woff || kind == Woff2 {
        fail Unsupported(what: Feature.Packed)
    }
    if kind != TrueType && kind != AppleTrueType && kind != Cubic {
        fail BadFont(table: Table.Directory, at: start)
    }
    dir := Tables(all, start, n: try all.U16(start + 4))
    glyf := (try dir.Find("glyf", Table.Glyf)) else fail Unsupported(what: Feature.CubicOutlines)
    head := try dir.Need("head", Table.Head)
    if try head.U32(12) != 0x5F0F_3CF5 {
        fail BadFont(table: Table.Head, at: 12)
    }
    units := try head.U16(18)
    if units < 16 || units > 16384 {
        fail BadFont(table: Table.Head, at: 18)
    }
    loca_form := try head.U16(50)
    if loca_form > 1 {
        fail BadFont(table: Table.Head, at: 50)
    }
    maxp := try dir.Need("maxp", Table.Maxp)
    glyphs := try maxp.U16(4)
    hhea := try dir.Need("hhea", Table.Hhea)
    widths := try hhea.U16(34)
    if glyphs == 0 || widths == 0 || widths > glyphs {
        fail BadFont(table: Table.Hhea, at: 34)
    }
    hmtx := try dir.Need("hmtx", Table.Hmtx)
    _ = try hmtx.U16(4 * widths - 2)
    loca := try dir.Need("loca", Table.Loca)
    if loca_form == 1 {
        _ = try loca.U32(4 * glyphs)
    } else {
        _ = try loca.U16(2 * glyphs)
    }
    (map, form) := try PickMap(try dir.Need("cmap", Table.Cmap))
    return Face(
        units,
        metrics: try ReadMetrics(
            &hhea,
            try dir.Find("OS/2", Table.Os2),
            try dir.Find("post", Table.Os2),
        ),
        glyphs,
        widths,
        long_loca: loca_form == 1,
        dir,
        map_form: form,
        map,
        loca,
        glyf,
        hmtx,
        kern: (try dir.Find("kern", Table.Kern)) else { Bytes(d: data[..0], table: Table.Kern) },
        gpos: (try dir.Find("GPOS", Table.Gpos)) else { Bytes(d: data[..0], table: Table.Gpos) },
    )
}

// Tables is a font's list of tables: n records of 16 bytes behind start.
plain view struct Tables {
    all: Bytes
    start: int
    n: int
}

// Find is the bytes of the table with a tag of four letters.
Tables.Find(&self, tag: str, table: Table): BadFont!?Bytes from self.all {
    var want := 0
    for b in tag.AsBytes() {
        want = want << 8 | int(b)
    }
    for i in 0..self.n {
        at := self.start + 12 + 16 * i
        if try self.all.U32(at) == want {
            off := try self.all.U32(at + 8)
            size := try self.all.U32(at + 12)
            if off + size > self.all.d.Len() {
                fail BadFont(table: Table.Directory, at)
            }
            return some(Bytes(d: self.all.d[off..off + size], table))
        }
    }
    return none
}

Tables.Need(&self, tag: str, table: Table): BadFont!Bytes from self.all {
    return (try self.Find(tag, table)) else fail BadFont(table, at: 0)
}

// Has reports whether the font has one of the tables.
Tables.Has(&self, tags: []str): bool {
    for tag in tags {
        found := self.Find(tag, Table.Directory) else return false
        if found.IsSome() {
            return true
        }
    }
    return false
}

/// Reports whether the font holds something this kit does not use, so that a
/// program can choose another font or tell its user. O(tables).
export Face.LeavesOut(&self, f: Feature): bool {
    return match f {
        .CubicOutlines { self.dir.Has(&["CFF ", "CFF2"]) }
        .Pictures { self.dir.Has(&["sbix", "CBDT", "EBDT"]) }
        .Color { self.dir.Has(&["COLR", "SVG "]) }
        .Variations { self.dir.Has(&["fvar"]) }
        .Instructions { self.dir.Has(&["fpgm"]) }
        .Substitution { self.dir.Has(&["GSUB"]) }
        .MarkPositions { HasMarkLookups(&self.gpos) }
        .VerticalLines { self.dir.Has(&["vhea"]) }
        // Such a font does not open.
        .Packed | .CharacterMap { false }
    }
}

// The line comes from OS/2 when the font asks for that (fsSelection bit 7),
// else from hhea, as on most systems. Some fonts leave one of them at zero.
ReadMetrics(hhea: &Bytes, os2: ?Bytes, post: ?Bytes): BadFont!Metrics {
    var m := Metrics(
        ascent: try hhea.I16(4),
        descent: try hhea.I16(6),
        gap: try hhea.I16(8),
        ..zero
    )
    if t := os2 {
        version := try t.U16(0)
        if t.d.Len() >= 78 {
            if try t.U16(62) & 0x80 != 0 || (m.ascent == 0 && m.descent == 0) {
                m.ascent = try t.I16(68)
                m.descent = try t.I16(70)
                m.gap = try t.I16(72)
            }
            if m.ascent == 0 && m.descent == 0 {
                m.ascent = try t.U16(74)
                m.descent = -(try t.U16(76))
            }
            m.strikeout_size = try t.I16(26)
            m.strikeout = (try t.I16(28)) - m.strikeout_size / 2
        }
        if version >= 2 && t.d.Len() >= 90 {
            m.x_height = math.Max(try t.I16(86), 0)
            m.cap_height = math.Max(try t.I16(88), 0)
        }
    }
    if t := post {
        if t.d.Len() >= 12 {
            m.underline_size = try t.I16(10)
            m.underline = (try t.I16(8)) - m.underline_size / 2
        }
    }
    return m
}

/// The number of glyphs. Every index below it is one; 0 stands for a
/// character that the font does not have.
export Face.Count(&self): int {
    return self.glyphs
}

/// How far glyph moves the pen, in font units. BadFont for an index that
/// is not below Count. O(1).
export Face.Advance(&self, glyph: int): Error!int {
    try self.CheckGlyph(glyph)
    i := if glyph < self.widths { glyph } else { self.widths - 1 }
    return try self.hmtx.U16(4 * i)
}

// Bearing is where the outline of glyph starts, right of the pen. A font may
// end before the bearings of its last glyphs.
Face.Bearing(&self, glyph: int): ?int {
    at := if glyph < self.widths { 4 * glyph + 2 } else { 4 * self.widths + 2 * (glyph - self.widths) }
    return some(self.hmtx.I16(at) else return none)
}

Face.CheckGlyph(&self, glyph: int): BadFont!void {
    if glyph < 0 || glyph >= self.glyphs {
        fail BadFont(table: Table.Maxp, at: 4)
    }
}
