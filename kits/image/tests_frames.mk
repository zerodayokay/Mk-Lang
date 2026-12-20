// Why: frame offsets, disposal and limits apply to a sequence of displays.
// What: compare complete frames, stop at a chosen frame and test bad tails.
// How: check fixed libwebp canvases, GIF row models and exact budget edges.

import std.image

test "Frames WebP composes all pixels and preserves a cloned display" (sys: &System) {
    var r := try FrameReader.New(sys.arena, &WebpSequence, MbLimits(48))
    size := r.Size()
    Assert(size.width == 4 && size.height == 3 && r.LoopCount() == 3)
    Assert(r.Current().IsNone())
    expected := WebpComposed
    times := [125, 17, 250, 0, 16777215, 43]
    first := (try r.Next()).Must()
    saved := try first.Clone(sys.arena)
    for i in 0..6 {
        if i != 0 {
            Assert((try r.Next()).IsSome())
        }
        display := r.Current().Must()
        Assert(display.delay_ms == times[i])
        reference := image.Image(
            width: 4, height: 3, pixels: image.Pixels.Rgba8,
            data: expected[i * 48..i * 48 + 48],
        )
        Assert((try image.Compare(&display.image, &reference, 0)).max == 0)
    }
    Assert((try r.Next()).IsNone() && (try r.Next()).IsNone())
    Assert(r.Current().Must().delay_ms == 43)
    Assert(saved.delay_ms == 125)
    for i in 0..48 {
        Assert(saved.image.data[i] == WebpComposed[i])
    }
}

test "Frames GIF visits the logical screen and reads raw loop and delay fields" (sys: &System) {
    var r := try FrameReader.New(sys.arena, &VecAnimGif, MbLimits(256))
    size := r.Size()
    Assert(size.width == 8 && size.height == 8)
    whole := try DecodeGifAnimation(sys.arena, &VecAnimGif, DefaultLimits)
    for i in 0..3 {
        frame := (try r.Next()).Must()
        Assert(frame.delay_ms == 50 * (i + 1))
        Assert((try image.Compare(&frame.image, &whole.frames[i].image, 0)).max == 0)
    }
    Assert((try r.Next()).IsNone())
    Assert(r.LoopCount() == 0)
    Assert((try image.Compare(&r.Current().Must().image, &whole.frames[2].image, 0)).max == 0)
}

ExpectFrameError(r: mut FrameReader) {
    var failed := false
    _ = r.Next() else err {
        failed = IsErrInvalid(err)
    }
    Assert(failed && r.Current().IsNone())
    failed = false
    _ = r.Next() else err {
        failed = IsErrInvalid(err)
    }
    Assert(failed)
}

test "Frames GIF and WebP stop before a later truncated descriptor" (sys: &System) {
    gif := try MbGif(sys.arena, 2, 2, 1, true)
    var g := try FrameReader.New(sys.arena, gif, DefaultLimits)
    Assert((try g.Next()).Must().image.data[0] == 255)
    ExpectFrameError(mut g)

    b := try sys.arena.Slice[u8](WebpSequence.Len())
    b.CopyFrom(&WebpSequence)
    // The second frame's length goes past the declared RIFF extent.
    b[98] = 255
    Assert((try Decode(sys.arena, b[..], DefaultLimits)).data[40] == 214)
    var w := try FrameReader.New(sys.arena, b[..], DefaultLimits)
    Assert((try w.Next()).Must().delay_ms == 125)
    ExpectFrameError(mut w)
}

test "Frames reject a misplaced rectangle or a chunk spanning two frames" (sys: &System) {
    b := try sys.arena.Slice[u8](WebpSequence.Len())
    // x, y, declared width, bitstream size, odd chunk padding and coded width.
    positions := [52, 55, 58, 72, 48, 77]
    values := [2, 2, 0, 25, 41, 3]
    for i in 0..positions.Len() {
        b.CopyFrom(&WebpSequence)
        b[positions[i]] = Trunc[u8](values[i])
        var r := try FrameReader.New(sys.arena, b[..], DefaultLimits)
        ExpectFrameError(mut r)
    }
    b.CopyFrom(&WebpSequence)
    b[30] = 0
    var failed := false
    _ = FrameReader.New(sys.arena, b[..], DefaultLimits) else err {
        failed = IsErrInvalid(err)
    }
    Assert(failed)
    var unsupported := false
    _ = FrameReader.New(sys.arena, &VecVp8Lossy, DefaultLimits) else err {
        unsupported = IsErrUnsupported(err)
    }
    Assert(unsupported)
}

FrameEdges(a: &Arena, data: []u8, canvas: int, n: int): image.Error!void {
    var small := false
    _ = FrameReader.New(a, data, MbLimits(canvas - 1)) else err {
        small = IsErrTooLarge(err)
    }
    Assert(small)
    for cap in [n - 1, n] {
        var limits := MbLimits(canvas)
        limits.max_frames = cap
        var r := try FrameReader.New(a, data, limits)
        for _ in 0..cap {
            Assert((try r.Next()).Must().image.data.Len() == canvas)
        }
        if cap == n {
            Assert((try r.Next()).IsNone())
        } else {
            var limited := false
            _ = r.Next() else err { limited = IsErrTooLarge(err) }
            Assert(limited)
            ExpectFrameError(mut r)
        }
    }
}

test "Frames enforce total frame count and one decoded canvas at the exact bounds" (sys: &System) {
    try FrameEdges(sys.arena, &VecAnimGif, 256, 3)
    try FrameEdges(sys.arena, &WebpSequence, 48, 6)
}

test "Frames reject each truncated container prefix and require the GIF trailer" (sys: &System) {
    for i in 0..WebpSequence.Len() {
        var rejected := false
        _ = FrameReader.New(sys.arena, WebpSequence[..i], DefaultLimits) else err {
            rejected = IsErrInvalid(err)
        }
        Assert(rejected)
    }
    gif := try MbGif(sys.arena, 8, 8, 2, false)
    var r := try FrameReader.New(sys.arena, gif[..gif.Len() - 1], DefaultLimits)
    Assert((try r.Next()).IsSome() && (try r.Next()).IsSome())
    ExpectFrameError(mut r)
}
