// Why: a nested chunk must fit its frame even if the file has more bytes.
// What: checked WebP headers, frames and image payloads for both entry points.
// How: slice each parent at its declared end before walking aligned chunks.
// Decode dimensions must match the advertised rectangle before composition.

import std.image

view struct WebpChunk {
    tag: []u8
    data: []u8
    next: int
}

WebpChunk.At(src: []u8, at: int): image.Error!WebpChunk from src {
    if src.Len() - at < 8 {
        fail image.Invalid(why: image.Why.Truncated)
    }
    n := int(try ReadU32LE(src, at + 4))
    end := at + 8 + n
    next := end + (n & 1)
    if next > src.Len() {
        fail image.Invalid(why: image.Why.Truncated)
    }
    return WebpChunk(tag: src[at..at + 4], data: src[at + 8..end], next)
}

// The header or frame parser has already checked these three bytes.
WebpU24(b: []u8, at: int): int {
    return int(b[at]) | (int(b[at + 1]) << 8) | (int(b[at + 2]) << 16)
}

view struct WebpFile {
    data: []u8
    width: int
    height: int
    loops: int
    animated: bool
}

WebpFile.Open(data: []u8, limits: Limits): image.Error!WebpFile from data {
    if data.Len() < 12 || !MatchesMagic(data, "RIFF") || !MatchesMagic(data[8..], "WEBP") {
        fail image.Invalid(why: image.Why.BadSignature)
    }
    end := 8 + int(try ReadU32LE(data, 4))
    if end > data.Len() || end < 20 {
        fail image.Invalid(why: image.Why.Truncated)
    }
    body := data[12..end]
    head := try WebpChunk.At(body, 0)
    if !MatchesMagic(head.tag, "VP8X") {
        return WebpFile(data: body, loops: 1, ..zero)
    }
    if head.data.Len() < 10 {
        fail image.Invalid(why: image.Why.BadHeader)
    }
    w := 1 + WebpU24(head.data, 4)
    h := 1 + WebpU24(head.data, 7)
    _ = try CheckImageDims(w, h, 4, limits)
    if (head.data[0] & 2) == 0 {
        return WebpFile(data: body[head.next..], width: w, height: h, loops: 1, animated: false)
    }

    var pos := head.next
    for pos < body.Len() {
        ch := try WebpChunk.At(body, pos)
        pos = ch.next
        if MatchesMagic(ch.tag, "ANIM") {
            if ch.data.Len() < 6 {
                fail image.Invalid(why: image.Why.BadHeader)
            }
            // As in WebPAnimDecoder, use transparent pixels for the canvas.
            // An application may place the result on any background.
            loops := try ReadU16LE(ch.data, 4)
            return WebpFile(data: body[pos..], width: w, height: h, loops, animated: true)
        }
        try CheckWebpMetadata(ch.tag)
    }
    fail image.Invalid(why: image.Why.BadChunk)
}

// Unknown ancillary chunks are skippable. A misplaced image or control
// chunk would change what is drawn if it were silently skipped.
CheckWebpMetadata(tag: []u8): image.Error!void {
    control := MatchesMagic(tag, "VP8X") || MatchesMagic(tag, "ANIM") || MatchesMagic(tag, "ANMF")
    if control || MatchesMagic(
        tag,
        "ALPH",
    ) || MatchesMagic(tag, "VP8 ") || MatchesMagic(tag, "VP8L") {
        fail image.Invalid(why: image.Why.BadChunk)
    }
}

view struct WebpFrame {
    data: []u8
    next: int
    x: int
    y: int
    w: int
    h: int
    delay_ms: int
    replace: bool
    clear: bool
}

NextWebpFrame(src: []u8, start: int, width: int, height: int): image.Error!?WebpFrame from src {
    var pos := start
    for pos < src.Len() {
        ch := try WebpChunk.At(src, pos)
        pos = ch.next
        if !MatchesMagic(ch.tag, "ANMF") {
            try CheckWebpMetadata(ch.tag)
            continue
        }
        b := ch.data
        if b.Len() < 16 {
            fail image.Invalid(why: image.Why.Truncated)
        }
        x := WebpU24(b, 0) * 2
        y := WebpU24(b, 3) * 2
        w := 1 + WebpU24(b, 6)
        h := 1 + WebpU24(b, 9)
        if x + w > width || y + h > height {
            fail image.Invalid(why: image.Why.SizeMismatch)
        }
        return some(WebpFrame(
            data: b[16..],
            next: pos,
            x, y, w, h,
            delay_ms: WebpU24(b, 12),
            replace: (b[15] & 2) != 0,
            clear: (b[15] & 1) != 0,
        ))
    }
    return none
}

