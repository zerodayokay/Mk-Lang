// Why: the example of the Kit's documentation must draw what it promises.
// What: one line of text in gray pixels with the font of the system.
// How: draw black on white, and look at where ink is and where none may be.
// Ink is the example of kits/font/README.md, word for word.

import font
import std.math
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

test "Font client draws a line with the system's font" (sys: &System) {
    width := 200
    var pixels := sys.arena.Slice[u8](width * 32).Must()
    for i in 0..pixels.Len() {
        pixels[i] = 255
    }
    long := Ink(sys, mut pixels[..], width, "Width 12.75 mm") else e {
        match e {
            // A server without fonts has nothing to draw with.
            font.NoSystemFont {
                Assert(Target.os != Os.Windows)
                return
            }
            _ {
                Assert(false)
                return
            }
        }
    }
    // Any font of the system: ink is where the line is, at both of its ends,
    // and nowhere else.
    end := 8 + Cast[int](long)
    Assert(end > 60 && end < width - 10)
    var first := width
    var last := 0
    for i, v in pixels {
        if v == 255 {
            continue
        }
        Assert(i / width >= 3 && i / width < 28)
        first = math.Min(first, i % width)
        last = math.Max(last, i % width)
    }
    Assert(first >= 6 && first < 12 && last > end - 5 && last <= end + 2)
}
