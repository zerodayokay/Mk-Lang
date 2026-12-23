// Why: a line must keep the order that readers of each script expect, and no
// character may vanish without a sign.
//
// What: SetLine with kerning, both directions, mirrored brackets, marks,
// composed letters, other spellings, other faces, hidden characters;
// NeedsShaping; the search for a font of the system.
//
// How: glyph numbers from left to right, and places as sums of known widths.

import std.fs
import std.math
import std.sim
import std.text

// LineMaker is the basic font with two Hebrew letters and brackets in place of
// boxes that only differ in width.
const GlyphAlef: int = BasicGlyphs
const GlyphBet: int = BasicGlyphs + 1
const GlyphOpen: int = BasicGlyphs + 2
const GlyphClose: int = BasicGlyphs + 3

LineMaker(a: &Arena): OutOfMemory!Maker from a {
    var m := try BasicMaker(a)
    for w in [510, 520, 310, 320] {
        try m.Add(w, try BoxGlyph(a, 50, 0, w - 50, 600))
    }
    m.map = try Map4(a, 3, 1, &[
        Given(' ', GlyphSpace),
        Given('(', GlyphOpen),
        Given(')', GlyphClose),
        Given('A', GlyphA),
        Given('H', GlyphH),
        Given('o', GlyphO),
        Given('x', GlyphX),
        CharGlyph(c: 0xC0, g: GlyphAgrave),
        CharGlyph(c: 0x300, g: GlyphAccent),
        CharGlyph(c: 0x5D0, g: GlyphAlef),
        CharGlyph(c: 0x5D1, g: GlyphBet),
    ])
    return m
}

// Has checks the glyphs of a line and that each stands behind the one before.
Shows(l: &Line, glyphs: []int): bool {
    if l.glyphs.Len() != glyphs.Len() {
        return false
    }
    var pen := 0.0
    for i, g in l.glyphs {
        if g.glyph != glyphs[i] || g.x != pen {
            return false
        }
        pen += g.advance
    }
    return pen == l.width
}

test "a line is the widths and the kerning" (sys: &System) {
    a := sys.arena
    var m := LineMaker(a).Must()
    m.gpos = PairLookups(a, &[Nest(a, &[2, 0, 1], &[
        ListedPairs(a, GlyphA, &[(g: GlyphX, shift: 0, advance: -40)]).Must(),
    ]).Must()]).Must()
    faces := [Face.Open(m.File().Must(), 0).Must()]
    l := SetLine(a, &faces, "xAxA x", 1000.0, text.Direction.Auto).Must()
    Assert(Shows(&l, &[GlyphX, GlyphA, GlyphX, GlyphA, GlyphSpace, GlyphX]))
    Assert(l.width == 550.0 + 600.0 + 550.0 + 640.0 + 250.0 + 550.0)
    Assert(l.glyphs[2].x == 1150.0 && l.glyphs[2].at == 2 && l.glyphs[2].rtl == false)
    small := SetLine(a, &faces, "xAxA x", 10.0, text.Direction.Auto).Must()
    Assert(small.width > 31.39 && small.width < 31.41)
    empty := SetLine(a, &faces, "", 10.0, text.Direction.Auto).Must()
    Assert(empty.glyphs.Len() == 0 && empty.width == 0.0)
}

test "a line grows with the scale of the screen" (sys: &System) {
    a := sys.arena
    f := Face.Open(LineMaker(a).Must().File().Must(), 0).Must()
    faces := [f]
    one := SetLine(a, &faces, "HoxA (Hox)", 13.0, text.Direction.Ltr).Must()
    // At 125, 150, 175 and 200 percent every glyph stands at its place times
    // the scale, so a layout keeps its shape.
    for scale in [1.25, 1.5, 1.75, 2.0] {
        l := SetLine(a, &faces, "HoxA (Hox)", 13.0 * scale, text.Direction.Ltr).Must()
        Assert(l.glyphs.Len() == one.glyphs.Len())
        for i, g in l.glyphs {
            Assert(g.glyph == one.glyphs[i].glyph && math.Abs(g.x - one.glyphs[i].x * scale) < 1.0e-9)
        }
        Assert(math.Abs(l.width - one.width * scale) < 1.0e-9)
    }
}

