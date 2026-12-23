// Why: a PNG stores its samples in 1 to 16 bits, as places in a palette, with a
// color that stands for holes, and in one pass or in seven. Callers want one
// plain buffer.
// What: PngForm, which is what the chunks before the pixels say, the Pixels it
// decodes to, the sizes that follow, and the way from packed rows to pixels.
// How: a pass is a grid over the image, and a file without interlacing has one
// that covers it all. So every form takes the same path: undo the filters of
// each pass, then put each pixel where its pass says.

const GrayType: u8 = 0
const RgbType: u8 = 2
const PaletteType: u8 = 3
const GrayAlphaType: u8 = 4
const RgbaType: u8 = 6

// PngPass is the grid of one pass: its first column and row and its steps.
struct PngPass {
    x: int
    y: int
    dx: int
    dy: int
}

const WholePass: []PngPass = [PngPass(x: 0, y: 0, dx: 1, dy: 1)]

// Adam7 is the only interlacing of PNG (RFC 2083 section 2.6).
const Adam7: []PngPass = [
    PngPass(x: 0, y: 0, dx: 8, dy: 8),
    PngPass(x: 4, y: 0, dx: 8, dy: 8),
    PngPass(x: 0, y: 4, dx: 4, dy: 8),
    PngPass(x: 2, y: 0, dx: 4, dy: 4),
    PngPass(x: 0, y: 2, dx: 2, dy: 4),
    PngPass(x: 1, y: 0, dx: 2, dy: 2),
    PngPass(x: 0, y: 1, dx: 1, dy: 2),
]

// Columns returns how many pixels a row of the pass has. A pass that begins
// beyond a narrow image has none.
PngPass.Columns(&self, width: int): int {
    return (width - self.x + self.dx - 1) / self.dx
}

PngPass.Rows(&self, height: int): int {
    return (height - self.y + self.dy - 1) / self.dy
}

// PngForm is what a PNG says about its pixels before they come.
view struct PngForm {
    width: int
    height: int
    color_type: u8
    depth: int
    is_interlaced: bool
    // Three bytes for each color of PaletteType.
    palette: []u8
    // The body of tRNS: for PaletteType one alpha per color, else the one color
    // that stands for holes, in two bytes per channel. Empty without one.
    holes: []u8
}

// IsPlain reports whether the file stores pixels exactly as Image does.
PngForm.IsPlain(&self): bool {
    return !self.is_interlaced && self.depth == 8 && self.holes.Len() == 0 &&
        (self.color_type == GrayType || self.color_type == RgbType || self.color_type == RgbaType)
}

PngForm.Passes(&self): []PngPass {
    return if self.is_interlaced { Adam7 } else { WholePass }
}

// Channels returns the stored samples per pixel.
PngForm.Channels(&self): int {
    return match self.color_type {
        RgbType { 3 }
        GrayAlphaType { 2 }
        RgbaType { 4 }
        _ { 1 }
    }
}

// Pixels returns what the file decodes to: the fewest channels that hold it, in
// 8 bits unless the file has 16.
PngForm.Pixels(&self): Pixels {
    is_wide := self.depth == 16
    if self.color_type == GrayAlphaType || self.color_type == RgbaType || self.holes.Len() > 0 {
        return if is_wide { Pixels.Rgba16 } else { Pixels.Rgba8 }
    }
    if self.color_type == GrayType {
        return if is_wide { Pixels.Gray16 } else { Pixels.Gray8 }
    }
    return if is_wide { Pixels.Rgb16 } else { Pixels.Rgb8 }
}

// FilterStep returns how far back the filters look, in bytes.
PngForm.FilterStep(&self): int {
    bits := self.Channels() * self.depth
    return if bits < 8 { 1 } else { bits / 8 }
}

// RowBytes returns the packed size of a row of so many pixels.
PngForm.RowBytes(&self, columns: int): int {
    return (columns * self.Channels() * self.depth + 7) / 8
}

// PixelBytes returns the size of the decoded image, or fails with TooLarge. A
// packed row is never longer than its pixels, and all passes together have
// fewer than 2 * height + 8 rows, so PackedBytes fits an int as well.
PngForm.PixelBytes(&self, limits: &DecodeLimits): Error!int {
    if limits.max_width <= 0 || limits.max_height <= 0 || limits.max_bytes <= 0 {
        fail TooLarge
    }
    if self.width > limits.max_width || self.height > limits.max_height {
        fail TooLarge
    }
    row := Cast[i64](self.width) * Cast[i64](BytesPerPixel(self.Pixels()))
    max_i64: i64 = 9223372036854775807
    if Cast[i64](self.height) > Cast[i64](limits.max_bytes) / row {
        fail TooLarge
    }
    total := row * Cast[i64](self.height)
    if total > max_i64 - 2 * Cast[i64](self.height) - 8 {
        fail TooLarge
    }
    return int(total)
}

// PackedBytes returns the size of all rows with their filter bytes.
PngForm.PackedBytes(&self): int {
    var total := 0
    for pass in self.Passes() {
        columns := pass.Columns(self.width)
        if columns > 0 {
            total += pass.Rows(self.height) * (1 + self.RowBytes(columns))
        }
    }
    return total
}

