// Why: decode GIF87a and GIF89a single-frame and animated images with LZW
// decompression, interlacing, transparency, disposal modes, and strict frame
// and dimension bounds in pure safe Mk.
//
// What: GifFrame, GifAnimation, DecodeGifAnimation, and DecodeGif (first frame).
//
// How: streams sub-blocks directly into an LSB-first variable-bit LZW decoder,
// compositing each frame row (in interlaced order when flagged) onto an RGBA8
// canvas, clipped to it, respecting disposal methods 0..3; frame snapshots are
// counted against limits.max_bytes, scratch is one row and is freed.

import std.image

/// GifFrame stores one composited RGBA8 frame and its display delay in milliseconds.
export view struct GifFrame {
    export image: image.Image
    export delay_ms: int
}

/// GifAnimation holds all composited frames, screen size, and repeat count (0 = infinite).
export view struct GifAnimation {
    export width: int
    export height: int
    export loop_count: int
    export frames: []GifFrame
}

struct GifGce {
    disposal: int
    has_transp: bool
    transp_idx: u8
    delay_ms: int
}

DefaultGce(): GifGce {
    return Zero[GifGce]()
}

/// DecodeGifAnimation decodes all frames of an animated GIF87a/89a stream under
/// limits: each frame is a full RGBA8 canvas, and the frames together take at
/// most limits.max_bytes (when positive). Working buffers (two canvases and one
/// frame row) live in a scratch arena freed before return.
export DecodeGifAnimation(a: &Arena, data: []u8, limits: Limits): image.Error!GifAnimation from a {
    return try DecodeGifFrames(a, data, limits, false)
}

/// DecodeGif decodes the first composited RGBA8 frame of a GIF image under
/// limits; it stops after that frame and does not read the rest of the stream.
export DecodeGif(a: &Arena, data: []u8, limits: Limits): image.Error!image.Image from a {
    anim := try DecodeGifFrames(a, data, limits, true)
    return anim.frames[0].image
}

