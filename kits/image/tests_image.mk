// Why: verify all kits/image decoders (baseline/progressive JPEG, animated and
// interlaced GIF, VP8L lossless, VP8 lossy, VP8X+ALPH) against real encoded
// bitstreams as well as dimension, byte, frame, and malformed-input bounds.
//
// What: unit and integration tests for kits/image.
//
// How: decodes embedded vectors from tests_vectors.mk and mutates headers/bounds
// to verify TooLarge, Unsupported, and Invalid error paths cleanly.

import std.image

IsErrTooLarge(err: image.Error): bool {
    match err {
        image.TooLarge { return true }
        _ { return false }
    }
}

IsErrInvalid(err: image.Error): bool {
    match err {
        image.Invalid(..) { return true }
        _ { return false }
    }
}

IsErrUnsupported(err: image.Error): bool {
    match err {
        image.Unsupported { return true }
        _ { return false }
    }
}

test "baseline 4:2:0 color JPEG and grayscale JPEG decode accurately" (sys: &System) {
    a := sys.arena
    img := DecodeJpeg(a, &VecBaselineJpeg, DefaultLimits).Must()
    Assert(img.width == 16 && img.height == 16 && img.pixels == image.Pixels.Rgb8)
    Assert(img.data.Len() == 16 * 16 * 3)
    tl := (2 * 16 + 2) * 3
    tr := (2 * 16 + 13) * 3
    Assert(img.data[tl] > 180 && img.data[tl + 1] < 80 && img.data[tl + 2] < 80)
    Assert(img.data[tr] < 80 && img.data[tr + 2] > 180)

    gimg := DecodeJpeg(a, &VecGrayJpeg, DefaultLimits).Must()
    Assert(gimg.width == 16 && gimg.height == 16 && gimg.pixels == image.Pixels.Gray8)
    Assert(gimg.data.Len() == 16 * 16)
    Assert(gimg.data[0] < 30 && gimg.data[15 * 16 + 15] > 210)
}

test "progressive SOF2 JPEG multi-scan with AC refinement decodes accurately" (sys: &System) {
    a := sys.arena
    pimg := DecodeJpeg(a, &VecProgJpeg, DefaultLimits).Must()
    Assert(pimg.width == 8 && pimg.height == 8 && pimg.pixels == image.Pixels.Gray8)
    p0 := Cast[int](pimg.data[0])
    Assert(p0 >= 134 && p0 <= 142)
}

test "animated GIF89a handles disposal previous transparency and delays" (sys: &System) {
    a := sys.arena
    anim := DecodeGifAnimation(a, &VecAnimGif, DefaultLimits).Must()
    Assert(anim.width == 8 && anim.height == 8)
    Assert(anim.loop_count == 0)
    Assert(anim.frames.Len() == 3)
    Assert(anim.frames[0].delay_ms == 50)
    Assert(anim.frames[1].delay_ms == 100)
    Assert(anim.frames[2].delay_ms == 150)

    f0 := anim.frames[0].image.data
    Assert(f0[0] == 255 && f0[1] == 0 && f0[2] == 0 && f0[3] == 255)

    f1 := anim.frames[1].image.data
    c22 := (2 * 8 + 2) * 4
    Assert(f1[c22] == 0 && f1[c22 + 1] == 255 && f1[c22 + 2] == 0 && f1[c22 + 3] == 255)
    Assert(f1[0] == 255 && f1[1] == 0 && f1[2] == 0)

    f2 := anim.frames[2].image.data
    c10 := 1 * 4
    c23 := (3 * 8 + 2) * 4
    c55 := (5 * 8 + 5) * 4
    Assert(f2[0] == 0 && f2[1] == 0 && f2[2] == 255 && f2[3] == 255)
    Assert(f2[c10] == 255 && f2[c10 + 1] == 0 && f2[c10 + 2] == 0 && f2[c10 + 3] == 255)
    Assert(f2[c22] == 0 && f2[c22 + 1] == 0 && f2[c22 + 2] == 255 && f2[c22 + 3] == 255)
    Assert(f2[c23] == 255 && f2[c23 + 1] == 0 && f2[c23 + 2] == 0 && f2[c23 + 3] == 255)
    Assert(f2[c55] == 255 && f2[c55 + 1] == 0 && f2[c55 + 2] == 0 && f2[c55 + 3] == 255)

    first := DecodeGif(a, &VecAnimGif, DefaultLimits).Must()
    Assert(first.width == 8 && first.height == 8 && first.data[0] == 255)
}

test "interlaced GIF89a deinterlaces rows in 4-pass order" (sys: &System) {
    a := sys.arena
    img := DecodeGif(a, &VecInterlacedGif, DefaultLimits).Must()
    Assert(img.width == 4 && img.height == 8 && img.pixels == image.Pixels.Rgba8)
    r0 := 0
    r1 := 1 * 4 * 4
    r4 := 4 * 4 * 4
    Assert(img.data[r0] == 10 && img.data[r0 + 1] == 20 && img.data[r0 + 2] == 30)
    Assert(img.data[r1] == 200 && img.data[r1 + 1] == 150 && img.data[r1 + 2] == 100)
    Assert(img.data[r4] == 10 && img.data[r4 + 1] == 20 && img.data[r4 + 2] == 30)
}

