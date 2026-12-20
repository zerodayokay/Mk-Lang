// Why: a viewer needs the next displayed frame without retaining all previous ones.
// What: a forward reader over GIF and animated WebP and an explicit snapshot.
// How: borrow compressed bytes, compose into one RGBA canvas and apply disposal
// only on the next call. GIF can also restore a saved rectangle.

import std.image

/// A composited RGBA8 image with the delay from the file, in milliseconds.
/// The existing GifFrame type has the same representation and methods.
export type Frame = GifFrame

/// Copy the pixels into a for use after the next read. O(width * height).
/// Each call retains one more full canvas until the destination arena ends.
export GifFrame.Clone(&self, a: &Arena): OutOfMemory!Frame from a {
    pixels := try a.Slice[u8](self.image.data.Len())
    pixels.CopyFrom(self.image.data)
    return GifFrame(
        image: image.Image(
            width: self.image.width,
            height: self.image.height,
            pixels: self.image.pixels,
            data: pixels[..],
        ),
        delay_ms: self.delay_ms,
    )
}

struct FrameRect {
    left: int
    top: int
    iw: int
    ih: int
    cw: int
    ch: int
}

// GIF rectangles can extend beyond the display. WebP rectangles must
// already fit it. Retain the source dimensions for decoding either one.
FrameRect.Clip(self): (w: int, h: int) {
    if self.left >= self.cw || self.top >= self.ch {
        return (w: 0, h: 0)
    }
    w := self.cw - self.left
    h := self.ch - self.top
    return (w: if w < self.iw { w } else { self.iw }, h: if h < self.ih { h } else { self.ih })
}

/// A single pass over a borrowed GIF or animated WebP. Stop at any time.
/// The source and the arena must stay alive for the whole pass.
export view struct FrameReader {
    a: &Arena
    data: []u8
    limits: Limits
    canvas: mut []u8
    saved: mut []u8
    palette: []u8
    width: int
    height: int
    loops: int
    webp: bool
    isolated: bool
    pos: int
    count: int
    delay_ms: int
    disposal: int
    previous: FrameRect
    ended: bool
    failed: bool
}

/// Check the header and reserve one WebP or two GIF canvases in a.
/// max_bytes bounds a single RGBA display. max_frames defaults to 4096.
/// To put a hard limit on all storage including temporary codec buffers,
/// pass an Arena.NewIn on a std.mem.Limit. Refusal gives OutOfMemory.
/// Still WebP returns Unsupported. For static images use Decode.
export FrameReader.New(
    a: &Arena,
    data: []u8,
    limits: Limits,
): image.Error!FrameReader from a, data {
    if !MatchesMagic(data, "RIFF") {
        return try OpenGif(a, data, limits)
    }
    file := try WebpFile.Open(data, limits)
    if !file.animated {
        fail image.Unsupported
    }
    canvas := try a.Slice[u8](file.width * file.height * 4)
    return FrameReader(
        a, data: file.data, limits, canvas,
        saved: try a.Slice[u8](0),
        palette: data[..0],
        width: file.width, height: file.height, loops: file.loops,
        webp: true, ..zero
    )
}

/// The logical display size, available before decoding any pixels.
export noalloc nosuspend FrameReader.Size(&self): (width: int, height: int) {
    return (width: self.width, height: self.height)
}

/// Raw file loop field. Zero means indefinite. For GIF the default is
/// one and each encountered NETSCAPE extension updates this value.
export noalloc nosuspend FrameReader.LoopCount(&self): int {
    return self.loops
}

// Count only actual frames. A trailer and intervening metadata are legal
// even after the last allowed frame. Check before decoding the rectangle.
FrameReader.CheckCount(&self): image.Error!void {
    limit := if self.limits.max_frames > 0 { self.limits.max_frames } else { DefaultMaxFrames }
    if self.count >= limit {
        fail image.TooLarge
    }
}

/// Decode one more frame, borrowing its pixels until the next mutable
/// operation. Clone into a caller arena to retain it. A clean end repeatedly
/// yields none. Errors end the pass and later calls report Invalid.
/// Work is proportional to the bytes and pixels processed, including the
/// disposed rectangle. Temporary storage is released before returning.
export FrameReader.Next(mut self): image.Error!?Frame from self {
    if self.ended {
        return none
    }
    if self.failed {
        fail image.Invalid(why: image.Why.BadImage)
    }
    self.failed = true
    delay := if self.webp { try self.ReadWebp() } else { try self.ReadGif() }
    ms := delay else {
        if self.count == 0 {
            fail image.Invalid(why: image.Why.BadImage)
        }
        self.ended = true
        self.failed = false
        return none
    }
    self.count += 1
    self.failed = false
    self.delay_ms = ms
    return self.Current()
}

/// Borrow the latest display again, including after a clean end. Returns
/// none before the first frame or after a failure. No decoding or copying.
export noalloc nosuspend FrameReader.Current(&self): ?Frame from self {
    if self.count == 0 || self.failed {
        return none
    }
    return some(GifFrame(
        image: image.Image(
            width: self.width,
            height: self.height,
            pixels: image.Pixels.Rgba8,
            data: self.canvas[..],
        ),
        delay_ms: self.delay_ms,
    ))
}

// Delay disposal until another image arrives. This keeps the final
// display intact across the trailer, including a restore-previous frame.
FrameReader.DisposePrevious(mut self) {
    if self.disposal == 2 {
        ClearRect(mut self.canvas[..], self.previous)
    } else if self.disposal == 3 {
        CopyRect(mut self.canvas[..], self.saved[..], self.previous)
    }
}

FrameReader.ReadWebp(mut self): image.Error!?int {
    f := (try NextWebpFrame(self.data, self.pos, self.width, self.height)) else return none
    try self.CheckCount()
    var temp := try self.a.Sub()
    defer temp.Free()
    pic := try DecodeWebpPayload(&temp, f.data, f.w, f.h, self.limits)
    // A cleared rectangle has no destination to blend with. Clearing a
    // frame that started empty or covered the whole canvas resets all of it.
    var cleared := Zero[FrameRect]()
    if self.disposal == 2 {
        cleared = self.previous
    }
    empty := self.count == 0 || (self.disposal == 2 && self.isolated)
    self.DisposePrevious()
    DrawWebp(mut self.canvas[..], self.width, &f, pic, empty, cleared)
    self.isolated = empty || (f.w == self.width && f.h == self.height)
    self.previous = FrameRect(
        left: f.x,
        top: f.y,
        iw: f.w,
        ih: f.h,
        cw: self.width,
        ch: self.height,
    )
    self.disposal = if f.clear { 2 } else { 0 }
    self.pos = f.next
    return some(f.delay_ms)
}

ClearRect(canvas: mut []u8, r: FrameRect) {
    clip := r.Clip()
    for y in 0..clip.h {
        start := ((r.top + y) * r.cw + r.left) * 4
        for i in 0..clip.w * 4 {
            canvas[start + i] = 0
        }
    }
}

// Only the visible rectangle needs saving and restoring. A frame can lie
// entirely to the right of the GIF logical screen.
CopyRect(dst: mut []u8, src: []u8, r: FrameRect) {
    clip := r.Clip()
    if clip.w == 0 {
        return
    }
    for y in 0..clip.h {
        start := ((r.top + y) * r.cw + r.left) * 4
        end := start + clip.w * 4
        (mut dst[start..end]).CopyFrom(src[start..end])
    }
}
