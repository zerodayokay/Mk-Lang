// Why: a PNG with 16 bits, a palette, few bits, a color for holes or seven passes
// must give the same pixels as a plain one, and a wrong one must be refused.
// What: tests of DecodePng over every color type and depth, with and without
// interlacing and holes, and over what may be wrong with a palette and with tRNS;
// tests of EncodePng and Compare with 16 bits.
// How: PngSheet writes files from a function of column, row and channel. Which
// pass a pixel belongs to comes from the picture in RFC 2083 section 2.6, not
// from the starts and steps that the decoder uses.

import std.compress
import std.mem

// The pass of each pixel in a square of 8 by 8.
const PassPicture: []u8 = [
    1, 6, 4, 6, 2, 6, 4, 6,
    7, 7, 7, 7, 7, 7, 7, 7,
    5, 6, 5, 6, 5, 6, 5, 6,
    7, 7, 7, 7, 7, 7, 7, 7,
    3, 6, 4, 6, 3, 6, 4, 6,
    7, 7, 7, 7, 7, 7, 7, 7,
    5, 6, 5, 6, 5, 6, 5, 6,
    7, 7, 7, 7, 7, 7, 7, 7,
]

const NoBytes: []u8 = []

type Chunk = (tag: u32, body: []u8)

const NoChunks: []Chunk = []

// PngSheet is an image to write: its header and what lies in the chunks around
// its pixels.
view struct PngSheet {
    width: int
    height: int
    ctype: u8
    depth: int
    is_interlaced: bool
    before: []Chunk
    after: []Chunk
}

NewSheet(width: int, height: int, ctype: u8, depth: int): PngSheet {
    return PngSheet(
        width,
        height,
        ctype,
        depth,
        is_interlaced: false,
        before: NoChunks,
        after: NoChunks,
    )
}

PngSheet.Channels(&self): int {
    return match self.ctype {
        2 { 3 }
        4 { 2 }
        6 { 4 }
        _ { 1 }
    }
}

// SheetSample is the number that a test file stores.
SheetSample(x: int, y: int, channel: int, depth: int): int {
    v := x * 9173 + y * 5449 + channel * 30_011 + x * y * 61 + 77
    return v & ((1 << Trunc[u32](depth)) - 1)
}

// PackedRow returns the samples of row y that belong to a pass, or all of them
// for pass 0.
PngSheet.PackedRow(&self, a: &Arena, y: int, pass: int): OutOfMemory![]u8 from a {
    var out := List[u8].New(a)
    var held: u32 = 0
    var bits := 0
    for x in 0..self.width {
        if pass != 0 && int(PassPicture[(y % 8) * 8 + x % 8]) != pass {
            continue
        }
        for c in 0..self.Channels() {
            v := Trunc[u32](SheetSample(x, y, c, self.depth))
            for i in 0..self.depth {
                held = (held << 1) | ((v >> Trunc[u32](self.depth - 1 - i)) & 1)
                bits += 1
                if bits == 8 {
                    try out.Push(Trunc[u8](held))
                    held = 0
                    bits = 0
                }
            }
        }
    }
    if bits != 0 {
        try out.Push(Trunc[u8](held << Trunc[u32](8 - bits)))
    }
    return out.Done()[..]
}

// Rows returns the filtered rows of all passes. The filters take turns.
PngSheet.Rows(&self, a: &Arena): OutOfMemory![]u8 from a {
    var out := List[u8].New(a)
    whole := self.Channels() * self.depth
    step := if whole < 8 { 1 } else { whole / 8 }
    for pass in if self.is_interlaced { 1 } else { 0 }.. if self.is_interlaced { 8 } else { 1 } {
        var above := NoBytes
        var count := pass
        for y in 0..self.height {
            row := try self.PackedRow(a, y, pass)
            if row.Len() == 0 {
                continue
            }
            filter := count % 5
            count += 1
            try out.Push(Trunc[u8](filter))
            for i in 0..row.Len() {
                left: u8 = if i >= step { row[i - step] } else { 0 }
                up: u8 = if above.Len() > 0 { above[i] } else { 0 }
                corner: u8 = if i >= step && above.Len() > 0 { above[i - step] } else { 0 }
                guess: u8 = match filter {
                    0 { 0 }
                    1 { left }
                    2 { up }
                    3 { Trunc[u8]((int(left) + int(up)) / 2) }
                    _ { PaethPred(left, up, corner) }
                }
                try out.Push(row[i] -% guess)
            }
            above = row
        }
    }
    return out.Done()[..]
}

