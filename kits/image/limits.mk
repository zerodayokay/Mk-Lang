// Why: image decoders must enforce caller-configurable dimension, allocation,
// frame and work bounds before allocating pixel buffers, and safely read
// multi-byte big/little-endian integers without unsafe pointer casts.
//
// What: Limits, DefaultLimits, LimitsFromStd, PngLimitsOf, CheckImageDims,
// and checked byte readers backed by std.binary.
//
// How: checked 64-bit integer arithmetic prior to arena allocation, returning
// std.image.TooLarge or Invalid(Why.Truncated) cleanly.

import std.binary
import std.image

/// DefaultMaxFrames caps animated GIF decoding when using DefaultLimits.
export const DefaultMaxFrames: int = 4096

/// DefaultMaxBlockVisits caps the work of a JPEG when using DefaultLimits. The
/// usual ten scans of a progressive image go through each block at most six
/// times, so such an image of any size within the other default limits passes.
export const DefaultMaxBlockVisits: int = 1 << 25

/// Limits bounds decoded dimensions, pixel buffer bytes, animated frame count
/// and the work of a JPEG.
export struct Limits {
    export max_width: int
    export max_height: int
    export max_bytes: int
    export max_frames: int
    /// The blocks of 8 by 8 samples that all scans of one JPEG go through
    /// together. A scan of a few bytes still goes through the whole image, so
    /// the length of the file is no bound. A value of zero or less selects
    /// DefaultMaxBlockVisits.
    export max_block_visits: int
}

/// DefaultLimits allows up to 16384x16384 images, 256 MiB output, 4096 frames
/// and DefaultMaxBlockVisits.
export const DefaultLimits: Limits = Limits(
    max_width: 16384,
    max_height: 16384,
    max_bytes: 268435456,
    max_frames: DefaultMaxFrames,
    max_block_visits: DefaultMaxBlockVisits,
)

/// LimitsFromStd converts std.image.DecodeLimits into a kit Limits value.
export LimitsFromStd(d: image.DecodeLimits): Limits {
    return Limits(
        max_width: d.max_width,
        max_height: d.max_height,
        max_bytes: d.max_bytes,
        max_frames: DefaultMaxFrames,
        max_block_visits: DefaultMaxBlockVisits,
    )
}

/// PngLimitsOf converts limits into std.image.DecodeLimits for DecodePng; a
/// bound of zero or less (no bound here) becomes the largest DecodePng takes.
export PngLimitsOf(limits: Limits): image.DecodeLimits {
    var d := image.DefaultDecodeLimits
    d.max_width = if limits.max_width > 0 { limits.max_width } else { 2147483647 }
    d.max_height = if limits.max_height > 0 { limits.max_height } else { 2147483647 }
    d.max_bytes = if limits.max_bytes > 0 { limits.max_bytes } else { 9223372036854775807 }
    return d
}

/// CheckImageDims validates width, height, channels-per-pixel, and total byte size.
export CheckImageDims(w: int, h: int, bpp: int, limits: Limits): image.Error!int {
    if w <= 0 || h <= 0 || bpp <= 0 {
        fail image.Invalid(why: image.Why.BadHeader)
    }
    if limits.max_width > 0 && w > limits.max_width {
        fail image.TooLarge
    }
    if limits.max_height > 0 && h > limits.max_height {
        fail image.TooLarge
    }
    w64 := i64(w)
    h64 := i64(h)
    b64 := i64(bpp)
    if w64 > 2_000_000_000 / h64 {
        fail image.TooLarge
    }
    pixels := w64 * h64
    if pixels > 2_000_000_000 / b64 {
        fail image.TooLarge
    }
    total := Trunc[int](pixels * b64)
    if limits.max_bytes > 0 && total > limits.max_bytes {
        fail image.TooLarge
    }
    return total
}

/// ClampByte clamps an integer into 0..255.
export ClampByte(x: int): u8 {
    if x <= 0 {
        return 0
    }
    if x >= 255 {
        return 255
    }
    return Trunc[u8](x)
}

/// ReadU16BE reads an unsigned 16-bit big-endian integer from data at off.
export ReadU16BE(data: []u8, off: int): image.Error!int {
    v := binary.Big.U16(data, off) else fail image.Invalid(why: image.Why.Truncated)
    return int(v)
}

/// ReadU16LE reads an unsigned 16-bit little-endian integer from data at off.
export ReadU16LE(data: []u8, off: int): image.Error!int {
    v := binary.Little.U16(data, off) else fail image.Invalid(why: image.Why.Truncated)
    return int(v)
}

/// ReadU32LE reads an unsigned 32-bit little-endian integer into u32 at off.
export ReadU32LE(data: []u8, off: int): image.Error!u32 {
    v := binary.Little.U32(data, off) else fail image.Invalid(why: image.Why.Truncated)
    return v
}

/// MatchesMagic checks whether data starts with magic bytes.
export MatchesMagic(data: []u8, magic: str): bool {
    mb := magic.AsBytes()
    if data.Len() < mb.Len() {
        return false
    }
    for i in 0..mb.Len() {
        if data[i] != mb[i] {
            return false
        }
    }
    return true
}
