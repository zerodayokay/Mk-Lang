# image

Memory-safe, zero-`unsafe`, bounded image decoders for Mk built on [`std.image`](../../doc/std/image.md). Decodes baseline and progressive JPEG, single-frame and animated GIF, and still or animated WebP into `std.image.Image`, plus auto-detection that delegates PNG to `std.image.DecodePng` under the same caller limits.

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

## Read one display at a time

Use `FrameReader` for GIF or animated WebP. The reader borrows the compressed byte slice for one forward pass. It needs the bytes in memory and decodes only the frames you request. `New` checks the header, including the declared RIFF extent for WebP. `Next` reads one display in straight RGBA8, top row first. Stop at any display to avoid decoding later frames.

This example prints the dimensions and original frame delays. Import `std.mem` for the allocator limit. Use the `raw` bytes from the quick start.

```mk
budget := mem.Limit.New(sys.heap.Alloc(), 16 * 1024 * 1024)
var work := try Arena.NewIn(budget.Alloc())
defer work.Free()
var reader := try image.FrameReader.New(&work, raw, image.DefaultLimits)
size := reader.Size()
try sys.Print("{w}x{h}\n", (w: size.width, h: size.height))
for frame := try reader.Next() {
    try sys.Print("{ms} ms\n", (ms: frame.delay_ms))
}
last := reader.Current().Must()
_ = last.image.data
```

`Next` and `Current` lend the display until the next mutable operation on the reader. Use `try frame.Clone(&arena)` to keep a display in a separate arena. Each clone copies one full canvas. The [installed client test](../../tests/programs/kit_image/tests_client.mk) keeps the first display while advancing to the second.

