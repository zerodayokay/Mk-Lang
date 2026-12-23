# std.image

`std.image` encodes and decodes PNG images with 8 or 16 bits per channel and compares images pixel by pixel with a tolerance for rasteriser edge differences. `DecodePng` bounds every dimension and decoded byte count by `DecodeLimits` and never panics on untrusted input.

Read the [library guide](README.md) first.

```mk
// verdict: parse
import std.image
```

## Contents

- [The main pieces](#the-main-pieces)
- [PNG forms and limits](#png-forms-and-limits)
- [Image comparison](#image-comparison)
- [Errors](#errors)
- [Examples](#examples): [encode and decode a PNG](#encode-and-decode-a-png), [compare two images](#compare-two-images)
- [API](#api)

## The main pieces

| Task | Use |
|---|---|
| Describe pixel memory | `Image` with `Pixels` (`Gray8`, `Rgb8`, `Rgba8`, `Gray16`, `Rgb16`, `Rgba16`) |
| Write a PNG file | `EncodePng` |
| Read a PNG file safely | `DecodePng` with `DecodeLimits` (`DefaultDecodeLimits`) |
| Diff two images with tolerance | `Compare` returning `Difference` |

`Image.data` holds tightly packed rows, top row first, with length `width * height * channels`, twice that with 16 bits per channel. A channel of 16 bits has its low byte first.

## PNG forms and limits

`DecodePng` accepts every color type and depth of PNG, interlaced or not, and gives the fewest channels that hold the image:

| In the file | `Pixels` |
|---|---|
| Grayscale with 1, 2, 4 or 8 bits | `Gray8`, scaled so that the greatest value is 255 |
| RGB with 8 bits, or a palette | `Rgb8` |
| RGBA or grayscale with alpha, with 8 bits | `Rgba8` |
| Any of these with a `tRNS` chunk, which gives a color or the palette transparency | `Rgba8` |
| The same with 16 bits | `Gray16`, `Rgb16`, `Rgba16` |

It checks every chunk CRC-32 and scanline filter byte (0 through 4), and enforces `DecodeLimits` before allocating pixel buffers:

- `DefaultDecodeLimits` allows up to 16,384 × 16,384 pixels and 256 MiB (`max_bytes: 268435456`).
- Images exceeding `max_width`, `max_height` or `max_bytes` fail with `TooLarge`. `max_bytes` counts the decoded image, so 16 bits and transparency count as well.
- A pixel that names a color beyond the end of the palette fails with `Invalid(BadImage)`.
- Unknown critical chunks fail with `Unsupported`.
- Color spaces are not converted: `gAMA`, `cHRM`, `sRGB`, `iCCP` and `cICP` have no effect.

## Image comparison

`Compare(a, b, tolerance)` scans both images without allocating:

- `max`: largest per-channel absolute difference.
- `over`: count of pixels where any channel difference exceeds `tolerance`.
- `isolated`: count of pixels over `tolerance` none of whose 4-neighbours is within `tolerance`. Rasteriser edge differences typically have `isolated == 0` even when `over > 0`.
- `pixels`: total pixel count (`width * height`).

## Errors

`image.Error` is open (`Invalid | Unsupported | TooLarge | OutOfMemory`). `Invalid(why)` carries a `Why` variant naming the failure (`BadSignature`, `BadCrc`, `BadChunk`, `BadHeader`, `BadZlib`, `BadFilter`, `Truncated`, `BadImage`, `SizeMismatch`).

## Examples

### Encode and decode a PNG

```mk
// verdict: ok
import std.image

export Main(sys: &System): image.Error!void {
    var pixels: [16]u8 = [
        255, 0, 0, 255, 0, 255, 0, 255,
        0, 0, 255, 255, 255, 255, 255, 255,
    ]
    img := image.Image(width: 2, height: 2, pixels: image.Pixels.Rgba8, data: pixels[..])
    png := try image.EncodePng(sys.arena, img)
    decoded := try image.DecodePng(sys.arena, png, image.DefaultDecodeLimits)
    Assert(decoded.width == 2 && decoded.height == 2)
}
```

### Compare two images

```mk
// verdict: ok
import std.image

export Main(sys: &System): image.Error!void {
    _ = sys
    var a_px: [4]u8 = [100, 100, 100, 255]
    var b_px: [4]u8 = [101, 100, 100, 255]
    a := image.Image(width: 1, height: 1, pixels: image.Pixels.Rgba8, data: a_px[..])
    b := image.Image(width: 1, height: 1, pixels: image.Pixels.Rgba8, data: b_px[..])
    diff := try image.Compare(&a, &b, 2)
    Assert(diff.max == 1 && diff.over == 0 && diff.isolated == 0)
}
```

## API

<!-- api:begin -->
Stability: Provisional.

### `Compare`

```
export Compare(a: &Image, b: &Image, tolerance: int): Error!Difference
```

- Errors: Error (OutOfMemory, Invalid(why: Why), TooLarge, Unsupported)

Compares a and b channel by channel, in steps of their depth: 257 steps of
16 bits are one of 8. Errors: Invalid(SizeMismatch). O(pixels); allocates
nothing.

### `DecodeLimits`

```
export struct DecodeLimits
```

What DecodePng accepts. Start from DefaultDecodeLimits.

Fields:

- `max_width: int`
- `max_height: int`
- `max_bytes: int`: Decoded bytes at most; also bounds the inflate output.

### `DecodePng`

```
export DecodePng(a: &Arena, bytes: []u8, limits: DecodeLimits): Error!Image from a
```

- Flows: The result borrows from a.
- Errors: Error (OutOfMemory, Invalid(why: Why), TooLarge, Unsupported)

Decodes a PNG of any color type and depth, interlaced or not, to the fewest
channels that hold it: Gray8, Rgb8 or Rgba8, and with 16 bits per sample
Gray16, Rgb16 or Rgba16. Fewer than 8 bits are scaled to 8, a palette gives
its colors, and gray with alpha or a color that stands for holes gives RGBA.

Never panics on its input. Errors: Invalid(why), Unsupported for an unknown
critical chunk, TooLarge, OutOfMemory. O(bytes + pixels); allocates the image
in a, bounded by limits.max_bytes. A failed decode retains no pixel buffer.
Scratch is about twice the size of the image at most and, for split
payloads, a copy of the compressed bytes. Chunk bookkeeping is O(1).

### `DefaultDecodeLimits`

```
export const DefaultDecodeLimits: DecodeLimits
```

16,384 by 16,384, 256 MiB.

### `Difference`

```
export struct Difference
```

How two images differ.

Fields:

- `max: int`: The largest channel difference.
- `over: int`: Pixels with a channel over tolerance.
- `isolated: int`: Pixels over tolerance none of whose 4-neighbours is within it.
- `pixels: int`

### `EncodePng`

```
export EncodePng(a: &Arena, img: Image): Error![]u8 from a
```

- Flows: The result borrows from a.
- Errors: Error (OutOfMemory, Invalid(why: Why), TooLarge, Unsupported)

Encodes img as a PNG with the depth of its pixels. Errors:
Invalid(BadImage), OutOfMemory. O(bytes); allocates the file in a.

### `Error`

```
export open type Error = Invalid | Unsupported | TooLarge | OutOfMemory
```

Every error std.image returns.

### `Image`

```
export struct Image
```

Pixels in memory: rows top first, tightly packed.

Fields:

- `width: int`
- `height: int`
- `pixels: Pixels`
- `data: []u8`

### `Invalid`

```
export error Invalid(why: Why)
```

The input is malformed, for the reason given.

### `Pixels`

```
export open enum Pixels
```

How pixels are stored. With 16 bits per channel the low byte comes first.

Variants:

- `Gray8`
- `Rgb8`
- `Rgba8`
- `Gray16`
- `Rgb16`
- `Rgba16`

### `TooLarge`

```
export error TooLarge
```

The image passes the limits.

### `Unsupported`

```
export error Unsupported
```

A PNG with a critical chunk that this decoder does not know.

### `Why`

```
export open enum Why
```

Why an image was refused.

Variants:

- `BadSignature`
- `BadCrc`
- `BadChunk`
- `BadHeader`
- `BadZlib`
- `BadFilter`
- `Truncated`
- `BadImage`
- `SizeMismatch`

<!-- api:end -->
