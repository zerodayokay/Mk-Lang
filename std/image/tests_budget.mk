// Why: a PNG's chunk boundaries and a rejected filter should not consume
// the caller's image budget.
// What: allocation contracts for a tiny fragmented PNG and late rejection.
// How: generate equivalent streams, measure peak arena charge and compare
// the live byte count before and after a failed decode.

import std.compress
import std.mem

DecodePeak(heap: &Heap, png: []u8): Error!int {
    counted := mem.Counting.New(heap.Alloc())
    var ar := try Arena.NewIn(counted.Alloc())
    defer ar.Free()
    img := try DecodePng(&ar, png, DefaultDecodeLimits)
    Assert(img.data.Len() == 1 && img.data[0] == 73)
    return counted.Peak()
}

test "PNG scratch does not scale with empty chunks" (sys: &System) {
    var ar := try Arena.New(sys.heap)
    defer ar.Free()
    raw: [2]u8 = [0, 73]
    z := try compress.Zlib(&ar, &raw)
    pair := [z[..1], z[1..]]
    compact := try BuildTestPng(&ar, 1, 1, 8, 0, 0, 0, 0, &pair, 0, z[..0])
    var parts := List[[]u8].New(&ar)
    for i in 0..8192 {
        try parts.Push(if i == 100 { z[..1] } else if i == 8000 { z[1..] } else { z[..0] })
    }
    fragmented := try BuildTestPng(&ar, 1, 1, 8, 0, 0, 0, 0, parts.Items(), 0, z[..0])
    baseline := try DecodePeak(sys.heap, compact)
    peak := try DecodePeak(sys.heap, fragmented)
    Assert(peak == baseline)
}

test "PNG invalid final filter leaves no retained pixel allocation" (sys: &System) {
    var ar := try Arena.New(sys.heap)
    defer ar.Free()
    raw := try ar.Slice[u8](65 * 128)
    for i in 0..raw.Len() {
        raw[i] = 0
    }
    raw[65 * 127] = 5
    z := try compress.Zlib(&ar, raw[..])
    png := try BuildTestPng(&ar, 64, 128, 8, 0, 0, 0, 0, &[z], 0, z[..0])
    counted := mem.Counting.New(sys.heap.Alloc())
    var dst := try Arena.NewIn(counted.Alloc())
    defer dst.Free()
    before := counted.Bytes()
    AssertInvalidWhy(&dst, png, DefaultDecodeLimits, Why.BadFilter)
    Assert(counted.Bytes() == before)
}
