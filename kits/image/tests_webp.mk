// Why: the RIFF envelope, subframe origin and alpha predictors affect pixels.
// What: still image entry points for WebP, including animated input.
// How: exercise both edges with known residuals and an offset first frame.

import std.image

test "WebP still returns the composited first frame at its offset" (sys: &System) {
    first := try DecodeWebp(sys.arena, &WebpSequence, DefaultLimits)
    Assert(first.width == 4 && first.height == 3 && first.pixels == image.Pixels.Rgba8)
    Assert(first.data.Len() == 48)
    for i in 0..48 {
        Assert(first.data[i] == WebpComposed[i])
    }
}

test "WebP still confines its image chunk to the declared RIFF length" (sys: &System) {
    data := try sys.arena.Slice[u8](VecVp8Lossy.Len())
    data.CopyFrom(&VecVp8Lossy)
    // The backing slice contains the payload beyond the RIFF prefix.
    data[4] = 12
    _ = DecodeWebp(sys.arena, data[..], DefaultLimits) else err {
        Assert(IsErrInvalid(err))
        return
    }
    Assert(false)
}

test "WebP still predicts the first column of horizontal alpha from above" (sys: &System) {
    try CheckAlphaFilter(sys.arena, 1)
}

test "WebP still predicts the first row of vertical alpha from the left" (sys: &System) {
    try CheckAlphaFilter(sys.arena, 2)
}

CheckAlphaFilter(a: &Arena, mode: int): image.Error!void {
    alpha := try a.Slice[u8](257)
    alpha[0] = Trunc[u8](mode << 2)
    for i in 1..257 {
        alpha[i] = 17
    }
    file := try MbWebpAlph(a, alpha[..])
    pic := try DecodeWebp(a, file, DefaultLimits)
    for y in 0..16 {
        for x in 0..16 {
            Assert(pic.data[(16 * y + x) * 4 + 3] == Trunc[u8](17 * (x + y + 1)))
        }
    }
}

// A 1 by 16 lossless image encoded by libwebp with a two-entry palette.
const Narrow: [40]u8 = [
    0x52, 0x49, 0x46, 0x46, 0x20, 0x00, 0x00, 0x00, 0x57, 0x45, 0x42, 0x50,
    0x56, 0x50, 0x38, 0x4C, 0x14, 0x00, 0x00, 0x00, 0x2F, 0x00, 0xC0, 0x03,
    0x00, 0x0F, 0xB0, 0xFF, 0xF3, 0x1F, 0xF3, 0x1F, 0x15, 0x26, 0x20, 0xA2,
    0xFF, 0x51, 0x55, 0x05,
]

test "WebP still accepts a palette wider than the display" (sys: &System) {
    limits := Limits(
        max_width: 1,
        max_height: 16,
        max_bytes: 64,
        max_frames: 1,
        max_block_visits: 0,
    )
    pic := try DecodeWebp(sys.arena, &Narrow, limits)
    Assert(pic.width == 1 && pic.height == 16)
    for y in 0..16 {
        Assert(pic.data[4 * y + y % 2] == 255)
        Assert(pic.data[4 * y + (1 - y % 2)] == 0)
        Assert(pic.data[4 * y + 2] == 0 && pic.data[4 * y + 3] == 255)
    }
}