// File returns the PNG around these filtered rows.
PngSheet.File(&self, a: &Arena, rows: []u8): OutOfMemory![]u8 from a {
    packed := try compress.Zlib(a, rows)
    var total := 8 + 25 + 12 + packed.Len() + 12
    for list in [self.before, self.after] {
        for chunk in list {
            total += 12 + chunk.body.Len()
        }
    }
    out := try a.Slice[u8](total)
    (mut out[..8]).CopyFrom(&PngSig)
    var head: [13]u8 = [0; 13]
    PutBe32(mut head, 0, Trunc[u32](self.width))
    PutBe32(mut head, 4, Trunc[u32](self.height))
    head[8] = Trunc[u8](self.depth)
    head[9] = self.ctype
    head[12] = if self.is_interlaced { 1 } else { 0 }
    var pos := WriteChunk(out, 8, TagIhdr, &head)
    for chunk in self.before {
        pos = WriteChunk(out, pos, chunk.tag, chunk.body)
    }
    pos = WriteChunk(out, pos, TagIdat, packed)
    for chunk in self.after {
        pos = WriteChunk(out, pos, chunk.tag, chunk.body)
    }
    _ = WriteChunk(out, pos, TagIend, NoBytes)
    return out[..]
}

// SheetPalette returns three bytes for each of the colors.
SheetPalette(a: &Arena, colors: int): OutOfMemory![]u8 from a {
    out := try a.Slice[u8](colors * 3)
    for i in 0..colors {
        out[i * 3] = Trunc[u8](i * 7 + 1)
        out[i * 3 + 1] = Trunc[u8](255 - i)
        out[i * 3 + 2] = Trunc[u8](i * 91)
    }
    return out[..]
}

// AssertStored checks one channel of a decoded pixel against a stored sample.
AssertStored(img: &Image, at: int, v: int, depth: int) {
    if depth == 16 {
        Assert(int(img.data[at * 2]) == v % 256 && int(img.data[at * 2 + 1]) == v / 256)
    } else {
        // The greatest number of so many bits is white.
        Assert(int(img.data[at]) * ((1 << Trunc[u32](depth)) - 1) == v * 255)
    }
}

test "PNG forms with colors in place decode to what was stored" (sys: &System) {
    for (ctype, depth) in [(ctype: u8(0), depth: 1), (ctype: 0, depth: 2), (ctype: 0, depth: 4),
        (ctype: 0, depth: 8), (ctype: 0, depth: 16), (ctype: 2, depth: 8), (ctype: 2, depth: 16),
        (ctype: 4, depth: 8), (ctype: 4, depth: 16), (ctype: 6, depth: 8), (ctype: 6, depth: 16)] {
        for (width, height) in [(width: 1, height: 1), (width: 3, height: 5), (width: 5, height: 1),
            (width: 9, height: 17), (width: 16, height: 8)] {
            for is_interlaced in [false, true] {
                var ar := try Arena.New(sys.heap)
                defer ar.Free()
                var sheet := NewSheet(width, height, ctype, depth)
                sheet.is_interlaced = is_interlaced
                img := try DecodePng(
                    &ar,
                    try sheet.File(&ar, try sheet.Rows(&ar)),
                    DefaultDecodeLimits,
                )
                channels := match ctype {
                    0 { 1 }
                    2 { 3 }
                    _ { 4 }
                }
                bytes := if depth == 16 { 2 } else { 1 }
                Assert(img.width == width && img.height == height)
                Assert(BytesPerPixel(img.pixels) == channels * bytes && IsWide(img.pixels) == (depth == 16))
                Assert(img.data.Len() == width * height * channels * bytes)
                for i in 0..width * height * channels {
                    // Gray with alpha stands in three channels.
                    c := i % channels
                    from := if ctype != 4 { c } else if c == 3 { 1 } else { 0 }
                    pixel := i / channels
                    AssertStored(
                        &img,
                        i,
                        SheetSample(pixel % width, pixel / width, from, depth),
                        depth,
                    )
                }
            }
        }
    }
}

test "PNG forms with a palette decode to its colors" (sys: &System) {
    for depth in [1, 2, 4, 8] {
        for has_alpha in [false, true] {
            for is_interlaced in [false, true] {
                var ar := try Arena.New(sys.heap)
                defer ar.Free()
                colors := 1 << Trunc[u32](depth)
                palette := try SheetPalette(&ar, colors)
                // Alphas for the first half. The rest is opaque.
                alphas := palette[..colors / 2]
                chunks: [2]Chunk = [(tag: TagPlte, body: palette), (tag: TagTrns, body: alphas)]
                var sheet := NewSheet(13, 11, 3, depth)
                sheet.is_interlaced = is_interlaced
                sheet.before = chunks[.. if has_alpha { 2 } else { 1 }]
                img := try DecodePng(
                    &ar,
                    try sheet.File(&ar, try sheet.Rows(&ar)),
                    DefaultDecodeLimits,
                )
                bpp := if has_alpha { 4 } else { 3 }
                Assert(PixelsEq(img.pixels, if has_alpha { Pixels.Rgba8 } else { Pixels.Rgb8 }))
                Assert(img.data.Len() == 13 * 11 * bpp)
                for i in 0..13 * 11 {
                    place := SheetSample(i % 13, i / 13, 0, depth)
                    for c in 0..3 {
                        Assert(img.data[i * bpp + c] == palette[place * 3 + c])
                    }
                    if has_alpha {
                        want: u8 = if place < alphas.Len() { alphas[place] } else { 255 }
                        Assert(img.data[i * bpp + 3] == want)
                    }
                }
            }
        }
    }
}