test "kerning looks past marks and joins signs to their letters" (sys: &System) {
    a := sys.arena
    var m := LineMaker(a).Must()
    m.gpos = PairLookups(a, &[Nest(a, &[2, 0, 2], &[
        ListedPairs(a, GlyphX, &[(g: GlyphA, shift: 0, advance: -40)]).Must(),
        ListedPairs(a, GlyphOpen, &[(g: GlyphX, shift: 5, advance: -7)]).Must(),
    ]).Must()]).Must()
    faces := [Face.Open(m.File().Must(), 0).Must()]
    // The mark of the x stands where it did, and the A moves.
    l := SetLine(a, &faces, "x\u{300}A", 1000.0, text.Direction.Auto).Must()
    Assert(l.glyphs[1].x == 550.0 && l.glyphs[2].x == 510.0 && l.width == 1150.0)
    // The bracket before the first letter has no script of its own.
    s := SetLine(a, &faces, "(x", 1000.0, text.Direction.Auto).Must()
    Assert(s.glyphs[0].x == 5.0 && s.glyphs[1].x == 303.0 && s.width == 853.0)
}

test "text from right to left turns round with its brackets" (sys: &System) {
    a := sys.arena
    faces := [Face.Open(LineMaker(a).Must().File().Must(), 0).Must()]
    // alef ( bet ) x
    s := "\u{5d0}(\u{5d1})x"
    l := SetLine(a, &faces, s, 1000.0, text.Direction.Rtl).Must()
    Assert(Shows(&l, &[GlyphX, GlyphOpen, GlyphBet, GlyphClose, GlyphAlef]))
    Assert(l.glyphs[4].at == 0 && l.glyphs[4].rtl && l.glyphs[0].rtl == false && l.glyphs[0].at == 6)
    left := SetLine(a, &faces, s, 1000.0, text.Direction.Ltr).Must()
    Assert(Shows(&left, &[GlyphOpen, GlyphBet, GlyphClose, GlyphAlef, GlyphX]))
}

test "the old kerning table counts pairs by their place" (sys: &System) {
    a := sys.arena
    var m := LineMaker(a).Must()
    // bet stands left of alef on the line.
    m.kern = Words(a, &[0, 1, 0, 20, 1, 1, 0, 0, 0, GlyphBet, GlyphAlef, -100]).Must()
    faces := [Face.Open(m.File().Must(), 0).Must()]
    l := SetLine(a, &faces, "\u{5d0}\u{5d1}", 1000.0, text.Direction.Auto).Must()
    Assert(Shows(&l, &[GlyphBet, GlyphAlef]) && l.width == 930.0 && l.glyphs[1].x == 420.0)
}

test "marks stay with their letter" (sys: &System) {
    a := sys.arena
    faces := [Face.Open(LineMaker(a).Must().File().Must(), 0).Must()]
    // A and grave have a glyph together, x and grave do not.
    l := SetLine(a, &faces, "A\u{300}x\u{300}o", 1000.0, text.Direction.Auto).Must()
    Assert(Shows(&l, &[GlyphAgrave, GlyphX, GlyphAccent, GlyphO]))
    Assert(l.glyphs[1].at == 3 && l.glyphs[2].at == 3 && l.glyphs[2].x == 1190.0)
    // From right to left a letter still comes before its mark.
    r := SetLine(a, &faces, "\u{5d0}\u{300}\u{5d1}", 1000.0, text.Direction.Auto).Must()
    Assert(Shows(&r, &[GlyphBet, GlyphAlef, GlyphAccent]))
}

test "a character that NFC takes apart stays whole" (sys: &System) {
    a := sys.arena
    var m := LineMaker(a).Must()
    m.map = Map4(a, 3, 1, &[
        Given('\u{5c1}', GlyphAccent),
        Given('\u{5e9}', GlyphX),
        Given('\u{fb2a}', GlyphO),
    ]).Must()
    faces := [Face.Open(m.File().Must(), 0).Must()]
    l := SetLine(a, &faces, "\u{fb2a}", 1000.0, text.Direction.Auto).Must()
    Assert(Shows(&l, &[GlyphO]))
}

