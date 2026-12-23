// Why: without kerning "AV" and "To" fall apart, and fonts store the distances
// in two forms that no single reader of tables covers.
//
// What: Face.Kerning, Kerning.Between and Move.
//
// How: Kerning gathers the pair tables that a script's `kern` feature names in
// `GPOS`, those behind an extension included, or else the pairs of the `kern`
// table. Within one lookup the first table that knows the pair decides, and
// lookups add up. Glyph lists, classes and pairs are sorted, so each table
// costs a binary search.

import std.text

// The most pair tables of one script. Fonts have a few dozen.
const MaxPairTables: int = 4096
const MaxSeenTables: int = 1 << 16

/// How a pair of neighbours moves, in font units.
export struct Move {
    /// Added to the advance of the first glyph, in the order of the text.
    export advance: int
    /// Moves the first glyph itself to the right. Fonts for text from right
    /// to left use it, where the second glyph stands on the other side.
    export shift: int
}

/// The kerning of one face for one script, from Face.Kerning. It is a view of
/// the font's bytes and of the arena it was made in.
export plain view struct Kerning {
    // The whole `GPOS` or `kern` table.
    t: Bytes
    tables: []PairTable
}

struct PairTable {
    // Where it starts in the whole table.
    at: int
    // Tables of one lookup share a number.
    lookup: int
    // The pairs of a `kern` table, or -1 for a table of `GPOS`.
    pairs: int
    // The table's values replace those before it.
    replaces: bool
}

/// Prepares the kerning of a face for text in script. Inherited and Common
/// give the font's default.
///
/// Languages with rules of their own are not told apart. Fails with BadFont
/// for tables outside the font and TooLarge for an unreasonable number of
/// them. O(tables); the list is in a.
export Face.Kerning(
    &self,
    a: &Arena,
    script: text.Script,
): Error!Kerning from self, a {
    var tables := List[PairTable].New(a)
    if self.gpos.d.Len() > 0 {
        try GatherPairs(&self.gpos, a, ScriptTag(script), mut tables)
    }
    if tables.Len() > 0 {
        return Kerning(t: self.gpos, tables: tables.Done()[..])
    }
    if self.kern.d.Len() > 0 {
        try GatherKern(&self.kern, mut tables)
    }
    return Kerning(t: self.kern, tables: tables.Done()[..])
}

/// The number of pair tables; 0 for a font without kerning for the script.
/// O(1).
export Kerning.Tables(&self): int {
    return self.tables.Len()
}

// ByPlace tells that pairs are left and right on the line, as in `kern`, and
// not first and second in the text.
Kerning.ByPlace(&self): bool {
    return self.tables.Len() > 0 && self.tables[0].pairs >= 0
}

/// How left and right move when they stand next to each other in the text,
/// left first. Zero for a pair without kerning, and where a table is
/// damaged. O(tables), each a binary search.
export Kerning.Between(&self, left: int, right: int): Move {
    var sum := Move(advance: 0, shift: 0)
    var done := -1
    for p in self.tables {
        if p.lookup == done {
            continue
        }
        found := self.Look(&p, left, right) else continue
        if m := found {
            done = p.lookup
            if p.replaces {
                sum = m
            } else {
                sum.advance += m.advance
                sum.shift += m.shift
            }
        }
    }
    return sum
}

Kerning.Look(&self, p: &PairTable, left: int, right: int): BadFont!?Move {
    t := try self.t.Part(p.at)
    return if p.pairs >= 0 {
        try KernPair(&t, p.pairs, left, right)
    } else {
        try GposPair(&t, left, right)
    }
}

Tag(s: str): int {
    var t := 0
    for b in s.AsBytes() {
        t = t << 8 | int(b)
    }
    return t
}

// ScriptTag is the name OpenType has for a script whose text needs no shaping.
ScriptTag(s: text.Script): int {
    return Tag(match s {
        text.Script.Latin { "latn" }
        text.Script.Greek { "grek" }
        text.Script.Cyrillic { "cyrl" }
        text.Script.Armenian { "armn" }
        text.Script.Georgian { "geor" }
        text.Script.Hebrew { "hebr" }
        text.Script.Han { "hani" }
        text.Script.Hiragana | text.Script.Katakana { "kana" }
        text.Script.Hangul { "hang" }
        text.Script.Arabic { "arab" }
        text.Script.Thai { "thai" }
        _ { "DFLT" }
    })
}

