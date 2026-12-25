// Why: a color that is one step off in every pixel is invisible in a photo and
// wrong in every measurement: a gray image must decode to equal channels.
//
// What: tests of the conversion from YCbCr to RGB, for images with three
// channels and for Adobe's with four.
//
// How: JpegParts writes one flat block per color, whose samples are known without
// a decoder. The expected values come from the equations of JFIF in f64.

import std.image
import std.math

const ColorsAcross: int = 16
const ColorsInAll: int = 256

// Samples of one block: Y, Cb and Cr.
type Ycc = [3]int

// GrayAt goes through every shade of gray.
GrayAt(i: int): Ycc {
    return [i, 128, 128]
}

// ColorAt spreads over the cube: the factors are odd, so that each channel goes
// through all of its 256 values.
ColorAt(i: int): Ycc {
    return [(i * 37 + 11) % 256, (i * 101 + 64) % 256, (i * 59 + 200) % 256]
}

// FlatColors writes 16 by 16 blocks. With is_ycck the file has the mark of Adobe
// for YCCK and a fourth channel of 255, which leaves the other three as they are.
FlatColors(a: &Arena, at: fn(int): Ycc, is_ycck: bool): OutOfMemory!image.Image from a {
    var scratch := try a.Sub()
    defer scratch.Free()
    var parts := try NewJpegParts(&scratch)
    if is_ycck {
        // The name, version 100, two sets of flags and the transform.
        try parts.Segment(0xEE, &[0x41, 0x64, 0x6F, 0x62, 0x65, 0, 100, 0, 0, 0, 0, 2])
    }
    channels := if is_ycck { 4 } else { 3 }
    try {
        parts.Tables()
        parts.Frame(0xC0, ColorsAcross * 8, ColorsAcross * 8, channels)
        parts.Scan(channels, 0, 63, 0)
    }
    var last: [4]int = [128; 4]
    for i in 0..ColorsInAll {
        color := at(i)
        samples: [4]int = [color[0], color[1], color[2], 255]
        for c in 0..channels {
            try parts.Mean(samples[c] - last[c])
            last[c] = samples[c]
            // The end of the block.
            try parts.Bits(0, 1)
        }
    }
    try parts.EndScan()
    return DecodeJpeg(a, try parts.Done(), DefaultLimits).Must()
}

// ExactRgb converts by the equations of JFIF, without rounding.
ExactRgb(color: Ycc): [3]f64 {
    y := Cast[f64](color[0])
    cb := Cast[f64](color[1] - 128)
    cr := Cast[f64](color[2] - 128)
    return [y + 1.402 * cr, y - 0.344136286 * cb - 0.714136286 * cr, y + 1.772 * cb]
}

// AssertNearest checks all pixels of each block.
AssertNearest(img: &image.Image, at: fn(int): Ycc) {
    for i in 0..ColorsInAll {
        exact := ExactRgb(at(i))
        for p in 0..64 {
            x := i % ColorsAcross * 8 + p % 8
            y := i / ColorsAcross * 8 + p / 8
            for c in 0..3 {
                found := Cast[f64](img.data[(y * img.width + x) * 3 + c])
                want := math.Min(math.Max(exact[c], 0.0), 255.0)
                // The factors are rounded to 1/65536, which moves a sum by up to
                // 0.002.
                Assert(math.Abs(found - want) <= 0.502)
            }
        }
    }
}

test "JPEG YCbCr and YCCK give every gray equal channels" (sys: &System) {
    for is_ycck in [false, true] {
        img := try FlatColors(sys.arena, GrayAt, is_ycck)
        AssertNearest(&img, GrayAt)
        for i in 0..img.width * img.height {
            Assert(img.data[i * 3] == img.data[i * 3 + 1])
            Assert(img.data[i * 3] == img.data[i * 3 + 2])
        }
    }
}

test "JPEG YCbCr and YCCK give the nearest color" (sys: &System) {
    for is_ycck in [false, true] {
        img := try FlatColors(sys.arena, ColorAt, is_ycck)
        AssertNearest(&img, ColorAt)
    }
}