// DecodeGifFrames decodes frames up to the trailer, or only the first one
// when first_only.
DecodeGifFrames(
    a: &Arena,
    data: []u8,
    limits: Limits,
    first_only: bool,
): image.Error!GifAnimation from a {
    if data.Len() < 13 || (!MatchesMagic(data, "GIF87a") && !MatchesMagic(data, "GIF89a")) {
        fail image.Invalid(why: image.Why.BadSignature)
    }
    w := try ReadU16LE(data, 6)
    h := try ReadU16LE(data, 8)
    canvas_bytes := try CheckImageDims(w, h, 4, limits)

    packed := data[10]
    has_gct := (packed & 0x80) != 0
    gct_count := if has_gct { 1 << Cast[int]((packed & 0x07) + 1) } else { 0 }

    var pos := 13
    var gct: []u8 = data[0..0]
    if has_gct {
        need := gct_count * 3
        if pos + need > data.Len() {
            fail image.Invalid(why: image.Why.Truncated)
        }
        gct = data[pos..pos + need]
        pos += need
    }

    max_out_frames := if limits.max_bytes > 0 { limits.max_bytes / canvas_bytes } else { 0 }
    var work := try a.Sub()
    defer work.Free()
    canvas := try work.Slice[u8](canvas_bytes)
    prev_canvas := try work.Slice[u8](canvas_bytes)
    var frames := List[GifFrame].New(a)
    var gce := DefaultGce()
    var loop_count := 1

    for pos < data.Len() {
        blk := data[pos]
        pos += 1
        if blk == 0x3B {
            break
        }
        if blk == 0x21 {
            if pos >= data.Len() {
                fail image.Invalid(why: image.Why.Truncated)
            }
            label := data[pos]
            pos += 1
            if label == 0xF9 {
                if pos >= data.Len() || data[pos] != 4 || pos + 6 > data.Len() {
                    fail image.Invalid(why: image.Why.BadChunk)
                }
                g_packed := data[pos + 1]
                delay_cs := try ReadU16LE(data, pos + 2)
                gce = GifGce(
                    disposal: Cast[int]((g_packed >> 2) & 0x07),
                    has_transp: (g_packed & 0x01) != 0,
                    transp_idx: data[pos + 4],
                    delay_ms: delay_cs * 10,
                )
                pos += 6
                continue
            }
            if label == 0xFF {
                app_res := try ParseGifAppExt(data, pos)
                pos = app_res.next
                if app_res.has_loop {
                    loop_count = app_res.loop_count
                }
                continue
            }
            pos = try SkipGifSubBlocks(data, pos)
            continue
        }
        if blk != 0x2C {
            fail image.Invalid(why: image.Why.BadChunk)
        }
        max_f := if limits.max_frames > 0 { limits.max_frames } else { DefaultMaxFrames }
        if frames.Len() >= max_f || (max_out_frames > 0 && frames.Len() >= max_out_frames) {
            fail image.TooLarge
        }

        if pos + 9 > data.Len() {
            fail image.Invalid(why: image.Why.Truncated)
        }
        left := try ReadU16LE(data, pos)
        top := try ReadU16LE(data, pos + 2)
        iw := try ReadU16LE(data, pos + 4)
        ih := try ReadU16LE(data, pos + 6)
        ipacked := data[pos + 8]
        pos += 9

        _ = try CheckImageDims(iw, ih, 1, limits)
        has_lct := (ipacked & 0x80) != 0
        interlaced := (ipacked & 0x40) != 0
        var palette := gct
        if has_lct {
            lct_count := 1 << Cast[int]((ipacked & 0x07) + 1)
            need := lct_count * 3
            if pos + need > data.Len() {
                fail image.Invalid(why: image.Why.Truncated)
            }
            palette = data[pos..pos + need]
            pos += need
        }
        if palette.Len() < 3 {
            fail image.Invalid(why: image.Why.BadHeader)
        }
        if pos >= data.Len() {
            fail image.Invalid(why: image.Why.Truncated)
        }
        min_code := Cast[int](data[pos])
        pos += 1
        if min_code < 2 || min_code > 8 {
            fail image.Invalid(why: image.Why.BadImage)
        }

        if gce.disposal == 3 {
            prev_canvas.CopyFrom(canvas[..])
        }
        rect := GifRect(left, top, iw, ih, cw: w, ch: h)
        pos = try DrawGifFrame(&work, data, pos, min_code, interlaced, canvas, palette, rect, gce)

        snap := try a.Slice[u8](canvas_bytes)
        snap.CopyFrom(canvas[..])
        try frames.Push(GifFrame(
            image: image.Image(width: w, height: h, pixels: image.Pixels.Rgba8, data: snap[..]),
            delay_ms: gce.delay_ms,
        ))

        if gce.disposal == 2 {
            ClearGifRect(canvas, left, top, iw, ih, w, h)
        } else if gce.disposal == 3 {
            RestoreGifRect(canvas, prev_canvas[..], left, top, iw, ih, w, h)
        }
        gce = DefaultGce()
        if first_only {
            break
        }
    }

    if frames.Len() == 0 {
        fail image.Invalid(why: image.Why.BadImage)
    }
    return GifAnimation(
        width: w,
        height: h,
        loop_count,
        frames: frames.Done()[..],
    )
}

struct GifRect {
    left: int
    top: int
    iw: int
    ih: int
    cw: int
    ch: int
}

// DrawGifFrame decodes one frame's LZW data starting at pos and composites
// it onto canvas a row at a time, so its scratch is one row of the frame
// whatever the frame's size. It returns the position after the frame's data.
DrawGifFrame(
    parent: &Arena,
    data: []u8,
    pos: int,
    min_code: int,
    interlaced: bool,
    canvas: mut []u8,
    palette: []u8,
    r: GifRect,
    gce: GifGce,
): image.Error!int {
    var tmp := try parent.Sub()
    defer tmp.Free()
    row := try tmp.Slice[u8](r.iw)
    var rows := GifRows(
        canvas,
        palette,
        row,
        r,
        gce,
        interlaced,
        ..zero
    )
    next := try DecodeGifLzw(data, pos, min_code, mut rows)
    rows.Finish()
    return next
}

// GifRows takes a frame's indices in stream order and composites each row
// onto the canvas once it is full: x is the column in row, y the frame row
// it goes to, done the rows drawn. Interlaced rows go to the rows of pass
// 0, 1, 2, 3 in turn: from 0, 4, 2, 1 by steps of 8, 8, 4, 2.
view struct GifRows {
    canvas: mut []u8
    palette: []u8
    row: mut []u8
    r: GifRect
    gce: GifGce
    interlaced: bool
    x: int
    y: int
    pass: int
    done: int
}

