// Why: text is characters and a font holds glyphs.
//
// What: Face.Glyph and the choice of a character map.
//
// How: the map with the most of Unicode wins: form 12, then form 4 or 6 of the
// Unicode or the Windows platform, then a symbol font's own map, whose
// characters are also reached at U+F000. Both large forms are sorted, so a
// lookup is a binary search. A damaged map gives wrong or no glyphs and never
// a read outside it.

// PickMap is the best map of a `cmap` table and its form.
PickMap(cmap: Bytes): Error!(map: Bytes, form: int) from cmap {
    var best := 0
    var at := 0
    for i in 0..(try cmap.U16(2)) {
        platform := try cmap.U16(4 + 8 * i)
        encoding := try cmap.U16(6 + 8 * i)
        off := try cmap.U32(8 + 8 * i)
        form := cmap.U16(off) else continue
        rank := if platform != 0 && platform != 3 {
            0
        } else if form == 12 && (platform == 0 || encoding == 10) {
            4
        } else if form == 4 && (platform == 0 || encoding == 1) {
            3
        } else if form == 6 && (platform == 0 || encoding == 1) {
            2
        } else if form == 4 && encoding == 0 {
            1
        } else {
            0
        }
        if rank > best {
            best = rank
            at = off
        }
    }
    if best == 0 {
        fail Unsupported(what: Feature.CharacterMap)
    }
    map := try cmap.Part(at)
    return (map, form: if best == 1 { SymbolForm } else { try map.U16(0) })
}

// SymbolForm is form 4 with characters from U+F000 on.
const SymbolForm: int = -4

/// The glyph of a character, or none when the font has none. Draw glyph 0
/// in its place, or ask another font. O(log n) of the map's ranges.
export Face.Glyph(&self, c: char): ?int {
    x := Cast[int](Cast[u32](c))
    g := match self.map_form {
        12 { self.Range12(x) }
        4 { self.Range4(x) }
        6 { self.Range6(x) }
        _ { self.Symbol(x) }
    } else return none
    return if g > 0 && g < self.glyphs { some(g) } else { none }
}

Face.Symbol(&self, x: int): BadFont!int {
    g := try self.Range4(x)
    return if g == 0 && x < 0x100 { try self.Range4(0xF000 + x) } else { g }
}

Face.Range12(&self, x: int): BadFont!int {
    m := &self.map
    var lo := 0
    var hi := try m.U32(12)
    for lo < hi {
        mid := (lo + hi) / 2
        at := 16 + 12 * mid
        if x > (try m.U32(at + 4)) {
            lo = mid + 1
        } else if x < (try m.U32(at)) {
            hi = mid
        } else {
            return (try m.U32(at + 8)) + x - (try m.U32(at))
        }
    }
    return 0
}

Face.Range4(&self, x: int): BadFont!int {
    if x > 0xFFFF {
        return 0
    }
    m := &self.map
    n := (try m.U16(6)) / 2
    var lo := 0
    var hi := n
    for lo < hi {
        mid := (lo + hi) / 2
        if x > (try m.U16(14 + 2 * mid)) {
            lo = mid + 1
        } else {
            hi = mid
        }
    }
    if lo == n {
        return 0
    }
    start := try m.U16(16 + 2 * n + 2 * lo)
    if x < start {
        return 0
    }
    delta := try m.U16(16 + 4 * n + 2 * lo)
    at := 16 + 6 * n + 2 * lo
    skip := try m.U16(at)
    if skip == 0 {
        return (x + delta) & 0xFFFF
    }
    g := try m.U16(at + skip + 2 * (x - start))
    return if g == 0 { 0 } else { (g + delta) & 0xFFFF }
}

Face.Range6(&self, x: int): BadFont!int {
    first := try self.map.U16(6)
    if x < first || x - first >= (try self.map.U16(8)) {
        return 0
    }
    return try self.map.U16(10 + 2 * (x - first))
}