// ListItem is the offset that a list of tags at at gives for want, or none.
// The records are read in turn, for some fonts do not sort them.
ListItem(t: &Bytes, at: int, want: int): BadFont!?int {
    for i in 0..(try t.U16(at)) {
        if try t.U32(at + 2 + 6 * i) == want {
            return some(at + (try t.U16(at + 6 + 6 * i)))
        }
    }
    return none
}

GatherPairs(g: &Bytes, a: &Arena, script: int, tables: mut List[PairTable]): Error!void {
    scripts := try g.U16(4)
    features := try g.U16(6)
    lookups := try g.U16(8)
    var from_ := try ListItem(g, scripts, script)
    for other in ["DFLT", "latn"] {
        if from_.IsNone() {
            from_ = try ListItem(g, scripts, Tag(other))
        }
    }
    at := from_ else return
    language := try g.U16(at)
    if language == 0 {
        return
    }
    var used := List[int].New(a)
    for i in 0..(try g.U16(at + language + 4)) {
        f := features + 2 + 6 * (try g.U16(at + language + 6 + 2 * i))
        if try g.U32(f) != Tag("kern") {
            continue
        }
        feature := features + (try g.U16(f + 4))
        for k in 0..(try g.U16(feature + 2)) {
            if used.Len() == MaxPairTables {
                fail TooLarge
            }
            try used.Push(try g.U16(feature + 4 + 2 * k))
        }
    }
    // Lookups work in the order of the font's list, each once.
    order := used.Done()
    order.Sort(fn(x: &int, y: &int): bool { return *x < *y })
    var before := -1
    var seen := 0
    for k in order {
        if k == before {
            continue
        }
        before = k
        lookup := lookups + (try g.U16(lookups + 2 + 2 * k))
        kind := try g.U16(lookup)
        n := try g.U16(lookup + 4)
        // Lookups of a wrong file can share the same bytes many times.
        seen += n
        if seen > MaxSeenTables {
            fail TooLarge
        }
        for i in 0..n {
            var sub := lookup + (try g.U16(lookup + 6 + 2 * i))
            var what := kind
            if kind == ExtensionLookup {
                what = try g.U16(sub + 2)
                sub += try g.U32(sub + 4)
            }
            if what != PairLookup {
                continue
            }
            if tables.Len() == MaxPairTables {
                fail TooLarge
            }
            try tables.Push(PairTable(at: sub, lookup: k, pairs: -1, replaces: false))
        }
    }
}

const PairLookup: int = 2
const ExtensionLookup: int = 9

// HasMarkLookups reports whether a font places marks.
HasMarkLookups(g: &Bytes): bool {
    features := g.U16(6) else return false
    m := ListItem(g, features, Tag("mark")) else return false
    return m.IsSome()
}

// The two values a pair table can give for the first glyph.
const ValueShift: int = 0x1
const ValueAdvance: int = 0x4

// ValueSize is the size of a value record with the fields that form names.
ValueSize(form: int): int {
    var n := 0
    for i in 0..8 {
        n += 2 * (form >> i & 1)
    }
    return n
}

ReadMove(t: &Bytes, at: int, form: int): BadFont!Move {
    return Move(
        advance: if form & ValueAdvance != 0 { try t.I16(at + ValueSize(form & 0x3)) } else { 0 },
        shift: if form & ValueShift != 0 { try t.I16(at) } else { 0 },
    )
}