GifRows.Full(&self): bool {
    return self.done >= self.r.ih
}

GifRows.Put(mut self, v: u8) {
    self.row[self.x] = v
    self.x += 1
    if self.x == self.r.iw {
        self.Flush()
    }
}

GifRows.Flush(mut self) {
    CompositeGifRow(mut self.canvas[..], self.palette, self.row[..], self.y, self.r, self.gce)
    self.x = 0
    self.done += 1
    if !self.interlaced {
        self.y += 1
        return
    }
    starts: [4]int = [0, 4, 2, 1]
    steps: [4]int = [8, 8, 4, 2]
    self.y += steps[self.pass]
    for self.y >= self.r.ih && self.pass < 3 {
        self.pass += 1
        self.y = starts[self.pass]
    }
}

// Finish draws the pixels the data left out as index 0. It zeroes the row
// once: Flush leaves it as it was.
GifRows.Finish(mut self) {
    if self.Full() {
        return
    }
    x0 := self.x
    for i in x0..self.r.iw {
        self.row[i] = 0
    }
    self.Flush()
    for i in 0..x0 {
        self.row[i] = 0
    }
    for !self.Full() {
        self.Flush()
    }
}

ParseGifAppExt(data: []u8, pos0: int): image.Error!(next: int, has_loop: bool, loop_count: int) {
    if pos0 >= data.Len() {
        fail image.Invalid(why: image.Why.Truncated)
    }
    sz := Cast[int](data[pos0])
    var pos := pos0 + 1
    if pos + sz > data.Len() {
        fail image.Invalid(why: image.Why.Truncated)
    }
    is_netscape := sz == 11 && MatchesMagic(data[pos..pos + 11], "NETSCAPE2.0")
    pos += sz
    var has_loop := false
    var loops := 1
    for {
        if pos >= data.Len() {
            fail image.Invalid(why: image.Why.Truncated)
        }
        bsz := Cast[int](data[pos])
        pos += 1
        if bsz == 0 {
            break
        }
        if pos + bsz > data.Len() {
            fail image.Invalid(why: image.Why.Truncated)
        }
        if is_netscape && bsz >= 3 && data[pos] == 1 {
            loops = try ReadU16LE(data, pos + 1)
            has_loop = true
        }
        pos += bsz
    }
    return (next: pos, has_loop, loop_count: loops)
}

SkipGifSubBlocks(data: []u8, pos0: int): image.Error!int {
    var pos := pos0
    for {
        if pos >= data.Len() {
            fail image.Invalid(why: image.Why.Truncated)
        }
        sz := Cast[int](data[pos])
        pos += 1
        if sz == 0 {
            return pos
        }
        if pos + sz > data.Len() {
            fail image.Invalid(why: image.Why.Truncated)
        }
        pos += sz
    }
}

view struct GifSubBits {
    data: []u8
    pos: int
    block_rem: int
    buf: u32
    nbits: int
    ended: bool
}

GifSubBits.ReadCode(mut self, width: int): image.Error!int {
    for self.nbits < width {
        if self.block_rem == 0 {
            if self.ended || self.pos >= self.data.Len() {
                fail image.Invalid(why: image.Why.Truncated)
            }
            sz := Cast[int](self.data[self.pos])
            self.pos += 1
            if sz == 0 {
                self.ended = true
                fail image.Invalid(why: image.Why.Truncated)
            }
            if self.pos + sz > self.data.Len() {
                fail image.Invalid(why: image.Why.Truncated)
            }
            self.block_rem = sz
        }
        b := u32(self.data[self.pos])
        self.pos += 1
        self.block_rem -= 1
        self.buf |= b << Trunc[u32](self.nbits)
        self.nbits += 8
    }
    mask := (u32(1) << Trunc[u32](width)) - 1
    out := Cast[int](self.buf & mask)
    self.buf >>= Trunc[u32](width)
    self.nbits -= width
    return out
}