DecodeWebpPayload(
    a: &Arena, data: []u8, w: int, h: int, limits: Limits,
): image.Error!image.Image from a {
    var pos := 0
    var alpha: ?[]u8 = none
    var payload: ?[]u8 = none
    var lossless := false
    for pos < data.Len() {
        ch := try WebpChunk.At(data, pos)
        pos = ch.next
        if MatchesMagic(ch.tag, "ALPH") {
            if alpha.IsSome() || payload.IsSome() {
                fail image.Invalid(why: image.Why.BadChunk)
            }
            alpha = some(ch.data)
        } else if MatchesMagic(ch.tag, "VP8 ") || MatchesMagic(ch.tag, "VP8L") {
            lossless = MatchesMagic(ch.tag, "VP8L")
            if payload.IsSome() || (lossless && alpha.IsSome()) {
                fail image.Invalid(why: image.Why.BadChunk)
            }
            payload = some(ch.data)
        } else {
            try CheckWebpMetadata(ch.tag)
        }
    }
    b := payload else fail image.Invalid(why: image.Why.BadChunk)
    if w != 0 {
        // Reject a bitstream for a larger image before the codec allocates
        // any buffers. VP8L packs two 14-bit sizes minus one after its magic.
        if lossless {
            size := int(try ReadU32LE(b, 1))
            if (size & 16383) + 1 != w || ((size >> 14) & 16383) + 1 != h {
                fail image.Invalid(why: image.Why.SizeMismatch)
            }
        } else if ((try ReadU16LE(b, 6)) & 16383) != w || ((try ReadU16LE(b, 8)) & 16383) != h {
            fail image.Invalid(why: image.Why.SizeMismatch)
        }
    }
    if lossless {
        return try DecodeVp8lChunk(a, b, limits)
    }
    if plane := alpha {
        var tmp := try a.Sub()
        defer tmp.Free()
        rgb := try DecodeVp8Chunk(&tmp, b, limits)
        return try ApplyAlphPlane(a, rgb, plane, limits)
    }
    return try DecodeVp8Chunk(a, b, limits)
}

// Both the still and sequential paths use an RGBA canvas for partial
// frames. RGB sources are opaque. First frames replace transparent black.
DrawWebp(
    canvas: mut []u8,
    width: int,
    f: &WebpFrame,
    pic: image.Image,
    empty: bool,
    cleared: FrameRect,
) {
    rgb := pic.pixels == image.Pixels.Rgb8
    stride := if rgb { 3 } else { 4 }
    for y in 0..f.h {
        var dst := ((f.y + y) * width + f.x) * 4
        var src := y * f.w * stride
        clean_row := f.y + y >= cleared.top && f.y + y < cleared.top + cleared.ih
        for x in 0..f.w {
            a := if rgb { 255 } else { int(pic.data[src + 3]) }
            clean := clean_row && f.x + x >= cleared.left && f.x + x < cleared.left + cleared.iw
            if empty || f.replace || a == 255 || clean {
                for ch in 0..3 {
                    canvas[dst + ch] = pic.data[src + ch]
                }
                canvas[dst + 3] = Trunc[u8](a)
            } else if a != 0 {
                // Match libwebp's straight RGBA integer source-over rounding.
                keep := (int(canvas[dst + 3]) * (256 - a)) >> 8
                total := a + keep
                scale := (1 << 24) / total
                for ch in 0..3 {
                    weighted := int(pic.data[src + ch]) * a + int(canvas[dst + ch]) * keep
                    canvas[dst + ch] = Trunc[u8]((weighted * scale) >> 24)
                }
                canvas[dst + 3] = Trunc[u8](total)
            }
            dst += 4
            src += stride
        }
    }
}
