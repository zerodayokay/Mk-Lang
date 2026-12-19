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