DecodeGifLzw(data: []u8, pos0: int, min_bits: int, out: mut GifRows): image.Error!int {
    var bits := GifSubBits(data, pos: pos0, ..zero)
    clear_code := 1 << min_bits
    eoi_code := clear_code + 1

    var prefix: [4096]i16 = [-1; 4096]
    var suffix: [4096]u8 = [0; 4096]
    var stack: [4096]u8 = [0; 4096]

    var code_size := min_bits + 1
    var next_code := eoi_code + 1
    var code_limit := 1 << code_size
    var old_code := -1
    var first_char: u8 = 0

    for {
        code := try bits.ReadCode(code_size)
        if code == clear_code {
            code_size = min_bits + 1
            next_code = eoi_code + 1
            code_limit = 1 << code_size
            old_code = -1
            continue
        }
        if code == eoi_code {
            break
        }
        if out.Full() {
            // Stop cleanly on excess codes once the frame is completely filled.
            break
        }
        var sp := 0
        var c := code
        if c == next_code {
            if old_code < 0 {
                fail image.Invalid(why: image.Why.BadImage)
            }
            stack[sp] = first_char
            sp += 1
            c = old_code
        } else if c > next_code {
            fail image.Invalid(why: image.Why.BadImage)
        }
        for c >= clear_code {
            if sp >= 4096 || c >= 4096 {
                fail image.Invalid(why: image.Why.BadImage)
            }
            stack[sp] = suffix[c]
            sp += 1
            c = Cast[int](prefix[c])
            if c < 0 {
                fail image.Invalid(why: image.Why.BadImage)
            }
        }
        first_char = Trunc[u8](c)
        stack[sp] = first_char
        sp += 1

        for sp > 0 && !out.Full() {
            sp -= 1
            out.Put(stack[sp])
        }
        if old_code >= 0 && next_code < 4096 {
            prefix[next_code] = Trunc[i16](old_code)
            suffix[next_code] = first_char
            next_code += 1
            if next_code == code_limit && code_size < 12 {
                code_size += 1
                code_limit = 1 << code_size
            }
        }
        old_code = code
    }

    // Consume remaining zero-terminator sub-blocks cleanly.
    var end_pos := bits.pos + bits.block_rem
    if !bits.ended {
        end_pos = try SkipGifSubBlocks(data, end_pos)
    }
    return end_pos
}

// GifClip is how many columns and rows of an iw by ih frame at (left, top)
// fall on a cw by ch canvas.
GifClip(left: int, top: int, iw: int, ih: int, cw: int, ch: int): (w: int, h: int) {
    w := if left >= cw { 0 } else if cw - left < iw { cw - left } else { iw }
    h := if top >= ch { 0 } else if ch - top < ih { ch - top } else { ih }
    return (w, h)
}

// CompositeGifRow draws row, frame row ry of r, onto canvas, skipping
// transparent and out-of-palette indices and what falls off the canvas.
CompositeGifRow(canvas: mut []u8, palette: []u8, row: []u8, ry: int, r: GifRect, gce: GifGce) {
    clip := GifClip(r.left, r.top, r.iw, r.ih, r.cw, r.ch)
    if ry >= clip.h {
        return
    }
    max_col := palette.Len() / 3
    base := (r.top + ry) * r.cw + r.left
    for ix in 0..clip.w {
        pidx := row[ix]
        if gce.has_transp && pidx == gce.transp_idx {
            continue
        }
        if Cast[int](pidx) >= max_col {
            continue
        }
        pal_off := Cast[int](pidx) * 3
        dst := (base + ix) * 4
        canvas[dst] = palette[pal_off]
        canvas[dst + 1] = palette[pal_off + 1]
        canvas[dst + 2] = palette[pal_off + 2]
        canvas[dst + 3] = 255
    }
}

ClearGifRect(canvas: mut []u8, left: int, top: int, iw: int, ih: int, cw: int, ch: int) {
    clip := GifClip(left, top, iw, ih, cw, ch)
    for iy in 0..clip.h {
        base := (top + iy) * cw + left
        for ix in 0..clip.w {
            dst := (base + ix) * 4
            canvas[dst] = 0
            canvas[dst + 1] = 0
            canvas[dst + 2] = 0
            canvas[dst + 3] = 0
        }
    }
}

RestoreGifRect(
    canvas: mut []u8,
    prev: []u8,
    left: int,
    top: int,
    iw: int,
    ih: int,
    cw: int,
    ch: int,
) {
    clip := GifClip(left, top, iw, ih, cw, ch)
    for iy in 0..clip.h {
        base := (top + iy) * cw + left
        for ix in 0..clip.w {
            dst := (base + ix) * 4
            canvas[dst] = prev[dst]
            canvas[dst + 1] = prev[dst + 1]
            canvas[dst + 2] = prev[dst + 2]
            canvas[dst + 3] = prev[dst + 3]
        }
    }
}
