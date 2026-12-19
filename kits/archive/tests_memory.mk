// Why: a compressed entry may be much larger than all stream state.
// What: peak held bytes, release, and each single or persistent refusal.
// How: count only the Kit's allocator, keeping caller storage separate.
// Compare the same path with a small and large body, then fail each
// backing request in a complete create and decode operation.

import std.mem
import std.text

OneBody(a: &Arena, io: Io, format: Format, body: []u8, out: mut Writer): Error!void {
    var r := Reader.Of(body)
    var e := try Encoder.New(a, io, out, format, Limits.Default())
    onerr e.Abandon()
    size := if format == Format.Tar { some(body.Len()) } else { none }
    try e.Add(Entry.File("file", size), mut r)
    try e.Finish()
}

BodyPeaks(sys: &System, format: Format, body: []u8, wire: mut []u8): Error!(write: int, read: int) {
    var cap := text.Capped.New(wire)
    write := mem.Counting.New(sys.heap.Alloc())
    {
        var a := try Arena.NewIn(write.Alloc())
        defer a.Free()
        var w := cap.Writer()
        try OneBody(&a, sys.io, format, body, mut w)
    }
    Assert(cap.Dropped() == 0)
    Assert(write.Bytes() == 0 && write.Live() == 0)
    read := mem.Counting.New(sys.heap.Alloc())
    {
        var a := try Arena.NewIn(read.Alloc())
        defer a.Free()
        var r := Reader.Of(cap.Bytes())
        var d := try Decoder.New(&a, sys.io, mut r, format, Limits.Default())
        Assert((try d.Next()).IsSome())
        Assert(try d.Skip() == body.Len())
        Assert((try d.Next()).IsNone())
    }
    Assert(read.Bytes() == 0 && read.Live() == 0)
    return (write: write.Peak(), read: read.Peak())
}

test "Archive a larger body does not grow retained state or scratch" (sys: &System) {
    bytes := try sys.arena.Slice[u8](2 << 20)
    wire := try sys.arena.Slice[u8](3 << 20)
    for i in 0..bytes.Len() { bytes[i] = Trunc[u8](i * 127) }
    for format in [Format.Tar, Format.Zip] {
        small := try BodyPeaks(sys, format, bytes[..128], wire)
        large := try BodyPeaks(sys, format, bytes[..], wire)
        Assert(small.write == large.write && small.read == large.read)
        Assert(large.write < 2 << 20 && large.read < 512 << 10)
        zip := format == Format.Zip
        try sys.Print("archive zip={zip} body=128,2097152 writer={w} reader={r} held=0\n",
            (zip, w: large.write, r: large.read))
    }
}

Attempt(alloc: &Alloc, io: Io, format: Format): Error!void {
    var a := try Arena.NewIn(alloc)
    defer a.Free()
    var wire: [4096]u8 = Zero()
    var cap := text.Capped.New(mut wire)
    var w := cap.Writer()
    try WriteSample(&a, io, format, mut w)
    Assert(try Drain(&a, io, format, cap.Bytes(), Limits.Default()) == 3)
}

test "Archive release at every backing allocation refusal" (sys: &System) {
    for format in [Format.Tar, Format.Zip] {
        for persistent in [false, true] {
            var reached := false
            for n in 0..128 {
                count := mem.Counting.New(sys.heap.Alloc())
                failer := if persistent { mem.Failing.NewFrom(count.Alloc(), n) } else {
                    mem.Failing.New(count.Alloc(), n)
                }
                match Attempt(failer.Alloc(), sys.io, format) {
                    ok(_) { reached = failer.Failed() == 0 }
                    err(OutOfMemory) {
                        Assert(failer.Failed() > 0)
                        if !persistent { try Attempt(failer.Alloc(), sys.io, format) }
                    }
                    _ { Assert(false) }
                }
                Assert(count.Bytes() == 0 && count.Live() == 0)
                if reached {
                    zip := format == Format.Zip
                    try sys.Print(
                        "archive zip={zip} persistent={persistent} points={n}\n",
                        (zip, persistent, n),
                    )
                    break
                }
            }
            Assert(reached)
        }
    }
}
