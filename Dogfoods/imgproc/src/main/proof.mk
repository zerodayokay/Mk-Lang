// Why: before converting a collection, check a lossless PNG round trip
// under an explicit allocation limit without writing a partial file.
// What: imgproc proof IN for PGM, PPM and the deterministic synth source.
// How: cap the codec arena, constrain the decoder to the original shape,
// and verify both independently reduced byte statistics and every pixel.

import src.pnm
import std.coll
import std.hash
import std.image
import std.mem
import std.simd

Proof(sys: &System, opts: &Options, path: str): WriteError!int {
    budget := opts.mem_limit else { 268435456 }
    if budget <= 0 {
        try sys.PrintErr("imgproc: proof requires a positive memory budget\n")
        return 2
    }
    limit := mem.Limit.New(sys.heap.Alloc(), budget)
    code := try ProofIn(sys, limit.Alloc(), path)
    if limit.Bytes() != 0 {
        try sys.PrintErr("imgproc: leaked codec memory\n")
        return 5
    }
    return code
}

ProofIn(sys: &System, a: &Alloc, path: str): WriteError!int {
    (img: loaded, code: code) := try Load(sys, a, path)
    src := loaded else { return code }
    defer src.Free(a)
    var arena := Arena.NewIn(a) else {
        try sys.PrintErr("imgproc: proof exceeded memory budget\n")
        return 5
    }
    defer arena.Free()
    stats := RoundTrip(&arena, &src) else e {
        match e {
            OutOfMemory {
                try sys.PrintErr("imgproc: proof exceeded memory budget\n")
                return 5
            }
            _ {
                try sys.PrintErr("imgproc: PNG round trip failed\n")
                return 3
            }
        }
    }
    try sys.Print("{w}x{h} {n} samples, {levels} levels, crc32 {crc}, exact PNG round trip\n",
        (w: src.width, h: src.height, n: src.Samples().Len(), levels: stats.levels, crc: stats.crc))
    return 0
}

struct Stats {
    levels: int
    crc: u32
}

error Changed

// Compare the original bytes, including non-255 PNM samples. The proof
// preserves sample values and makes no claim about display color spaces.
RoundTrip(a: &Arena, src: &pnm.Image): Changed|image.Error!Stats {
    data := src.Samples()
    format := if src.channels == 1 { image.Pixels.Gray8 } else { image.Pixels.Rgb8 }
    original := image.Image(width: src.width, height: src.height, pixels: format, data: data)
    compressed := try image.EncodePng(a, original)
    var limits := image.DefaultDecodeLimits
    limits.max_width = src.width
    limits.max_height = src.height
    limits.max_bytes = data.Len()
    decoded := try image.DecodePng(a, compressed, limits)
    diff := try image.Compare(&original, &decoded, 0)
    if diff.max != 0 || diff.over != 0 || diff.isolated != 0 || diff.pixels != src.width * src.height {
        fail Changed
    }
    if !simd.Equal(data, decoded.data) {
        fail Changed
    }
    var seen := try coll.Bitset.New(a, 256)
    for value in decoded.data {
        seen.Set(int(value))
    }
    return Stats(levels: seen.Count(), crc: hash.Crc32(decoded.data))
}
