// Why: a texture may be a PNG with 16 bits per channel, which the GPU upload
// does not take.
// What: tests that ToRgba8 brings each such format to the nearest 8 bits.
// How: one or two pixels with values worked out by hand; 128 is 0x80 and
// 0x8080 / 257 exactly, 0x0081 is just over half a step and 0x0080 just under.

import std.image
import std.simd

test "a texture with 16 bits per channel becomes RGBA8" (sys: &System) {
    gray: [4]u8 = [0x80, 0x80, 0xff, 0xff]
    from_gray := try ToRgba8(
        sys.arena,
        image.Image(width: 2, height: 1, pixels: image.Pixels.Gray16, data: gray[..]),
        1,
    )
    Assert(from_gray.pixels == image.Pixels.Rgba8)
    Assert(simd.Equal(from_gray.data, &[128, 128, 128, 255, 255, 255, 255, 255]))

    rgb: [6]u8 = [0x81, 0x00, 0x80, 0x00, 0x00, 0xff]
    from_rgb := try ToRgba8(
        sys.arena,
        image.Image(width: 1, height: 1, pixels: image.Pixels.Rgb16, data: rgb[..]),
        1,
    )
    Assert(simd.Equal(from_rgb.data, &[1, 0, 254, 255]))

    rgba: [8]u8 = [0x01, 0x01, 0x02, 0x02, 0x03, 0x03, 0x04, 0x04]
    from_rgba := try ToRgba8(
        sys.arena,
        image.Image(width: 1, height: 1, pixels: image.Pixels.Rgba16, data: rgba[..]),
        1,
    )
    Assert(simd.Equal(from_rgba.data, &[1, 2, 3, 4]))
}
