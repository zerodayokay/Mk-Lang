// Why: predicting a displayed pixel depends on all earlier disposals.
// What: a small reference display plus a separate altered bitstream.
// How: build one through eight GIF rectangles from the input, then edit
// real files under a backing byte limit. Every call checks a valid display.

import std.image
import std.mem
import std.testing

CheckHistory(a: &Arena, input: []u8) {
    count := if input.Len() == 0 { 1 } else if input.Len() > 8 { 8 } else { input.Len() }
    var wire := List[u8].New(a)
    wire.Extend(b"GIF89a\x04\x00\x04\x00\x80\x00\x00\x00\x00\x00\xFF\x00\x00").Must()
    var canvas: [16]u8 = Zero()
    var displays: [8][16]u8 = Zero()
    for i in 0..count {
        code := if input.Len() == 0 { 0 } else { int(input[i]) }
        at := code & 15
        disposal := (code >> 4) & 3
        red := (code >> 6) & 1
        skip := code >> 7
        gce: [8]u8 = [
            0x21,
            0xF9,
            4,
            Trunc[u8](4 * disposal + skip),
            Trunc[u8](i),
            0,
            Trunc[u8](red),
            0,
        ]
        wire.Extend(&gce).Must()
        wire.Push(0x2C).Must()
        GrLe16(mut wire, at % 4).Must()
        GrLe16(mut wire, at / 4).Must()
        wire.Extend(b"\x01\x00\x01\x00\x00\x02\x02").Must()
        wire.Push(Trunc[u8](0x44 + 8 * red)).Must()
        wire.Extend(b"\x01\x00").Must()

        before := canvas[at]
        if skip == 0 { canvas[at] = Trunc[u8](1 + red) }
        displays[i] = canvas
        if disposal == 2 { canvas[at] = 0 }
        if disposal == 3 { canvas[at] = before }
    }
    wire.Push(0x3B).Must()
    data := wire.Done()
    var r := FrameReader.New(a, data[..], MbLimits(64)).Must()
    for i in 0..count {
        f := r.Next().Must().Must()
        Assert(f.delay_ms == 10 * i && f.image.data.Len() == 64)
        for j in 0..16 {
            sample := displays[i][j]
            rgba := f.image.data[j * 4..j * 4 + 4]
            Assert(rgba[0] == (if sample == 2 { 255 } else { 0 }))
            Assert(rgba[1] == 0 && rgba[2] == 0)
            Assert(rgba[3] == (if sample == 0 { 0 } else { 255 }))
        }
    }
    Assert(r.Next().Must().IsNone())
}

Alter(a: &Arena, src: []u8, edits: []u8): []u8 from a {
    out := a.Slice[u8](src.Len()).Must()
    out.CopyFrom(src)
    var at := 0
    for i, v in edits {
        if i >= 64 { break }
        if i % 2 == 0 {
            at = (at + int(v)) % src.Len()
        } else {
            out[at] ^= v
        }
    }
    return out[..]
}

TryFrames(a: &Arena, data: []u8): image.Error!void {
    limits := Limits(
        max_width: 64,
        max_height: 64,
        max_frames: 12,
        max_bytes: 16384,
        max_block_visits: 0,
    )
    if MatchesMagic(data, "RIFF") {
        // Also exercise a still VP8 or VP8L payload or the first subframe.
        pic := try DecodeWebp(a, data, limits)
        Assert(pic.data.Len() <= limits.max_bytes)
    }
    var r := try FrameReader.New(a, data, limits)
    var seen := 0
    for f := (try r.Next()) {
        Assert(f.image.data.Len() == f.image.width * f.image.height * 4)
        Assert(f.image.pixels == image.Pixels.Rgba8 && f.image.data.Len() <= limits.max_bytes)
        seen += 1
        Assert(seen <= limits.max_frames)
    }
    Assert(seen > 0 && (try r.Next()).IsNone())
}

FrameInputs(sys: &System, input: []u8) {
    CheckHistory(sys.arena, input)
    pick := if input.Len() == 0 { 0 } else { int(input[0] % 6) }
    src := if pick == 0 { Alter(sys.arena, &WebpSequence, input) } else if pick == 1 {
        Alter(sys.arena, &SampleBoundary, input)
    } else if pick == 2 {
        Alter(sys.arena, &VecAnimGif, input)
    } else if pick == 3 {
        Alter(sys.arena, &RepeatedRows, input)
    } else if pick == 4 {
        Alter(sys.arena, &MixedWebp, input)
    } else {
        Alter(sys.arena, &VecWebpAlph, input)
    }
    limit := mem.Limit.New(sys.heap.Alloc(), MbMiB)
    {
        var scratch := Arena.NewIn(limit.Alloc()).Must()
        defer scratch.Free()
        TryFrames(&scratch, src) else {}
    }
    Assert(limit.Bytes() == 0)
}

test "fuzz_frames" (sys: &System) {
    testing.FuzzSys(sys, FrameInputs)
}
