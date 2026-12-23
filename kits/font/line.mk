// Why: between a text and its glyphs lie the order of mixed directions,
// kerning, and characters that the first font does not have.
//
// What: SetLine with Line and Placed, and NeedsShaping.
//
// How: std.text gives the levels and the order of the runs, the clusters, the
// mirrored forms and the composed form of a cluster. A cluster goes to the
// first face that has all of it. Each character becomes one glyph: there are
// no ligatures, no joined forms and no marks placed by the font.

import std.mem
import std.text

/// A glyph on a line.
export struct Placed {
    /// The index of its face in the list given to SetLine.
    export face: int
    /// The glyph in that face; 0 for a character that no face has.
    export glyph: int
    /// Where the pen stands for it, in pixels from the start of the line.
    export x: f64
    /// How far it moves the pen, kerning included.
    export advance: f64
    /// The byte offset of its cluster in the text.
    export at: int
    /// Whether it is part of text that runs from right to left.
    export rtl: bool
}

/// The glyphs of a line from left to right.
export view struct Line {
    export glyphs: []Placed
    /// The width of the whole line in pixels.
    export width: f64
}

/// Sets text as one line at size pixels per em, from left to right as it is
/// to be drawn. dir is the direction of the paragraph.
///
/// The first of faces that has a character draws it, and the first of all
/// shows its glyph 0 for one that none has. Tabs and line ends count as
/// spaces; format characters draw nothing. Each character is a glyph of its
/// own, and NeedsShaping tells for which texts that is not enough.
///
/// Panics without a face. Fails with BadFont for a font whose kerning or
/// widths are damaged, and with TooLarge for a size that Drawing refuses.
/// O(text x faces); the line is in a.
export SetLine(
    a: &Arena,
    faces: []Face,
    s: str,
    size: f64,
    dir: text.Direction,
): Error!Line from a {
    Assert(faces.Len() > 0)
    if !(size > 0.0) || !(size <= MaxSize) {
        fail TooLarge
    }
    var work := try a.Sub()
    defer work.Free()
    levels := try text.BidiLevels(&work, s, dir)
    var setter := Setter(
        faces,
        size,
        kernings: List[FaceKerning].New(&work),
        pen: 0.0,
    )
    var out := List[Placed].New(a)
    for run in try levels.Line(&work, 0, s.Len()) {
        try setter.Run(&work, s, run, mut out)
    }
    return Line(glyphs: out.Done()[..], width: setter.pen)
}

view struct Setter {
    faces: []Face
    size: f64
    kernings: List[FaceKerning]
    pen: f64
}

plain view struct FaceKerning {
    face: int
    script: text.Script
    k: Kerning
}

// Item is a glyph before it has a place, in the order of the text.
struct Item {
    face: int
    glyph: int
    advance: f64
    shift: f64
    at: int
    script: text.Script
    // Not the first of its cluster.
    follows: bool
}

Setter.Run(mut self, a: &Arena, s: str, run: text.Run, out: mut List[Placed]): Error!void {
    rtl := run.level & 1 != 0
    var items := List[Item].New(a)
    var script := text.Script.Common
    var clusters := text.Graphemes(s[run.start..run.end])
    var at := run.start
    for c := clusters.Next() {
        try self.Cluster(a, c, at, rtl, mut script, mut items)
        at += c.Len()
    }
    // What comes before the first letter belongs to its script.
    for i in 0..items.Len() {
        if items[i].script != text.Script.Common {
            break
        }
        items[i].script = script
    }
    try self.Kern(a, mut items, rtl)
    n := items.Len()
    var i := 0
    for i < n {
        // From right to left the clusters turn round, but not a letter and its
        // marks.
        var from_ := i
        if rtl {
            from_ = n - 1 - i
            for items[from_].follows {
                from_ -= 1
            }
        }
        var k := from_
        for k == from_ || (k < n && items[k].follows) {
            m := items[k]
            try out.Push(Placed(
                face: m.face,
                glyph: m.glyph,
                x: self.pen + m.shift,
                advance: m.advance,
                at: m.at,
                rtl,
            ))
            self.pen += m.advance
            k += 1
        }
        i += k - from_
    }
}

// Cluster adds the glyphs of one cluster.
Setter.Cluster(
    mut self,
    a: &Arena,
    whole: str,
    at: int,
    rtl: bool,
    script: mut text.Script,
    items: mut List[Item],
): Error!void {
    var c := whole
    var face := self.FaceForAll(c, rtl)
    if c.Len() > 1 {
        // A letter with marks often has a glyph in its composed form. NFC also
        // takes characters apart, such as U+FB2A: that is only for a font
        // without a glyph for the whole.
        composed := try text.Normalize(a, c, text.Form.Nfc)
        if face.IsNone() || Sharing(composed) < Sharing(c) {
            if f := self.FaceForAll(composed, rtl) {
                c = composed
                face = some(f)
            }
        }
    }
    var follows := false
    for x in c.Scalars() {
        if IsHidden(x) || (x == '\r' && c.Len() > 1) {
            continue
        }
        own := text.ScriptOf(x)
        if own != text.Script.Common && own != text.Script.Inherited {
            *script = own
        }
        shown := Shown(x, rtl)
        f := face else { self.FaceFor(shown) else { 0 } }
        glyph := self.faces[f].Glyph(shown) else { 0 }
        advance := Cast[f64](try self.faces[f].Advance(glyph)) * self.Scale(f)
        try items.Push(Item(face: f, glyph, advance, shift: 0.0, at, script: *script, follows))
        follows = true
    }
}

