// Why: a GIF frame's rectangle may be far larger than its canvas, and its
// rows may arrive interlaced; the decoder must place every row where the
// format says while its scratch stays row-sized, not frame-sized.
//
// What: tests that decode crafted GIFs (clipped, interlaced, short and
// overlong LZW data, disposal 2 and 3) against a plain reference
// compositor, and that frames up to 16384x16384 on a 1x1 canvas decode
// under a mem.Limit far below one frame's index buffer.
//
// How: GrLzw writes 3-bit LZW codes with a clear code before every two
// literals, GrGif wraps frames in a GIF89a, and GrExpect composites the
// same indices with the interlace order computed per pass in closed form.

import std.mem

// GrFrame is one image descriptor: its rectangle, interlace flag, disposal
// method (0 writes no graphic control extension) and its indices in
// stream order, each 0..3.
view struct GrFrame {
    left: int
    top: int
    iw: int
    ih: int
    interlaced: bool
    disposal: int
    src: []u8
}

// GrLzw writes LZW data with minimum code size 2 whose output is src: a
// clear code before every two literals keeps the codes 3 bits wide.
GrLzw(a: &Arena, src: []u8): OutOfMemory![]u8 from a {
    var bits := List[u8].New(a)
    for i, v in src {
        if i % 2 == 0 {
            try MbPut(mut bits, 4, 3)
        }
        try MbPut(mut bits, Cast[int](v), 3)
    }
    try MbPut(mut bits, 5, 3)
    empty: [0]u8 = []
    return try MbPack(a, &empty, bits.Done()[..])
}

GrLe16(b: mut List[u8], v: int): OutOfMemory!void {
    try b.Push(Trunc[u8](v & 0xFF))
    try b.Push(Trunc[u8]((v >> 8) & 0xFF))
}

// GrPalette is the four-colour global table GrGif writes.
const GrPalette: [12]u8 = [1, 2, 3, 255, 0, 0, 0, 255, 0, 0, 0, 255]

// GrGif builds a GIF89a with a cw by ch canvas, the GrPalette global table
// and frames.
GrGif(a: &Arena, cw: int, ch: int, frames: []GrFrame): OutOfMemory![]u8 from a {
    var b := List[u8].New(a)
    sig: [6]u8 = [0x47, 0x49, 0x46, 0x38, 0x39, 0x61]
    try {
        b.Extend(&sig)
        GrLe16(mut b, cw)
        GrLe16(mut b, ch)
        b.Push(0x81)
        b.Push(0)
        b.Push(0)
        b.Extend(&GrPalette)
    }
    for fi in 0..frames.Len() {
        f := &frames[fi]
        if f.disposal > 0 {
            gce: [8]u8 = [0x21, 0xF9, 0x04, 0, 0, 0, 0, 0]
            try b.Extend(&gce)
            b[b.Len() - 5] = Trunc[u8](f.disposal << 2)
        }
        try {
            b.Push(0x2C)
            GrLe16(mut b, f.left)
            GrLe16(mut b, f.top)
            GrLe16(mut b, f.iw)
            GrLe16(mut b, f.ih)
            b.Push(if f.interlaced { 0x40 } else { 0 })
            b.Push(2)
        }
        lzw := try GrLzw(a, f.src)
        var at := 0
        for at < lzw.Len() {
            n := if lzw.Len() - at > 255 { 255 } else { lzw.Len() - at }
            try b.Push(Trunc[u8](n))
            try b.Extend(lzw[at..at + n])
            at += n
        }
        try b.Push(0)
    }
    try b.Push(0x3B)
    return b.Done()[..]
}

// GrDestRow is the canvas row, relative to the frame, of the frame's r-th
// row in stream order.
GrDestRow(r: int, ih: int, interlaced: bool): int {
    if !interlaced { return r }
    starts: [4]int = [0, 4, 2, 1]
    steps: [4]int = [8, 8, 4, 2]
    var k := r
    for p in 0..4 {
        n := if starts[p] < ih { (ih - 1 - starts[p]) / steps[p] + 1 } else { 0 }
        if k < n { return starts[p] + k * steps[p] }
        k -= n
    }
    return -1
}

GrSet(canvas: mut []u8, cw: int, ch: int, x: int, y: int, px: []u8) {
    if x < cw && y < ch {
        o := (y * cw + x) * 4
        canvas[o] = px[0]
        canvas[o + 1] = px[1]
        canvas[o + 2] = px[2]
        canvas[o + 3] = px[3]
    }
}

