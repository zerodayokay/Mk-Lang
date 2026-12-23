# font

Text for programs that draw their own surface: TrueType fonts, lines of text, and glyphs as coverage in an atlas.

Use `mk install --kit font` or add `pkg.Dep(name: "font", kit: "font")` to your package. The kit is plain Mk over the font's bytes. It treats a font file as hostile input. Only `SystemFont` on Windows calls the system, from the one `unsafe` module.

## Draw a line

```mk
import font
import std.text

// Ink mixes one line of black text into gray pixels, width for each row, and
// returns how long the line is.
Ink(
    sys: &System,
    pixels: mut []u8,
    width: int,
    s: str,
): font.NoSystemFont|Canceled|font.Error!f64 {
    a := sys.arena
    size := 13.0
    file := try font.SystemFont(sys.heap, a, sys.io)
    faces := [try font.Face.Open(file.data, file.index)]
    rows := try faces[0].RowFit(a, size)
    contrast := font.Contrast(0.5)
    var atlas := try font.Atlas.New(a, 512, 512)
    line := try font.SetLine(a, &faces, s, size, text.Direction.Auto)
    for g in line.glyphs {
        // The pen starts at column 8, and the baseline is row 20.
        found := try atlas.Glyph(&faces[g.face], g.face, g.glyph, size, &rows, 8.0 + g.x, 20.0)
        p := found else continue
        for y in 0..p.height {
            for x in 0..p.width {
                at := (p.to_y + y) * width + p.to_x + x
                c := int(contrast[int(atlas.Pixels()[(p.from_y + y) * 512 + p.from_x + x])])
                pixels[at] = Cast[u8](int(pixels[at]) * (255 - c) / 255)
            }
        }
    }
    return line.width
}
```

A program keeps the faces, the rows of each size and the atlas, and sets a line again only when its text changes. With a graphics adapter, upload the part that `Atlas.Changed` names and draw one rectangle for each `Place`. The example draws inside its picture only: cut the rectangles where text can reach the edge.

## Parts

| Call | Gives |
| --- | --- |
| `SystemFont` | The file and face number of the system's usual font |
| `Faces`, `Face.Open` | The number of fonts in a file, and one of them |
| `Face.Glyph`, `Advance`, `metrics` | From a character to a glyph, its width, the heights of a line |
| `Face.Kerning`, `Kerning.Between` | How a pair of glyphs moves, from `GPOS` or `kern` |
| `Face.Outline`, `Outline.Segments` | Points, or lines and curves of the second degree, in font units |
| `Outline.Box`, `Outline.Draw` | The pixels a glyph touches, and its coverage in your memory |
| `Face.RowFit`, `Outline.Fit` | Clear rows for small text |
| `Contrast` | A table that makes thin ink stronger |
| `SetLine` | Glyphs from left to right with places, for one line |
| `Atlas` | Many glyphs in one picture |

- Sizes are pixels per em. `Face.units` font units are one em.
- For a scaled screen, multiply the size: text of 13 pixels is `13.0 * scale`, at 125 percent 16.25. Widths and places grow by the same factor. Make a `RowFit` for each size, and make the lines again when a window reports a new scale. Do not stretch drawn text.
- A `Face` is a view of the bytes given to `Face.Open`. Copying it is cheap. The bytes must outlive it.
- `Outline.Draw` writes the exact share of each pixel that the outline covers, from 0 to 255, at any place inside a pixel. An `Atlas` rounds the pen to quarters of a pixel across and to whole rows.
- Coverage is a share of area. Mix ink and ground with it. `Contrast(0.5)` comes close to the text of desktop systems.
- `RowFit` moves the common heights of letters and their flat strokes to whole rows. Widths and distances do not change. Use it up to about 24 pixels, with the baseline on a whole row.
- A full `Atlas` answers `none`. Draw what is placed, then `Clear` it, or use a second one.

## Lines

`SetLine` takes one line. Break the text with `text.LineBreaks` before, and measure with `Line.width`. It orders mixed directions with `text.BidiLevels`, mirrors brackets, and applies kerning between neighbours of one face, one script and one direction. A letter with marks becomes its composed form when a face has a glyph for it. The first face of the list that has a whole cluster draws it, so put fonts for other scripts behind the first. A character that no face has shows glyph 0 of the first.

## What it does not do

`Face.LeavesOut` tells which of these a font has. `NeedsShaping` tells whether a text needs more than this kit, and names the script of the first such place. For joined emoji and flags that is `Common`.

| Not supported | What happens |
| --- | --- |
| Cubic outlines, `CFF ` and `CFF2` | Without `glyf` the font does not open: `Unsupported(Feature.CubicOutlines)` |
| WOFF and WOFF2 | The font does not open: `Unsupported(Feature.Packed)` |
| Shaping: ligatures, joined, reordered and stacked forms of `GSUB` | One glyph for each character. Arabic, Syriac, the scripts of India and Southeast Asia and others are not readable this way |
| Marks placed by `GPOS` | A mark stands where its own outline puts it, so Hebrew points and marks without a composed letter can be out of place |
| Emoji joined from several characters, flags | Each character shows on its own |
| Kerning rules for one language, or that look at more than two glyphs | The script's default pairs apply |
| Axes of variable fonts, `fvar` | The default form is drawn |
| The font's instructions, `fpgm` | They do not run. `RowFit` is the kit's own way |
| Colour, SVG and picture glyphs | The plain outline is drawn |
| Colour fringes (subpixel rendering) | Coverage is gray |
| Lines from top to bottom, `vhea` | Lines run across |

On Linux, `SystemFont` looks for the file names of common interface fonts in the system's font directories. It does not ask fontconfig and does not read the person's settings.

## Limits

A glyph has at most `MaxPoints` points, `MaxParts` parts and 8 levels of parts, and a drawing at most `MaxPixels` pixels. Anything beyond is `TooLarge`. Reads outside a table are `BadFont` with the table and the offset. No font makes the kit panic. `Face.Open` checks the headers, and a damaged glyph fails when it is used, so one bad glyph does not cost the rest of the font.

`Face.Open` allocates nothing. Outlines, lines and kernings go into the arena you pass, and scratch memory is freed before a call returns.

## Verification

`mk test --strict kits/font` builds small fonts and checks every number, cuts and changes them at every byte, and compares pixels with areas from a formula. `mk test --fuzz fuzz_font kits/font` goes on from the saved fonts. `TestFontGdi` in `std` compares all characters, widths and outlines of installed fonts with GDI, a reader of another origin.