// CheckFilters fails when a row names a filter that does not exist.
PngForm.CheckFilters(&self, raw: []u8): Error!void {
    var at := 0
    for pass in self.Passes() {
        columns := pass.Columns(self.width)
        if columns == 0 {
            continue
        }
        for _ in 0..pass.Rows(self.height) {
            if raw[at] > 4 {
                fail Invalid(why: Why.BadFilter)
            }
            at += 1 + self.RowBytes(columns)
        }
    }
}

// Unfilter writes the packed rows of all passes without their filters, one behind
// the other. No pass looks back into the one before.
PngForm.Unfilter(&self, raw: []u8, rows: mut []u8) {
    var from := 0
    var to := 0
    for pass in self.Passes() {
        columns := pass.Columns(self.width)
        if columns == 0 {
            continue
        }
        count := pass.Rows(self.height)
        row_bytes := self.RowBytes(columns)
        UnfilterScanlines(
            raw[from..from + count * (1 + row_bytes)],
            mut rows[to..to + count * row_bytes],
            count,
            row_bytes,
            self.FilterStep(),
        )
        from += count * (1 + row_bytes)
        to += count * row_bytes
    }
}

// SampleAt returns sample i of a packed row. The first one has the highest bits.
SampleAt(row: []u8, i: int, depth: int): int {
    if depth == 8 {
        return int(row[i])
    }
    if depth == 16 {
        return (int(row[i * 2]) << 8) | int(row[i * 2 + 1])
    }
    bit := i * depth
    shift := 8 - depth - bit % 8
    return (int(row[bit / 8]) >> Trunc[u32](shift)) & ((1 << Trunc[u32](depth)) - 1)
}

// CheckPlaces fails when a pixel names a color beyond the end of the palette.
PngForm.CheckPlaces(&self, rows: []u8): Error!void {
    colors := self.palette.Len() / 3
    if self.color_type != PaletteType || colors == 1 << Trunc[u32](self.depth) {
        return
    }
    var from := 0
    for pass in self.Passes() {
        columns := pass.Columns(self.width)
        if columns == 0 {
            continue
        }
        row_bytes := self.RowBytes(columns)
        for _ in 0..pass.Rows(self.height) {
            for x in 0..columns {
                if SampleAt(rows[from..from + row_bytes], x, self.depth) >= colors {
                    fail Invalid(why: Why.BadImage)
                }
            }
            from += row_bytes
        }
    }
}

// Expand puts every pixel of the packed rows to its place in out. CheckPlaces has
// passed.
PngForm.Expand(&self, rows: []u8, out: mut []u8) {
    bpp := BytesPerPixel(self.Pixels())
    var from := 0
    for pass in self.Passes() {
        columns := pass.Columns(self.width)
        if columns == 0 {
            continue
        }
        row_bytes := self.RowBytes(columns)
        for y in 0..pass.Rows(self.height) {
            row := rows[from..from + row_bytes]
            var at := ((pass.y + y * pass.dy) * self.width + pass.x) * bpp
            for x in 0..columns {
                if self.color_type == PaletteType {
                    self.PutColor(SampleAt(row, x, self.depth), mut out[at..at + bpp])
                } else {
                    self.PutSamples(row, x, mut out[at..at + bpp])
                }
                at += pass.dx * bpp
            }
            from += row_bytes
        }
    }
}

// PutColor writes the color at a place of the palette.
PngForm.PutColor(&self, place: int, out: mut []u8) {
    for c in 0..3 {
        out[c] = self.palette[place * 3 + c]
    }
    if out.Len() == 4 {
        // Colors behind the last alpha are opaque.
        out[3] = if place < self.holes.Len() { self.holes[place] } else { 255 }
    }
}

// PutSamples writes pixel x of a row that stores its colors themselves.
PngForm.PutSamples(&self, row: []u8, x: int, out: mut []u8) {
    stored := self.Channels()
    is_gray := self.color_type == GrayType || self.color_type == GrayAlphaType
    is_wide := self.depth == 16
    most := (1 << Trunc[u32](self.depth)) - 1
    var is_hole := self.holes.Len() > 0
    for c in 0.. if is_wide { out.Len() / 2 } else { out.Len() } {
        // Gray stands in all three colors, and alpha is the last sample if any.
        from := if !is_gray { c } else if c == 3 { 1 } else { 0 }
        var v := most
        if from < stored {
            v = SampleAt(row, x * stored + from, self.depth)
        } else if is_hole {
            v = 0
        }
        if is_hole && c < 3 && v != SampleAt(self.holes, from, 16) & most {
            is_hole = false
        }
        if is_wide {
            out[c * 2] = Trunc[u8](v)
            out[c * 2 + 1] = Trunc[u8](v >> 8)
        } else {
            // 255 is a multiple of 1, 3, 15 and 255.
            out[c] = Trunc[u8](v * (255 / most))
        }
    }
}