// GrExpect composites frames the plain way and returns each frame's canvas,
// concatenated. Indices past the end of src are 0; indices past iw*ih are
// ignored.
GrExpect(a: &Arena, cw: int, ch: int, frames: []GrFrame): OutOfMemory![]u8 from a {
    size := cw * ch * 4
    out := try a.Slice[u8](size * frames.Len())
    canvas := try a.Slice[u8](size)
    prev := try a.Slice[u8](size)
    zero: [4]u8 = [0, 0, 0, 0]
    for i in 0..frames.Len() {
        f := &frames[i]
        if f.disposal == 3 {
            prev.CopyFrom(canvas[..])
        }
        for r in 0..f.ih {
            dy := GrDestRow(r, f.ih, f.interlaced)
            Assert(dy >= 0 && dy < f.ih)
            for x in 0..f.iw {
                k := r * f.iw + x
                idx := if k < f.src.Len() { Cast[int](f.src[k]) } else { 0 }
                px: [4]u8 = [
                    GrPalette[idx * 3],
                    GrPalette[idx * 3 + 1],
                    GrPalette[idx * 3 + 2],
                    255,
                ]
                GrSet(canvas, cw, ch, f.left + x, f.top + dy, &px)
            }
        }
        (mut out[i * size..(i + 1) * size]).CopyFrom(canvas[..])
        if f.disposal == 2 || f.disposal == 3 {
            for y in f.top..f.top + f.ih {
                for x in f.left..f.left + f.iw {
                    if f.disposal == 2 {
                        GrSet(canvas, cw, ch, x, y, &zero)
                    } else if x < cw && y < ch {
                        o := (y * cw + x) * 4
                        GrSet(canvas, cw, ch, x, y, prev[o..o + 4])
                    }
                }
            }
        }
    }
    return out[..]
}

// GrSrc is n indices of a pattern with no short period.
GrSrc(a: &Arena, n: int, salt: int): OutOfMemory![]u8 from a {
    out := try a.Slice[u8](n)
    for i in 0..n {
        out[i] = Trunc[u8]((i * 5 + i / 3 + i / 7 + salt) % 4)
    }
    return out[..]
}

GrCheck(a: &Arena, cw: int, ch: int, frames: []GrFrame) {
    data := GrGif(a, cw, ch, frames).Must()
    want := GrExpect(a, cw, ch, frames).Must()
    anim := DecodeGifAnimation(a, data, DefaultLimits).Must()
    Assert(anim.width == cw && anim.height == ch && anim.frames.Len() == frames.Len())
    size := cw * ch * 4
    var reader := FrameReader.New(a, data, DefaultLimits).Must()
    for i in 0..anim.frames.Len() {
        borrowed := reader.Next().Must().Must()
        fr := &anim.frames[i]
        Assert(fr.image.width == cw && fr.image.height == ch && fr.image.data.Len() == size)
        for j in 0..size {
            Assert(fr.image.data[j] == want[i * size + j])
            Assert(borrowed.image.data[j] == want[i * size + j])
        }
    }
    Assert(reader.Next().Must().IsNone())
    last := reader.Current().Must()
    for j in 0..size {
        Assert(last.image.data[j] == want[(frames.Len() - 1) * size + j])
    }
    first := DecodeGif(a, data, DefaultLimits).Must()
    for j in 0..size {
        Assert(first.data[j] == want[j])
    }
}

test "GIF frame rows land at their interlaced destinations" (sys: &System) {
    a := sys.arena
    for interlaced in [false, true] {
        // Every frame height through two full interlace periods.
        for ih in 1..18 {
            f: [1]GrFrame = [GrFrame(
                left: 0, top: 0, iw: 3, ih, interlaced, disposal: 0,
                src: GrSrc(a, 3 * ih, ih).Must(),
            )]
            GrCheck(a, 3, ih, &f)
        }
        // Frames clipped right, below, and both; a frame wholly off the canvas.
        rects: [5][4]int = [[0, 0, 7, 4], [0, 0, 2, 13], [3, 2, 6, 11], [4, 1, 9, 9], [5, 9, 3, 3]]
        for i, rc in rects {
            f: [1]GrFrame = [GrFrame(
                left: rc[0], top: rc[1], iw: rc[2], ih: rc[3], interlaced, disposal: 0,
                src: GrSrc(a, rc[2] * rc[3], i).Must(),
            )]
            GrCheck(a, 5, 9, &f)
        }
    }
}