test "a missing character shows in its other spelling" (sys: &System) {
    a := sys.arena
    var m := LineMaker(a).Must()
    m.map = Map4(a, 3, 1, &[
        CharGlyph(c: 0xC5, g: GlyphAgrave),
        CharGlyph(c: 0x300, g: GlyphAccent),
        CharGlyph(c: 0x5C1, g: GlyphAccent),
        CharGlyph(c: 0x5E9, g: GlyphX),
    ]).Must()
    faces := [Face.Open(m.File().Must(), 0).Must()]
    // The sign for angstrom, a grave of the same length in bytes, and shin.
    l := SetLine(a, &faces, "\u{212b}", 1000.0, text.Direction.Auto).Must()
    Assert(Shows(&l, &[GlyphAgrave]))
    g := SetLine(a, &faces, "\u{340}", 1000.0, text.Direction.Auto).Must()
    Assert(Shows(&g, &[GlyphAccent]))
    s := SetLine(a, &faces, "\u{fb2a}", 1000.0, text.Direction.Auto).Must()
    Assert(s.glyphs.Len() == 2 && s.glyphs[0].glyph == GlyphX && s.glyphs[1].glyph == GlyphAccent)
}

test "missing characters go to other faces or show a box" (sys: &System) {
    a := sys.arena
    var small := BasicMaker(a).Must()
    small.map = Map4(a, 3, 1, &[Given('x', GlyphO)]).Must()
    faces := [
        Face.Open(small.File().Must(), 0).Must(),
        Face.Open(LineMaker(a).Must().File().Must(), 0).Must(),
    ]
    l := SetLine(a, &faces, "xA?", 1000.0, text.Direction.Auto).Must()
    Assert(Shows(&l, &[GlyphO, GlyphA, 0]))
    Assert(l.glyphs[0].face == 0 && l.glyphs[1].face == 1 && l.glyphs[2].face == 0)
    // A cluster is not divided between faces that have it whole.
    x := SetLine(a, &faces, "x\u{300}", 1000.0, text.Direction.Auto).Must()
    Assert(x.glyphs[0].face == 1 && x.glyphs[1].face == 1)
}

test "spaces and hidden characters" (sys: &System) {
    a := sys.arena
    faces := [Face.Open(LineMaker(a).Must().File().Must(), 0).Must()]
    l := SetLine(
        a,
        &faces,
        "x\t\u{a0}\u{200b}\u{ad}\u{200e}x\r\nx",
        1000.0,
        text.Direction.Auto,
    ).Must()
    Assert(Shows(&l, &[GlyphX, GlyphSpace, GlyphSpace, GlyphX, GlyphSpace, GlyphX]))
}

test "scripts that need more than glyphs are named" () {
    Assert(NeedsShaping("Width 12.75, \u{3b1}\u{416}\u{5d0} \u{4e2d}\u{3042}\u{ac00}").IsNone())
    Assert(NeedsShaping("").IsNone())
    Assert(NeedsShaping("x \u{633}\u{644}").Must() == text.Script.Arabic)
    Assert(NeedsShaping("\u{915}\u{94d}").Must() == text.Script.Devanagari)
    Assert(NeedsShaping("\u{e01}\u{e33}").Must() == text.Script.Thai)
}

test "characters that share one place are named" () {
    // Marks that have no character together with their letter.
    Assert(NeedsShaping("x q\u{323}\u{301}").Must() == text.Script.Latin)
    Assert(NeedsShaping("\u{5e9}\u{5c1}\u{5b8}\u{5dc}").Must() == text.Script.Hebrew)
    Assert(NeedsShaping("\u{fb2a}\u{5b8}").Must() == text.Script.Hebrew)
    Assert(NeedsShaping("\u{3042}\u{3099}").Must() == text.Script.Hiragana)
    Assert(NeedsShaping("\u{1112}\u{119e}\u{11ab}").Must() == text.Script.Hangul)
    // Joined emoji have no script: a family, a flag, a colour of skin, a key.
    Assert(NeedsShaping("\u{1f468}\u{200d}\u{1f469}\u{200d}\u{1f467}").Must() == text.Script.Common)
    Assert(NeedsShaping("\u{1f1e9}\u{1f1ea}").Must() == text.Script.Common)
    Assert(NeedsShaping("\u{1f44d}\u{1f3fd}").Must() == text.Script.Common)
    Assert(NeedsShaping("1\u{fe0f}\u{20e3}").Must() == text.Script.Common)
}