// GposPair is a pair's move in one table, or none when the next table of the
// lookup is to be asked.
GposPair(t: &Bytes, left: int, right: int): BadFont!?Move {
    form := try t.U16(0)
    i := (try Covered(t, try t.U16(2), left)) else return none
    first := try t.U16(4)
    size := ValueSize(first) + ValueSize(try t.U16(6))
    if form == 1 {
        if i >= (try t.U16(8)) {
            return none
        }
        set := try t.U16(10 + 2 * i)
        var lo := 0
        var hi := try t.U16(set)
        for lo < hi {
            mid := (lo + hi) / 2
            at := set + 2 + mid * (2 + size)
            g := try t.U16(at)
            if g == right {
                return some(try ReadMove(t, at + 2, first))
            }
            if g < right {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        return none
    }
    if form != 2 {
        return none
    }
    c1 := try ClassOf(t, try t.U16(8), left)
    c2 := try ClassOf(t, try t.U16(10), right)
    n2 := try t.U16(14)
    if c1 >= (try t.U16(12)) || c2 >= n2 {
        return none
    }
    return some(try ReadMove(t, 16 + (c1 * n2 + c2) * size, first))
}

// Covered is the place of a glyph in a sorted list of glyphs or of ranges.
Covered(t: &Bytes, at: int, glyph: int): BadFont!?int {
    ranges := try t.U16(at) == 2
    size := if ranges { 6 } else { 2 }
    var lo := 0
    var hi := try t.U16(at + 2)
    for lo < hi {
        mid := (lo + hi) / 2
        p := at + 4 + size * mid
        start := try t.U16(p)
        end := if ranges { try t.U16(p + 2) } else { start }
        if glyph > end {
            lo = mid + 1
        } else if glyph < start {
            hi = mid
        } else {
            return some(if ranges { (try t.U16(p + 4)) + glyph - start } else { mid })
        }
    }
    return none
}

// ClassOf is a glyph's class; every glyph without one is in class 0.
ClassOf(t: &Bytes, at: int, glyph: int): BadFont!int {
    if try t.U16(at) == 1 {
        start := try t.U16(at + 2)
        if glyph < start || glyph - start >= (try t.U16(at + 4)) {
            return 0
        }
        return try t.U16(at + 6 + 2 * (glyph - start))
    }
    var lo := 0
    var hi := try t.U16(at + 2)
    for lo < hi {
        mid := (lo + hi) / 2
        p := at + 4 + 6 * mid
        if glyph > (try t.U16(p + 2)) {
            lo = mid + 1
        } else if glyph < (try t.U16(p)) {
            hi = mid
        } else {
            return try t.U16(p + 4)
        }
    }
    return 0
}

// GatherKern lists the horizontal pair lists of a `kern` table, in the form of
// Windows or of Apple. Its lengths are not used: a list over 64 KiB has a
// wrong one in the form of Windows.
GatherKern(k: &Bytes, tables: mut List[PairTable]): Error!void {
    apple := try k.U16(0) == 1
    n := if apple { try k.U32(4) } else { try k.U16(2) }
    var at := if apple { 8 } else { 4 }
    head := if apple { 8 } else { 6 }
    for i in 0..n {
        if tables.Len() == MaxPairTables {
            fail TooLarge
        }
        size := if apple { try k.U32(at) } else { try k.U16(at + 2) }
        how := try k.U16(at + 4)
        form := if apple { how & 0xFF } else { how >> 8 }
        // Across the line, vertical, for one form of a variable font, or a
        // least distance: none of them is a pair's kerning.
        usual := if apple { how & 0xE000 == 0 } else { how & 0x7 == 1 }
        if form == 0 && usual {
            try tables.Push(PairTable(
                at: at + head,
                lookup: i,
                pairs: try k.U16(at + head),
                replaces: !apple && how & 0x8 != 0,
            ))
        }
        if size < head {
            return
        }
        at += size
    }
}

// KernPair searches a list of pairs: 8 bytes of numbers, then for each pair
// the two glyphs and the distance.
KernPair(t: &Bytes, pairs: int, left: int, right: int): BadFont!?Move {
    want := left << 16 | right
    var lo := 0
    var hi := pairs
    for lo < hi {
        mid := (lo + hi) / 2
        at := 8 + 6 * mid
        pair := try t.U32(at)
        if pair == want {
            return some(Move(advance: try t.I16(at + 4), shift: 0))
        }
        if pair < want {
            lo = mid + 1
        } else {
            hi = mid
        }
    }
    return none
}