test "GIF frames with short or overlong LZW data fill and stop by rows" (sys: &System) {
    a := sys.arena
    // 4x10 frames whose data ends inside a row, at a row's end, after one
    // pixel, or runs past the frame.
    lens: [6]int = [1, 7, 8, 20, 39, 45]
    for interlaced in [false, true] {
        for n in lens {
            f: [1]GrFrame = [GrFrame(
                left: 1, top: 0, iw: 4, ih: 10, interlaced, disposal: 0,
                src: GrSrc(a, n, n).Must(),
            )]
            GrCheck(a, 4, 9, &f)
        }
    }
}

test "GIF frames composite in order with disposal 2 and 3" (sys: &System) {
    a := sys.arena
    for interlaced in [false, true] {
        f: [5]GrFrame = [
            GrFrame(
                left: 0,
                top: 0,
                iw: 6,
                ih: 6,
                interlaced: false,
                disposal: 1,
                src: GrSrc(a, 36, 1).Must(),
            ),
            GrFrame(
                left: 2,
                top: 1,
                iw: 9,
                ih: 9,
                interlaced,
                disposal: 2,
                src: GrSrc(a, 81, 2).Must(),
            ),
            GrFrame(
                left: 1,
                top: 3,
                iw: 3,
                ih: 10,
                interlaced,
                disposal: 3,
                src: GrSrc(a, 25, 3).Must(),
            ),
            GrFrame(
                left: 4,
                top: 4,
                iw: 5,
                ih: 5,
                interlaced,
                disposal: 3,
                src: GrSrc(a, 25, 0).Must(),
            ),
            GrFrame(
                left: 0,
                top: 2,
                iw: 6,
                ih: 2,
                interlaced,
                disposal: 0,
                src: GrSrc(a, 12, 1).Must(),
            ),
        ]
        GrCheck(a, 6, 6, &f)
    }
}

// GrBig is a frame of disposal 2 with the size, interlace flag and offset in rc.
GrBig(rc: [5]int, src: []u8): GrFrame {
    return GrFrame(
        left: rc[3],
        top: rc[4],
        iw: rc[0],
        ih: rc[1],
        interlaced: rc[2] == 1,
        disposal: 2,
        src,
    )
}

test "GIF frame rects far larger than the canvas need only row-sized scratch" (sys: &System) {
    // Every case decodes three frames onto a 1x1 canvas; one frame's index
    // buffer alone would be 4 to 256 MiB.
    one: [1]u8 = [1]
    rects: [6][5]int = [
        [16384, 16384, 1, 0, 0],
        [16384, 16384, 0, 0, 0],
        [4096, 4096, 1, 0, 0],
        [16384, 1024, 1, 0, 0],
        [1024, 16384, 0, 0, 0],
        [4096, 4096, 1, 1, 1],
    ]
    budget := 64 * 1024 + MbSlack
    for rc in rects {
        frames: [3]GrFrame = [GrBig(rc, &one), GrBig(rc, &one), GrBig(rc, &one)]
        data := GrGif(sys.arena, 1, 1, &frames).Must()
        var cap := mem.Limit.New(sys.heap.Alloc(), budget)
        var cnt := mem.Counting.New(cap.Alloc())
        var ar := Arena.NewIn(cnt.Alloc()).Must()
        defer ar.Free()
        anim := DecodeGifAnimation(&ar, data, DefaultLimits).Must()
        Assert(anim.frames.Len() == 3)
        on := rc[3] == 0 && rc[4] == 0
        for k in 0..3 {
            fr := &anim.frames[k]
            px := fr.image.data
            Assert(px.Len() == 4)
            if on {
                Assert(px[0] == 255 && px[1] == 0 && px[2] == 0 && px[3] == 255)
            } else {
                Assert(px[0] == 0 && px[1] == 0 && px[2] == 0 && px[3] == 0)
            }
        }
        img := DecodeGif(&ar, data, DefaultLimits).Must()
        Assert(img.data[3] == (if on { 255 } else { 0 }))
        Assert(cnt.Peak() <= budget)
    }
}