test "characters with a place of their own need no shaping" () {
    // Marks that have a character together with their letter.
    Assert(NeedsShaping("e\u{301} Ti\u{1ebf}ng \u{3b1}\u{313}\u{301}\u{345}").IsNone())
    Assert(NeedsShaping("\u{304b}\u{3099} \u{1112}\u{1161}\u{11ab}").IsNone())
    // One that NFC takes apart.
    Assert(NeedsShaping("\u{fb2a}").IsNone())
    // A sound mark with a width, emoji alone, hidden characters, a line end.
    Assert(NeedsShaping("\u{ff76}\u{ff9e}").IsNone())
    Assert(NeedsShaping("\u{1f600}\u{2764}\u{fe0f}").IsNone())
    Assert(NeedsShaping("a\u{200d}\u{ad}b\r\n").IsNone())
}

test "a letter with thousands of marks is named" (sys: &System) {
    var s := List[u8].New(sys.arena)
    s.Push(0x65).Must()
    for _ in 0..5000 {
        s.Push(0xcc).Must()
        s.Push(0x81).Must()
    }
    Assert(NeedsShaping(str.From(s.Done()[..]).Must()).Must() == text.Script.Latin)
}

test "a font is found by its name below the usual directories" (sys: &System) {
    a := sys.arena
    h := sys.heap
    var sm := sim.Sim.New(a, 1).Must()
    defer sm.Free()
    io := sm.Io()
    fs.MakeDirAll(io, "fonts/truetype/one").Must()
    data := Basic(a).Must()
    more := Join(a, &[data, "tail".AsBytes()]).Must()
    names := ["First.ttf", "Second.ttf"]
    roots := ["absent", "fonts"]
    Assert(SearchFault(h, a, io, &roots, &names) == "none")
    fs.WriteAll(io, "fonts/truetype/one/Second.ttf", data).Must()
    fs.WriteAll(io, "fonts/truetype/one/Other.ttf", more).Must()
    Assert(Search(h, a, io, &roots, &names).Must().data.Len() == data.Len())
    // A better name with a file that is no font does not stop the search.
    fs.WriteAll(io, "fonts/First.ttf", "text".AsBytes()).Must()
    Assert(Search(h, a, io, &roots, &names).Must().data.Len() == data.Len())
    fs.WriteAll(io, "fonts/First.ttf", more).Must()
    Assert(Search(h, a, io, &roots, &names).Must().data.Len() == more.Len())
    // Of two with one name, the smaller path counts.
    fs.WriteAll(io, "fonts/truetype/First.ttf", data).Must()
    Assert(Search(h, a, io, &roots, &names).Must().data.Len() == more.Len())
    fs.MakeDirAll(io, "fonts/A").Must()
    fs.WriteAll(io, "fonts/A/First.ttf", data).Must()
    Assert(Search(h, a, io, &roots, &names).Must().data.Len() == data.Len())
}

SearchFault(h: &Heap, a: &Arena, io: Io, roots: []str, names: []str): str {
    _ = Search(h, a, io, roots, names) else e {
        return match e {
            NoSystemFont { "none" }
            _ { "other" }
        }
    }
    return ""
}

test "the system's own font opens" (sys: &System) {
    a := sys.arena
    f := SystemFont(sys.heap, a, sys.io) else {
        // A machine without fonts, as a server is. Windows always has one.
        Assert(Target.os != Os.Windows)
        return
    }
    face := Face.Open(f.data, f.index).Must()
    faces := [face]
    l := SetLine(a, &faces, "Width 12.75 mm", 13.0, text.Direction.Auto).Must()
    Assert(l.glyphs.Len() == 14 && l.width > 50.0 && l.width < 180.0)
}
