// Why: the reader must keep only its displays and one frame of scratch.
// What: an enforced memory cap and failure at each backing allocation.
// How: extend equal displays without growing the canvas and count live bytes
// outside the input arena. Repeat each refusal with a persistent failure.

import std.image
import std.mem
import std.testing

// Repeat just the offset first frame. The input belongs to the caller.
RepeatWebp(a: &Arena, n: int): OutOfMemory![]u8 from a {
    var b := List[u8].New(a)
    try b.Extend(WebpSequence[..4])
    try MbLe32(mut b, 36 + n * 50)
    try b.Extend(WebpSequence[8..44])
    for _ in 0..n {
        try b.Extend(WebpSequence[44..94])
    }
    return b.Done()[..]
}

ReadDisplays(alloc: &Alloc, src: []u8, expected: int): image.Error!void {
    var arena := try Arena.NewIn(alloc)
    defer arena.Free()
    var r := try FrameReader.New(&arena, src, DefaultLimits)
    var n := 0
    for display := (try r.Next()) {
        Assert(display.image.data.Len() == display.image.width * display.image.height * 4)
        n += 1
    }
    Assert(n == expected && r.Current().IsSome())
}

test "Frames budget peak stays flat across 4096 displays" (sys: &System) {
    for gif in [true, false] {
        var baseline := 0
        for n in [2, 4096] {
            data := if gif { try MbGif(
                sys.arena,
                256,
                256,
                n,
                false,
            ) } else { try RepeatWebp(sys.arena, n) }
            limit := mem.Limit.New(sys.heap.Alloc(), 2 * MbMiB)
            count := mem.Counting.New(limit.Alloc())
            try ReadDisplays(count.Alloc(), data, n)
            Assert(count.Bytes() == 0 && count.Live() == 0 && limit.Bytes() == 0)
            if n == 2 {
                baseline = count.Peak()
            }
            Assert(count.Peak() == baseline && baseline > 0)
            try sys.Print(
                "frames gif={gif} count={n} peak={peak} live=0\n",
                (gif, n, peak: count.Peak()),
            )
        }
    }
}

test "Frames budget releases each failed decode before retry" (sys: &System) {
    webp := WebpSequence
    mixed := MixedWebp
    for group in ["gif", "lossless", "mixed"] {
        data := if group == "gif" { try MbGif(
            sys.arena,
            256,
            256,
            6,
            false,
        ) } else if group == "mixed" {
            mixed[..]
        } else {
            webp[..]
        }
        count := if group == "mixed" { 4 } else { 6 }
        measure := mem.Counting.New(sys.heap.Alloc())
        try ReadDisplays(measure.Alloc(), data, count)
        Assert(measure.Live() == 0 && measure.Bytes() == 0)
        // A byte short of the measured peak must fail cleanly, including
        // when the rejected allocation belongs to a nested codec.
        limit := mem.Limit.New(sys.heap.Alloc(), measure.Peak() - 1)
        match ReadDisplays(limit.Alloc(), data, count) {
            err(OutOfMemory) { Assert(limit.Bytes() == 0) }
            _ { Assert(false) }
        }
        for persistent in [false, true] {
            result := try testing.CheckAllocations(sys.heap.Alloc(), 0, 96, persistent, fn(
                f: &mem.Failing, at: int,
            ) {
                match ReadDisplays(f.Alloc(), data, count) {
                    ok(_) {}
                    err(OutOfMemory) {
                        Assert(f.Failed() > 0)
                        if !persistent { ReadDisplays(f.Alloc(), data, count).Must() }
                    }
                    _ { Assert(false) }
                }
            })
            Assert(result.points >= 7)
            try sys.Print("frames format={group} persistent={persistent} points={result.points} peak={result.peak}\n",
                (group, persistent, result))
        }
    }
}