test "PNG forms with one color for holes give alpha" (sys: &System) {
    for (ctype, depth) in [(ctype: u8(0), depth: 2), (ctype: 0, depth: 8), (ctype: 0, depth: 16),
        (ctype: 2, depth: 8), (ctype: 2, depth: 16)] {
        var ar := try Arena.New(sys.heap)
        defer ar.Free()
        // The color at column 3 and row 2 stands for holes.
        channels := if ctype == 0 { 1 } else { 3 }
        var key: [6]u8 = [0; 6]
        for c in 0..channels {
            v := SheetSample(3, 2, c, depth)
            key[c * 2] = Trunc[u8](v >> 8)
            key[c * 2 + 1] = Trunc[u8](v)
        }
        chunks: [1]Chunk = [(tag: TagTrns, body: key[..channels * 2])]
        var sheet := NewSheet(7, 6, ctype, depth)
        sheet.before = chunks[..]
        img := try DecodePng(&ar, try sheet.File(&ar, try sheet.Rows(&ar)), DefaultDecodeLimits)
        Assert(PixelsEq(img.pixels, if depth == 16 { Pixels.Rgba16 } else { Pixels.Rgba8 }))
        var holes := 0
        for i in 0..7 * 6 {
            var is_hole := true
            for c in 0..3 {
                from := if ctype == 0 { 0 } else { c }
                v := SheetSample(i % 7, i / 7, from, depth)
                AssertStored(&img, i * 4 + c, v, depth)
                is_hole = is_hole && v == SheetSample(3, 2, from, depth)
            }
            most := (1 << Trunc[u32](depth)) - 1
            AssertStored(&img, i * 4 + 3, if is_hole { 0 } else { most }, depth)
            if is_hole {
                holes += 1
            }
        }
        Assert(holes >= 1 && holes < 7 * 6)
    }
}

test "PNG forms by hand: two bits are thirds and 16 bits have the low byte first" (sys: &System) {
    var ar := try Arena.New(sys.heap)
    defer ar.Free()
    // 0, 1, 2 and 3 in one byte.
    few := try DecodePng(
        &ar,
        try NewSheet(4, 1, 0, 2).File(&ar, &[0, 0b00_01_10_11]),
        DefaultDecodeLimits,
    )
    Assert(few.data[0] == 0 && few.data[1] == 85 && few.data[2] == 170 && few.data[3] == 255)
    wide := try DecodePng(
        &ar,
        try NewSheet(1, 1, 0, 16).File(&ar, &[0, 0x12, 0x34]),
        DefaultDecodeLimits,
    )
    Assert(wide.data.Len() == 2 && wide.data[0] == 0x34 && wide.data[1] == 0x12)
}

// PlacesVerdict decodes four pixels of two bits, 0 to 3, between these chunks. It
// returns 0 or the code of what is wrong.
PlacesVerdict(a: &Arena, ctype: u8, before: []Chunk, after: []Chunk): Error!int {
    var sheet := NewSheet(4, 1, ctype, 2)
    sheet.before = before
    sheet.after = after
    file := try sheet.File(a, &[0, 0b00_01_10_11])
    img := DecodePng(a, file, DefaultDecodeLimits) else e {
        return match e {
            Invalid(why) { WhyCode(why) }
            _ { fail e }
        }
    }
    Assert(img.width == 4)
    return 0
}