test "WebP VP8L lossless decodes transforms color cache and 2-bit palette" (sys: &System) {
    a := sys.arena
    img := DecodeWebp(a, &VecVp8lRgba, DefaultLimits).Must()
    Assert(img.width == 4 && img.height == 2 && img.pixels == image.Pixels.Rgba8)
    for i in 0..7 {
        o := i * 4
        Assert(img.data[o] == 100 && img.data[o + 1] == 50 && img.data[o + 2] == 200 && img.data[o + 3] == 255)
    }
    p7 := 7 * 4
    Assert(img.data[p7] == 110 && img.data[p7 + 1] == 50 && img.data[p7 + 2] == 60 && img.data[p7 + 3] == 255)

    pimg := DecodeWebp(a, &VecVp8lPalette, DefaultLimits).Must()
    Assert(pimg.width == 4 && pimg.height == 1 && pimg.pixels == image.Pixels.Rgba8)
    for x in 0..4 {
        base := x * 4
        want_r := Trunc[u8](10 + x * 10)
        want_g := Trunc[u8](20 + x * 10)
        want_b := Trunc[u8](30 + x * 10)
        Assert(pimg.data[base] == want_r && pimg.data[base + 1] == want_g && pimg.data[base + 2] == want_b && pimg.data[base + 3] == 255)
    }
}

test "WebP VP8 lossy keyframe and VP8X+ALPH decode accurately" (sys: &System) {
    a := sys.arena
    img := DecodeWebp(a, &VecVp8Lossy, DefaultLimits).Must()
    Assert(img.width == 16 && img.height == 16 && img.pixels == image.Pixels.Rgb8)
    Assert(img.data.Len() == 16 * 16 * 3)
    Assert(img.data[0] > img.data[1] && img.data[0] > img.data[2])

    aimg := DecodeWebp(a, &VecWebpAlph, DefaultLimits).Must()
    Assert(aimg.width == 16 && aimg.height == 16 && aimg.pixels == image.Pixels.Rgba8)
    Assert(aimg.data.Len() == 16 * 16 * 4)
    Assert(aimg.data[0] == img.data[0] && aimg.data[1] == img.data[1] && aimg.data[2] == img.data[2])
    Assert(aimg.data[3] == 180 && aimg.data[(15 * 16 + 15) * 4 + 3] == 180)
}

test "auto-detect Decode handles JPEG GIF WebP and rejects garbage" (sys: &System) {
    a := sys.arena
    Assert(Decode(a, &VecBaselineJpeg, DefaultLimits).Must().width == 16)
    Assert(Decode(a, &VecAnimGif, DefaultLimits).Must().width == 8)
    Assert(Decode(a, &VecVp8lRgba, DefaultLimits).Must().width == 4)
    bad: [8]u8 = [0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08]
    var bad_ok := false
    _ = Decode(a, &bad, DefaultLimits) else err {
        bad_ok = IsErrInvalid(err)
    }
    Assert(bad_ok)
}

test "dimension byte frame bounds and malformed inputs fail cleanly" (sys: &System) {
    a := sys.arena
    small_w := Limits(
        max_width: 8,
        max_height: 8,
        max_bytes: 1024 * 1024,
        max_frames: 64,
        max_block_visits: 0,
    )
    var jpg_large := false
    _ = DecodeJpeg(a, &VecBaselineJpeg, small_w) else err {
        jpg_large = IsErrTooLarge(err)
    }
    Assert(jpg_large)

    var vp8_large := false
    _ = DecodeWebp(a, &VecVp8Lossy, small_w) else err {
        vp8_large = IsErrTooLarge(err)
    }
    Assert(vp8_large)

    tiny_mem := Limits(
        max_width: 1000,
        max_height: 1000,
        max_bytes: 16,
        max_frames: 64,
        max_block_visits: 0,
    )
    var gif_mem := false
    _ = DecodeGif(a, &VecAnimGif, tiny_mem) else err {
        gif_mem = IsErrTooLarge(err)
    }
    Assert(gif_mem)

    var webp_mem := false
    _ = DecodeWebp(a, &VecVp8lRgba, tiny_mem) else err {
        webp_mem = IsErrTooLarge(err)
    }
    Assert(webp_mem)

    two_frames := Limits(
        max_width: 1000,
        max_height: 1000,
        max_bytes: 1024 * 1024,
        max_frames: 2,
        max_block_visits: 0,
    )
    var gif_frames := false
    _ = DecodeGifAnimation(a, &VecAnimGif, two_frames) else err {
        gif_frames = IsErrTooLarge(err)
    }
    Assert(gif_frames)

    var jpg_trunc := false
    _ = DecodeJpeg(a, VecBaselineJpeg[0..20], DefaultLimits) else err {
        jpg_trunc = IsErrInvalid(err)
    }
    Assert(jpg_trunc)

    var gif_trunc := false
    _ = DecodeGif(a, VecAnimGif[0..20], DefaultLimits) else err {
        gif_trunc = IsErrInvalid(err)
    }
    Assert(gif_trunc)

    var webp_trunc := false
    _ = DecodeWebp(a, VecVp8lRgba[0..18], DefaultLimits) else err {
        webp_trunc = IsErrInvalid(err)
    }
    Assert(webp_trunc)

    sof3_jpg: [12]u8 = [0xFF, 0xD8, 0xFF, 0xC3, 0x00, 0x08, 8, 0, 8, 0, 8, 1]
    var jpg_unsup := false
    _ = DecodeJpeg(a, &sof3_jpg, DefaultLimits) else err {
        jpg_unsup = IsErrUnsupported(err)
    }
    Assert(jpg_unsup)
}