- `Current` returns `none` before the first display. After the trailer it still returns the last display. Subsequent calls to `Next` return `none`.
- A decode error ends the pass. Discard the reader. `Current` now returns `none` and another `Next` reports `Invalid`. Recreate the reader to retry or replay.
- `LoopCount` returns the raw loop field. Zero signals indefinite repetition. For GIF the initial value is one. A NETSCAPE extension updates it when read. The caller schedules displays and repetition.
- GIF draws on transparent black and clips rectangles to the logical screen. Transparent indices preserve the previous pixel. Disposal 2 clears the rectangle before the next image. Disposal 3 restores the pixels that preceded it. The reader checks the GIF trailer. `DecodeGif` still stops after the first frame.
- WebP supports offset frames, replacement, source-over blending, keep and clear disposal, and changes between VP8, VP8 with ALPH and VP8L. It uses a transparent canvas, ignoring the optional ANIM background hint. It follows the integer RGBA blending of [libwebp](https://github.com/webmproject/libwebp/blob/v1.6.0/src/demux/anim_decode.c). It preserves zero delays and rejects rectangles outside the canvas. Color profiles and metadata have no effect on the returned samples.

### Choose the memory limit

`max_bytes` bounds one display in `FrameReader`. The GIF index extent and individual WebP pixel buffers are also checked. `max_frames` counts every decoded display. A nonpositive frame limit selects 4,096. Nonpositive dimension or byte limits remove that caller cap. The decoder still checks arithmetic and its internal buffer ceiling.

A WebP canvas of width *w* and height *h* uses `4 * w * h` bytes. GIF reserves a second canvas for restore-previous. Only the visible rectangle is copied for that disposal. Per-frame scratch includes one GIF row or WebP planes, transforms and entropy tables. It returns to the arena's backing allocator before `Next` returns.

Use `Arena.NewIn` with `std.mem.Limit` as above to bound the total live allocation, including arena chunks and codec scratch. Reserve space separately for the compressed input and any retained copies. Exceeding a format limit gives `TooLarge`. A backing allocator refusal gives `OutOfMemory`.

## Supported formats

- **JPEG (`DecodeJpeg`)**: Baseline (`SOF0`) and Progressive (`SOF2`) with canonical Huffman tables, 8/16-bit quantization tables, restart intervals (`DRI`/`RST`), integer 8×8 IDCT, chroma upsampling (`4:4:4`, `4:2:2`, `4:4:0`, `4:2:0`), and `Gray8`, `YCbCr -> RGB`, and Adobe `CMYK`/`YCCK -> RGB` output.
- **GIF (`DecodeGif`, `DecodeGifAnimation`)**: GIF87a and GIF89a with LZW decompression, local/global color tables, transparency, interlacing, and frame disposal methods `0..3`.
- **WebP (`DecodeWebp`)**: RIFF container (`VP8 `, `VP8L`, `VP8X`, `ALPH`), full `VP8L` lossless (all 4 transforms, color cache, canonical prefix & meta codes, 2D LZ77 distances) and `VP8` lossy keyframes (boolean arithmetic coder, intra 4×4/16×16/8×8 prediction, WHT + IDCT, loop filtering, chroma interpolation and BT.601 `YUV -> RGB`), plus first-frame composition for `ANMF`. A partial first frame is placed at its declared offset on a transparent RGBA8 canvas. Full-canvas `VP8` without alpha still returns RGB8. Chunk payloads and padding must fit the enclosing frame and RIFF lengths.
- **Auto-detect (`Decode`)**: Sniffs JPEG, GIF, WebP, and PNG (delegating PNG to `std.image.DecodePng` via `PngLimitsOf(limits)`).

## Core API

| Symbol | Signature / Fields | Purpose |
|---|---|---|
| `Decode` | `Decode(a: &Arena, data: []u8, limits: Limits): std.image.Error!std.image.Image from a` | Auto-detects JPEG, GIF, WebP, or PNG and decodes under `limits` |
| `DecodeJpeg` | `DecodeJpeg(a: &Arena, data: []u8, limits: Limits): std.image.Error!std.image.Image from a` | Decodes baseline or progressive JPEG |
| `DecodeGif` | `DecodeGif(a: &Arena, data: []u8, limits: Limits): std.image.Error!std.image.Image from a` | Decodes only the first composited RGBA8 frame |
| `DecodeGifAnimation` | `DecodeGifAnimation(a: &Arena, data: []u8, limits: Limits): std.image.Error!GifAnimation from a` | Decodes all composited RGBA8 frames with timing and loop count |
| `DecodeWebp` | `DecodeWebp(a: &Arena, data: []u8, limits: Limits): std.image.Error!std.image.Image from a` | Decodes `VP8`, `VP8L`, or `VP8X`+`ALPH` WebP |
| `FrameReader` | `New(a, data, limits)`, `Next()`, `Current()`, `Size()`, `LoopCount()` | Borrows one composited GIF or WebP display at a time |
| `Frame` | Alias of `GifFrame`, with `image`, `delay_ms` and `Clone(a)` | Copy a display to keep it |
| `Limits` | `max_width: int`, `max_height: int`, `max_bytes: int`, `max_frames: int`, `max_block_visits: int` | Dimension, total output byte, animation frame and JPEG work caps |
| `DefaultLimits` | `16384 × 16384`, `256 MiB`, `4096` frames (`DefaultMaxFrames`), 33,554,432 block visits (`DefaultMaxBlockVisits`) | Default format limits |
| `LimitsFromStd` / `PngLimitsOf` | Converts between `std.image.DecodeLimits` and kit `Limits` | Shares one policy across PNG and kit decoders |
| `GifAnimation` / `GifFrame` | `width`, `height`, `loop_count`, `frames: []GifFrame` (`image`, `delay_ms`) | Decoded GIF animation container |
| `CheckImageDims` | `CheckImageDims(w, h, bpp, limits): std.image.Error!int` | Checked 64-bit overflow and limit validation |

## Memory bounds & testing

- `Limits.max_bytes` (when positive) is validated with checked 64-bit arithmetic **before** allocating pixel buffers; exceeding any bound fails with `std.image.TooLarge`.
- `DecodeGifAnimation` counts the cumulative size of all decoded RGBA8 frames against `Limits.max_bytes` (and caps frame count by `Limits.max_frames`, defaulting to `DefaultMaxFrames` when `<= 0`); `DecodeGif` stops immediately after the first frame.
- `Limits.max_block_visits` bounds the work of a JPEG. Every scan goes through all 8×8 blocks of its channels, even when it says in a few bytes that they stay as they are, so a short file with many scans costs as much as a long one. `DecodeJpeg` adds up the blocks and fails with `std.image.TooLarge` before the scan that would pass the limit. Zero or less selects `DefaultMaxBlockVisits`. A scan whose data end before its last block fails with `Invalid(Why.Truncated)`, at a marker as at the end of the file.
- `VP8L` prefix-code groups beyond the first count against `Limits.max_bytes`, and code lengths must form a complete prefix code.
- The frame tests check complete displays, timing, clipped rectangles, temporary storage and allocator refusals. The reference fixtures use [GIF89a](https://www.w3.org/Graphics/GIF/spec-gif89a.txt), the [WebP container format](https://developers.google.com/speed/webp/docs/riff_container), [VP8](https://www.rfc-editor.org/rfc/rfc6386.html) and [WebP lossless coding](https://www.rfc-editor.org/rfc/rfc9649.html).

Run the frame checks from `kits/image`

```sh
mk test --strict --run "Frames "
mk test --strict --run "VP8 "
mk test --strict --run JPEG
mk test --strict --run fuzz_frames
```