// Kern moves neighbours of one face and script.
Setter.Kern(mut self, a: &Arena, items: mut List[Item], rtl: bool): Error!void {
    n := items.Len()
    var i := 0
    for i < n {
        // The pair is the letters; the marks of the first stay with it.
        var next := i + 1
        for next < n && items[next].follows {
            next += 1
        }
        if next < n && items[i].face == items[next].face && items[i].script == items[next].script {
            f := items[i].face
            k := try self.KerningOf(a, f, items[i].script)
            scale := self.Scale(f)
            if rtl && k.ByPlace() {
                m := k.Between(items[next].glyph, items[i].glyph)
                items[next].advance += Cast[f64](m.advance) * scale
            } else {
                m := k.Between(items[i].glyph, items[next].glyph)
                items[next - 1].advance += Cast[f64](m.advance) * scale
                for j in i..next {
                    items[j].shift += Cast[f64](m.shift) * scale
                }
            }
        }
        i = next
    }
}

Setter.KerningOf(mut self, a: &Arena, face: int, script: text.Script): Error!Kerning {
    for k in self.kernings {
        if k.face == face && k.script == script {
            return k.k
        }
    }
    k := try self.faces[face].Kerning(a, script)
    try self.kernings.Push(FaceKerning(face, script, k))
    return k
}

Setter.Scale(&self, face: int): f64 {
    return self.size / Cast[f64](self.faces[face].units)
}

// FaceFor is the first face that has c.
Setter.FaceFor(&self, c: char): ?int {
    for i in 0..self.faces.Len() {
        if self.faces[i].Glyph(c).IsSome() {
            return some(i)
        }
    }
    return none
}

// FaceForAll is the first face that has every visible character of a cluster.
Setter.FaceForAll(&self, c: str, rtl: bool): ?int {
    for i in 0..self.faces.Len() {
        var all := true
        for x in c.Scalars() {
            if !IsHidden(x) && self.faces[i].Glyph(Shown(x, rtl)).IsNone() {
                all = false
                break
            }
        }
        if all {
            return some(i)
        }
    }
    return none
}

// IsHidden tells the characters that only steer other ones.
IsHidden(c: char): bool {
    return text.Has(c, text.Property.DefaultIgnorableCodePoint)
}

// Sharing counts the characters of a cluster that share one place on the line.
// The sound marks of halfwidth Katakana have a place of their own.
Sharing(c: str): int {
    var n := 0
    for x in c.Scalars() {
        if !IsHidden(x) && x != '\r' && x != '\u{ff9e}' && x != '\u{ff9f}' {
            n += 1
        }
    }
    return n
}

// Shown is the character whose glyph stands for c.
Shown(c: char, rtl: bool): char {
    if c == '\u{a0}' || c == '\u{2028}' || c == '\u{2029}' || text.CategoryOf(c) == text.Category.Control {
        return ' '
    }
    if rtl {
        return text.Mirror(c) else { c }
    }
    return c
}

/// The script of the first part of s that SetLine cannot set as readers expect
/// it; none when one glyph for each character does well. There are two reasons:
///
/// - The letters of the script join, change places or stack, such as Arabic or
///   Devanagari. Those of Latin, Greek, Cyrillic, Armenian, Georgian, Hebrew,
///   Chinese, Japanese, Korean and a few more do not.
/// - Characters share one place, and Unicode has no single character for them:
///   Hebrew letters with points, or a letter with an unusual mark. Emoji that
///   are joined, flags among them, have the script Common.
///
/// It does not ask whether a font has the glyphs. O(s); allocates nothing.
export NeedsShaping(s: str): ?text.Script {
    for c in text.Graphemes(s) {
        var script := text.Script.Common
        for x in c.Scalars() {
            own := text.ScriptOf(x)
            if !IsPlain(own) {
                return some(own)
            }
            if own != text.Script.Common && own != text.Script.Inherited {
                script = own
            }
        }
        if Sharing(c) > 1 && !Joins(c) {
            return some(script)
        }
    }
    return none
}

// IsPlain tells the scripts whose letters keep their form and their order.
IsPlain(s: text.Script): bool {
    return match s {
        .Common | .Inherited | .Unknown { true }
        .Latin | .Greek | .Cyrillic | .Armenian | .Georgian | .Hebrew { true }
        .Han | .Hiragana | .Katakana | .Hangul | .Bopomofo | .Yi { true }
        .Ethiopic | .Cherokee | .CanadianAboriginal | .Coptic | .Gothic { true }
        .Runic | .Ogham | .Tifinagh | .Lisu | .Vai | .Deseret | .Braille { true }
        _ { false }
    }
}

// Joins tells whether a cluster has a composed form of one character. The
// buffer holds an arena's first chunk. A cluster that does not fit has far more
// characters than any that composes to one.
Joins(c: str): bool {
    var buf: [4096 + 64]u8 = [0; 4096 + 64]
    fixed := mem.Fixed.New(mut buf[..])
    a := Arena.NewIn(fixed.Alloc()) else return false
    defer a.Free()
    composed := text.Normalize(&a, c, text.Form.Nfc) else return false
    return Sharing(composed) == 1
}