test "PNG forms refuse a palette or holes that do not fit" (sys: &System) {
    var ar := try Arena.New(sys.heap)
    defer ar.Free()
    five := try SheetPalette(&ar, 5)
    colors: Chunk = (tag: TagPlte, body: five[..12])
    three: Chunk = (tag: TagPlte, body: five[..9])
    many: Chunk = (tag: TagPlte, body: five)
    torn: Chunk = (tag: TagPlte, body: five[..11])
    alphas: Chunk = (tag: TagTrns, body: five[..4])
    beyond: Chunk = (tag: TagTrns, body: five[..5])
    empty: Chunk = (tag: TagTrns, body: NoBytes)
    pair: Chunk = (tag: TagTrns, body: five[..2])
    six: Chunk = (tag: TagTrns, body: five[..6])
    chunk := WhyCode(Why.BadChunk)
    Assert((try PlacesVerdict(&ar, 3, &[colors, alphas], NoChunks)) == 0)
    Assert((try PlacesVerdict(&ar, 3, NoChunks, NoChunks)) == chunk)
    Assert((try PlacesVerdict(&ar, 3, &[many], NoChunks)) == chunk)
    Assert((try PlacesVerdict(&ar, 3, &[torn], NoChunks)) == chunk)
    Assert((try PlacesVerdict(&ar, 3, &[colors, colors], NoChunks)) == chunk)
    Assert((try PlacesVerdict(&ar, 3, &[alphas, colors], NoChunks)) == chunk)
    Assert((try PlacesVerdict(&ar, 3, &[colors, beyond], NoChunks)) == chunk)
    Assert((try PlacesVerdict(&ar, 3, &[colors, empty], NoChunks)) == chunk)
    Assert((try PlacesVerdict(&ar, 3, &[colors, alphas, alphas], NoChunks)) == chunk)
    Assert((try PlacesVerdict(&ar, 3, &[colors], &[alphas])) == chunk)
    // Place 3 of a palette with three colors.
    Assert((try PlacesVerdict(&ar, 3, &[three], NoChunks)) == WhyCode(Why.BadImage))
    Assert((try PlacesVerdict(&ar, 0, &[pair], NoChunks)) == 0)
    Assert((try PlacesVerdict(&ar, 0, &[six], NoChunks)) == chunk)
    Assert((try PlacesVerdict(&ar, 0, &[colors], NoChunks)) == chunk)
}

test "PNG forms keep the limit on bytes and retain nothing that failed" (sys: &System) {
    var ar := try Arena.New(sys.heap)
    defer ar.Free()
    key: [6]u8 = [0, 1, 0, 2, 0, 3]
    chunks: [1]Chunk = [(tag: TagTrns, body: key[..])]
    var sheet := NewSheet(4, 3, 2, 8)
    sheet.before = chunks[..]
    holes := try sheet.File(&ar, try sheet.Rows(&ar))
    sixteen := NewSheet(4, 3, 0, 16)
    wide := try sixteen.File(&ar, try sixteen.Rows(&ar))
    bits := NewSheet(4, 3, 0, 1)
    few := try bits.File(&ar, try bits.Rows(&ar))
    for (file, bytes) in [
        (file: holes, bytes: 48),
        (file: wide, bytes: 24),
        (file: few, bytes: 12),
    ] {
        var limits := DefaultDecodeLimits
        limits.max_bytes = bytes
        Assert((try DecodePng(&ar, file, limits)).data.Len() == bytes)
        limits.max_bytes = bytes - 1
        _ = DecodePng(&ar, file, limits) else e {
            Assert(match e {
                TooLarge { true }
                _ { false }
            })
            continue
        }
        Assert(false)
    }

    // The last pixel of 512 names a color that is not there.
    plte := try SheetPalette(&ar, 2)
    colors: [1]Chunk = [(tag: TagPlte, body: plte)]
    var places := NewSheet(16, 32, 3, 8)
    places.before = colors[..]
    rows := try ar.Slice[u8](17 * 32)
    rows[17 * 32 - 1] = 2
    bad := try places.File(&ar, rows[..])
    counted := mem.Counting.New(sys.heap.Alloc())
    var dst := try Arena.NewIn(counted.Alloc())
    defer dst.Free()
    start := counted.Bytes()
    AssertInvalidWhy(&dst, bad, DefaultDecodeLimits, Why.BadImage)
    Assert(counted.Bytes() == start)
}

test "EncodePng and Compare take 16 bits" (sys: &System) {
    var ar := try Arena.New(sys.heap)
    defer ar.Free()
    for px in [Pixels.Gray16, Pixels.Rgb16, Pixels.Rgba16] {
        data := try ar.Slice[u8](5 * 3 * BytesPerPixel(px))
        for i in 0..data.Len() {
            data[i] = Trunc[u8](i * 83 + i / 5)
        }
        img := Image(width: 5, height: 3, pixels: px, data: data[..])
        back := try DecodePng(&ar, try EncodePng(&ar, img), DefaultDecodeLimits)
        Assert(PixelsEq(back.pixels, px))
        same := try Compare(&img, &back, 0)
        Assert(same.max == 0 && same.over == 0 && same.pixels == 15)
    }
    // 0x0100 and 0x00FF are one step apart, although both bytes differ.
    levels: [4]u8 = [0x00, 0x01, 0xFF, 0x00]
    first := Image(width: 1, height: 1, pixels: Pixels.Gray16, data: levels[..2])
    second := Image(width: 1, height: 1, pixels: Pixels.Gray16, data: levels[2..])
    step := try Compare(&first, &second, 1)
    Assert(step.max == 1 && step.over == 0)
}
