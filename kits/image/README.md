# image

Memory-safe, zero-`unsafe`, bounded image decoders for Mk built on [`std.image`](../../doc/std/image.md). Decodes baseline and progressive JPEG, single-frame and animated GIF, and lossy/lossless WebP into `std.image.Image`, plus auto-detection that delegates PNG to `std.image.DecodePng` under the same caller limits.

## Install

Add `image` offline from the toolchain's `kits/` directory:

```sh
mk install --kit image
```

Or declare it in `pkg.mk`:

```mk
const Package = pkg.Package(
    name: "viewer",
    mk: "0.14",
    bins: [pkg.Bin(name: "viewer", root: "src", subsystem: "console")],
    deps: [pkg.Dep(name: "image", kit: "image")],
)
```

Then `import image` (and `import std.image` as an alias such as `import stdimg = std.image` if you also reference `std.image` types directly). See the [kits guide](../../doc/kits.md) for `MK_KITS`, local `replace` overrides, and `mk vendor` offline builds.

## Quick start

```mk
import image
import std.fs
import stdimg = std.image

export Main(sys: &System): fs.Error|stdimg.Error|WriteError!void {
    var arena := try Arena.New(sys.heap)
    defer arena.Free()

    raw := try fs.ReadBytes(&arena, sys.io, "photo.webp")
    limits := image.Limits(
        max_width: 4096,
        max_height: 4096,
        max_bytes: 32 * 1024 * 1024,
        ..zero,
    )

    // Sniffs JPEG, GIF, WebP, or PNG and enforces `limits` before allocating
    pic := try image.Decode(&arena, raw, limits)
    try sys.Print("{w}x{h} ({n} bytes)\n", (w: pic.width, h: pic.height, n: pic.data.Len()))
}
```

For animated GIFs, call `image.DecodeGifAnimation`:

```mk
anim := try image.DecodeGifAnimation(&arena, raw, image.DefaultLimits)
for frame in anim.frames {
    // frame.image is a composited RGBA8 std.image.Image; frame.delay_ms is display delay
    _ = frame.delay_ms
}
```

## Supported formats

- **JPEG (`DecodeJpeg`)**: Baseline (`SOF0`) and Progressive (`SOF2`) with canonical Huffman tables, 8/16-bit quantization tables, restart intervals (`DRI`/`RST`), integer 8×8 IDCT, chroma upsampling (`4:4:4`, `4:2:2`, `4:4:0`, `4:2:0`), and `Gray8`, `YCbCr -> RGB`, and Adobe `CMYK`/`YCCK -> RGB` output.
- **GIF (`DecodeGif`, `DecodeGifAnimation`)**: GIF87a and GIF89a with LZW decompression, local/global color tables, transparency, interlacing, and frame disposal methods `0..3`.
- **WebP (`DecodeWebp`)**: RIFF container (`VP8 `, `VP8L`, `VP8X`, `ALPH`), full `VP8L` lossless (all 4 transforms, color cache, canonical prefix & meta codes, 2D LZ77 distances) and `VP8` lossy keyframes (boolean arithmetic coder, intra 4×4/16×16/8×8 prediction, WHT + IDCT, BT.601 `YUV -> RGB`), plus first-frame composition for `ANMF`. A partial first frame is placed at its declared offset on a transparent RGBA8 canvas. Full-canvas `VP8` without alpha still returns RGB8. Chunk payloads and padding must fit the enclosing frame and RIFF lengths.
- **Auto-detect (`Decode`)**: Sniffs JPEG, GIF, WebP, and PNG (delegating PNG to `std.image.DecodePng` via `PngLimitsOf(limits)`).

## Core API

| Symbol | Signature / Fields | Purpose |
|---|---|---|
| `Decode` | `Decode(a: &Arena, data: []u8, limits: Limits): std.image.Error!std.image.Image from a` | Auto-detects JPEG, GIF, WebP, or PNG and decodes under `limits` |
| `DecodeJpeg` | `DecodeJpeg(a: &Arena, data: []u8, limits: Limits): std.image.Error!std.image.Image from a` | Decodes baseline or progressive JPEG |
| `DecodeGif` | `DecodeGif(a: &Arena, data: []u8, limits: Limits): std.image.Error!std.image.Image from a` | Decodes only the first composited RGBA8 frame |
| `DecodeGifAnimation` | `DecodeGifAnimation(a: &Arena, data: []u8, limits: Limits): std.image.Error!GifAnimation from a` | Decodes all composited RGBA8 frames with timing and loop count |
| `DecodeWebp` | `DecodeWebp(a: &Arena, data: []u8, limits: Limits): std.image.Error!std.image.Image from a` | Decodes `VP8`, `VP8L`, or `VP8X`+`ALPH` WebP |
| `Limits` | `max_width: int`, `max_height: int`, `max_bytes: int`, `max_frames: int` | Dimension, total output byte, and animation frame caps |
| `DefaultLimits` | `16384 × 16384`, `256 MiB`, `4096` frames (`DefaultMaxFrames`) | Safe defaults for untrusted inputs |
| `LimitsFromStd` / `PngLimitsOf` | Converts between `std.image.DecodeLimits` and kit `Limits` | Shares one policy across PNG and kit decoders |
| `GifAnimation` / `GifFrame` | `width`, `height`, `loop_count`, `frames: []GifFrame` (`image`, `delay_ms`) | Decoded GIF animation container |
| `CheckImageDims` | `CheckImageDims(w, h, bpp, limits): std.image.Error!int` | Checked 64-bit overflow and limit validation |

## Memory bounds & testing

- `Limits.max_bytes` (when positive) is validated with checked 64-bit arithmetic **before** allocating pixel buffers; exceeding any bound fails with `std.image.TooLarge`.
- `DecodeGifAnimation` counts the cumulative size of all decoded RGBA8 frames against `Limits.max_bytes` (and caps frame count by `Limits.max_frames`, defaulting to `DefaultMaxFrames` when `<= 0`); `DecodeGif` stops immediately after the first frame.
- `VP8L` prefix-code groups beyond the first count against `Limits.max_bytes`, and code lengths must form a complete prefix code.
- All working scratch buffers live in a sub-arena (`a.Sub()`) freed before the decoder returns.
- Pure Mk, zero `unsafe`, runs identically on all targets. Run the test suite from `kits/image`:

```sh
mk test
```
