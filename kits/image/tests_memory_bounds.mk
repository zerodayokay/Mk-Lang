// Why: an image decoder that honours only per-buffer limits can still be
// driven far past limits.max_bytes by a small crafted file: many GIF frames,
// many VP8L prefix-code groups, a PNG decoded under its own limits.
//
// What: tests that decode crafted GIF, VP8L, ALPH and PNG inputs in an arena
// under mem.Limit and mem.Counting, and check the decoder fails TooLarge (not
// OutOfMemory) with its peak memory within max_bytes plus bounded slack; and
// tests that VP8L prefix codes must satisfy the Kraft equality.
//
// How: builders assemble the inputs at run time (GIF frames, LSB-first VP8L
// bit streams, RIFF/ALPH wrappers, PNG through std.image.EncodePng).

import std.image
import std.mem

const MbMiB: int = 1024 * 1024

// MbSlack is what an arena on a Counting may hold beyond the bytes asked
// for: the tail of its current chunk and chunk records.
const MbSlack: int = 4 * MbMiB

// MbGif builds a GIF89a with a cw by ch canvas, a two-colour global table,
// and frames one-pixel frames of colour index 1 at (0,0). With bad_tail a
// truncated image descriptor follows the first frame.
MbGif(a: &Arena, cw: int, ch: int, frames: int, bad_tail: bool): OutOfMemory![]u8 from a {
    var b := List[u8].New(a)
    head: [13]u8 = [0x47, 0x49, 0x46, 0x38, 0x39, 0x61, 0, 0, 0, 0, 0x80, 0, 0]
    try b.Extend(&head)
    b[6] = Trunc[u8](cw & 0xFF)
    b[7] = Trunc[u8](cw >> 8)
    b[8] = Trunc[u8](ch & 0xFF)
    b[9] = Trunc[u8](ch >> 8)
    gct: [6]u8 = [0, 0, 0, 255, 0, 0]
    try b.Extend(&gct)
    // Codes clear(4), 1, eoi(5) at 3 bits, LSB first: 0x14C.
    frame: [16]u8 = [0x2C, 0, 0, 0, 0, 1, 0, 1, 0, 0x00, 0x02, 0x02, 0x4C, 0x01, 0x00, 0x00]
    for i in 0..frames {
        try b.Extend(frame[0..15])
        if i == 0 && bad_tail {
            try b.Push(0x2C)
            try b.Push(0x00)
            return b.Done()[..]
        }
    }
    try b.Push(0x3B)
    return b.Done()[..]
}

// MbPut appends the n low bits of v to bits, least significant first.
MbPut(bits: mut List[u8], v: int, n: int): OutOfMemory!void {
    for i in 0..n {
        try bits.Push(Trunc[u8]((v >> i) & 1))
    }
}

// MbPack packs bits LSB first after the bytes of head, with two zero bytes
// of padding.
MbPack(a: &Arena, head: []u8, bits: []u8): OutOfMemory![]u8 from a {
    n := head.Len() + (bits.Len() + 7) / 8 + 2
    out := try a.Slice[u8](n)
    (mut out[0..head.Len()]).CopyFrom(head)
    for i, bit in bits {
        if bit != 0 {
            k := head.Len() + i / 8
            out[k] |= Trunc[u8](1 << (i % 8))
        }
    }
    return out[..]
}

// MbSimple writes a simple prefix code with the one symbol sym.
MbSimple(bits: mut List[u8], sym: int): OutOfMemory!void {
    try MbPut(bits, 1, 1)
    try MbPut(bits, 0, 1)
    if sym < 2 {
        try MbPut(bits, 0, 1)
        try MbPut(bits, sym, 1)
    } else {
        try MbPut(bits, 1, 1)
        try MbPut(bits, sym, 8)
    }
}

// MbGroup writes one prefix-code group whose every pixel is the literal
// (green, red, blue, alpha), each tree a single symbol.
MbGroup(bits: mut List[u8], green: int, red: int, blue: int, alpha: int): OutOfMemory!void {
    try {
        MbSimple(bits, green)
        MbSimple(bits, red)
        MbSimple(bits, blue)
        MbSimple(bits, alpha)
        MbSimple(bits, 0)
    }
}

// MbVp8l builds a w by h VP8L stream with no transform and no colour cache
// whose pixels are all ARGB (255, 0, green, 0). With groups > 0 it has a meta
// prefix image (huff_bits 2) naming group groups - 1 everywhere, and groups
// prefix-code groups follow it. With header the stream starts with the
// signature and dimensions, as in a VP8L chunk; without, it is the payload
// of an ALPH chunk.
MbVp8l(a: &Arena, w: int, h: int, header: bool, groups: int, green: int): OutOfMemory![]u8 from a {
    var bits := List[u8].New(a)
    if header {
        try {
            MbPut(mut bits, w - 1, 14)
            MbPut(mut bits, h - 1, 14)
            MbPut(mut bits, 0, 1)
            MbPut(mut bits, 0, 3)
        }
    }
    try MbPut(mut bits, 0, 1) // no transform
    try MbPut(mut bits, 0, 1) // no colour cache
    if groups > 0 {
        try {
            MbPut(mut bits, 1, 1)
            MbPut(mut bits, 0, 3)
            MbPut(mut bits, 0, 1) // meta image: no colour cache
        }
        gid := groups - 1
        try MbGroup(mut bits, gid & 0xFF, gid >> 8, 0, 0)
        for _ in 0..groups {
            try MbGroup(mut bits, green, 0, 0, 255)
        }
    } else {
        try MbPut(mut bits, 0, 1)
        try MbGroup(mut bits, green, 0, 0, 255)
    }
    sig: [1]u8 = [0x2F]
    empty: [1]u8 = [0x01]
    if header { return try MbPack(a, &sig, bits.Done()[..]) }
    // An ALPH payload: flags byte 0x01 (VP8L compression, no filter).
    return try MbPack(a, &empty, bits.Done()[..])
}

MbLe32(b: mut List[u8], v: int): OutOfMemory!void {
    try {
        b.Push(Trunc[u8](v & 0xFF))
        b.Push(Trunc[u8]((v >> 8) & 0xFF))
        b.Push(Trunc[u8]((v >> 16) & 0xFF))
        b.Push(Trunc[u8]((v >> 24) & 0xFF))
    }
}

// MbWebpAlph wraps the 16 by 16 VP8 lossy vector with a VP8X header and an
// ALPH chunk whose payload is alph.
MbWebpAlph(a: &Arena, alph: []u8): OutOfMemory![]u8 from a {
    var b := List[u8].New(a)
    riff: [4]u8 = [0x52, 0x49, 0x46, 0x46]
    webp: [4]u8 = [0x57, 0x45, 0x42, 0x50]
    alph_tag: [4]u8 = [0x41, 0x4C, 0x50, 0x48]
    try {
        b.Extend(&riff)
        MbLe32(mut b, 0)
        b.Extend(&webp)
        b.Extend(VecWebpAlph[12..30])
        b.Extend(&alph_tag)
        MbLe32(mut b, alph.Len())
        b.Extend(alph)
    }
    if (alph.Len() & 1) != 0 {
        try b.Push(0)
    }
    try b.Extend(VecVp8Lossy[12..52])
    out := b.Done()
    total := out.Len() - 8
    out[4] = Trunc[u8](total & 0xFF)
    out[5] = Trunc[u8]((total >> 8) & 0xFF)
    out[6] = Trunc[u8]((total >> 16) & 0xFF)
    out[7] = Trunc[u8]((total >> 24) & 0xFF)
    return out[..]
}

// MbPng encodes a w by h Gray8 PNG of zeros.
MbPng(a: &Arena, w: int, h: int): image.Error![]u8 from a {
    px := try a.Slice[u8](w * h)
    return try image.EncodePng(
        a,
        image.Image(width: w, height: h, pixels: .Gray8, data: px[..]),
    )
}

MbLimits(max_bytes: int): Limits {
    return Limits(
        max_width: 16384,
        max_height: 16384,
        max_bytes,
        max_frames: 4096,
        max_block_visits: 0,
    )
}

test "GIF animation frames together stay within max_bytes" (sys: &System) {
    // A 512x512 canvas is 1 MiB; 400 one-pixel frames would snapshot 400 MiB.
    canvas := 512 * 512 * 4
    data := MbGif(sys.arena, 512, 512, 400, false).Must()
    lim := MbLimits(4 * MbMiB)
    var cap := mem.Limit.New(sys.heap.Alloc(), 4 * MbMiB + 2 * canvas + MbSlack)
    var cnt := mem.Counting.New(cap.Alloc())
    var ar := Arena.NewIn(cnt.Alloc()).Must()
    defer ar.Free()
    var too_large := false
    _ = DecodeGifAnimation(&ar, data, lim) else err {
        too_large = IsErrTooLarge(err)
    }
    Assert(too_large)
    Assert(cnt.Peak() <= 4 * MbMiB + 2 * canvas + MbSlack)
}

test "GIF animation frame bytes hold exactly at max_bytes" (sys: &System) {
    // 64x64 canvas: 16,384 bytes per frame.
    canvas := 64 * 64 * 4
    frames: [6]int = [1, 2, 4, 5, 5, 200]
    budgets: [6]int = [canvas, canvas, 4 * canvas, 4 * canvas, 5 * canvas - 1, 0]
    oks: [6]bool = [true, false, true, false, false, true]
    for i in 0..6 {
        n := frames[i]
        data := MbGif(sys.arena, 64, 64, n, false).Must()
        if oks[i] {
            anim := DecodeGifAnimation(sys.arena, data, MbLimits(budgets[i])).Must()
            Assert(anim.frames.Len() == n)
            last := anim.frames[n - 1].image.data
            Assert(last[0] == 255 && last[1] == 0 && last[3] == 255 && last[4] == 0)
        } else {
            var too_large := false
            _ = DecodeGifAnimation(sys.arena, data, MbLimits(budgets[i])) else err {
                too_large = IsErrTooLarge(err)
            }
            Assert(too_large)
        }
    }
}

test "DecodeGif decodes the first frame only" (sys: &System) {
    canvas := 512 * 512 * 4
    data := MbGif(sys.arena, 512, 512, 400, false).Must()
    // max_bytes fits one frame: the other 399 are never decoded.
    var cap := mem.Limit.New(sys.heap.Alloc(), canvas + 2 * canvas + MbSlack)
    var cnt := mem.Counting.New(cap.Alloc())
    var ar := Arena.NewIn(cnt.Alloc()).Must()
    defer ar.Free()
    img := DecodeGif(&ar, data, MbLimits(canvas)).Must()
    Assert(img.width == 512 && img.height == 512 && img.data.Len() == canvas)
    Assert(img.data[0] == 255 && img.data[1] == 0 && img.data[2] == 0 && img.data[3] == 255)
    Assert(img.data[4] == 0 && img.data[7] == 0)
    Assert(cnt.Peak() <= canvas + 2 * canvas + MbSlack)
    // Decode routes GIF to DecodeGif.
    Assert(Decode(&ar, data, MbLimits(canvas)).Must().width == 512)

    // What follows the first frame is not read: a truncated second frame
    // fails the animation but not the first-frame decode.
    bad := MbGif(sys.arena, 8, 8, 2, true).Must()
    Assert(DecodeGif(sys.arena, bad, DefaultLimits).Must().data[0] == 255)
    var invalid := false
    _ = DecodeGifAnimation(sys.arena, bad, DefaultLimits) else err {
        invalid = IsErrInvalid(err)
    }
    Assert(invalid)
}

test "VP8L prefix-code groups are bounded by max_bytes" (sys: &System) {
    // A 1x1 image whose meta prefix image names group 65535: 65,536 groups
    // from about 160 KiB of input.
    data := MbVp8l(sys.arena, 1, 1, true, 65536, 0).Must()
    lim := MbLimits(64 * 1024)
    var cap := mem.Limit.New(sys.heap.Alloc(), 64 * 1024 + MbSlack)
    var cnt := mem.Counting.New(cap.Alloc())
    var ar := Arena.NewIn(cnt.Alloc()).Must()
    defer ar.Free()
    var too_large := false
    _ = DecodeVp8lChunk(&ar, data, lim) else err {
        too_large = IsErrTooLarge(err)
    }
    Assert(too_large)
    Assert(cnt.Peak() <= 64 * 1024 + MbSlack)

    // The same stream through an ALPH chunk.
    alph := MbVp8l(sys.arena, 16, 16, false, 65536, 0).Must()
    file := MbWebpAlph(sys.arena, alph).Must()
    var alph_large := false
    _ = DecodeWebp(&ar, file, lim) else err {
        alph_large = IsErrTooLarge(err)
    }
    Assert(alph_large)
    Assert(cnt.Peak() <= 64 * 1024 + MbSlack)
}

test "VP8L group memory holds exactly at max_bytes" (sys: &System) {
    // The first group is not counted; each later one is.
    max_bytes := 64 * 1024
    fit := max_bytes / SizeOf[Vp8lHtreeGroup]() + 1
    Assert(fit > 2)
    one := MbVp8l(sys.arena, 1, 1, true, 1, 77).Must()
    Assert(DecodeVp8lChunk(sys.arena, one, MbLimits(4)).Must().data[1] == 77)
    var two_large := false
    two := MbVp8l(sys.arena, 1, 1, true, 2, 77).Must()
    _ = DecodeVp8lChunk(sys.arena, two, MbLimits(4)) else err {
        two_large = IsErrTooLarge(err)
    }
    Assert(two_large)
    groups: [4]int = [1, 3, fit, fit + 1]
    for g in groups {
        data := MbVp8l(sys.arena, 1, 1, true, g, 77).Must()
        if g <= fit {
            img := DecodeVp8lChunk(sys.arena, data, MbLimits(max_bytes)).Must()
            Assert(img.width == 1 && img.height == 1)
            Assert(img.data[0] == 0 && img.data[1] == 77 && img.data[2] == 0 && img.data[3] == 255)
            // Unlimited and default limits decode it too.
            Assert(DecodeVp8lChunk(sys.arena, data, MbLimits(0)).Must().data[1] == 77)
            Assert(DecodeVp8lChunk(sys.arena, data, DefaultLimits).Must().data[1] == 77)
        } else {
            var too_large := false
            _ = DecodeVp8lChunk(sys.arena, data, MbLimits(max_bytes)) else err {
                too_large = IsErrTooLarge(err)
            }
            Assert(too_large)
        }
    }
}

test "VP8L prefix codes must satisfy the Kraft equality" (sys: &System) {
    a := sys.arena
    over_a: [3]int = [1, 1, 1]
    over_b: [4]int = [1, 2, 2, 2]
    incomplete_a: [2]int = [1, 2]
    incomplete_b: [3]int = [2, 2, 2]
    incomplete_c: [3]int = [1, 15, 0]
    bad: [5][]int = [&over_a, &over_b, &incomplete_a, &incomplete_b, &incomplete_c]
    for lens in bad {
        var invalid := false
        _ = BuildVp8lTree(a, lens) else err {
            invalid = IsErrInvalid(err)
        }
        Assert(invalid)
    }
    var over_dup := false
    over_d: [5]int = [1, 1, 0, 2, 0]
    _ = BuildVp8lTree(a, &over_d) else err {
        over_dup = IsErrInvalid(err)
    }
    Assert(over_dup)

    // Complete codes build with exactly one interior node fewer than leaves.
    two: [2]int = [1, 1]
    three: [4]int = [1, 0, 2, 2]
    four: [4]int = [2, 2, 2, 2]
    var deep: [16]int = [0; 16]
    for i in 0..15 {
        deep[i] = i + 1
    }
    deep[15] = 15
    good: [4][]int = [&two, &three, &four, &deep]
    leaves: [4]int = [2, 3, 4, 16]
    for i, lens in good {
        t := BuildVp8lTree(a, lens).Must()
        Assert(!t.is_single && t.left.Len() == leaves[i] - 1 && t.right.Len() == leaves[i] - 1)
    }
    // Zero or one used symbol is a single-symbol code.
    unused: [3]int = [0, 0, 0]
    one: [3]int = [0, 7, 0]
    Assert(BuildVp8lTree(a, &unused).Must().is_single)
    single := BuildVp8lTree(a, &one).Must()
    Assert(single.is_single && single.single_sym == 1)

    // The deep code decodes symbol 15 from fifteen 1 bits and 14 from
    // fourteen 1 bits then a 0.
    deep_t := BuildVp8lTree(a, &deep).Must()
    var bits := List[u8].New(a)
    MbPut(mut bits, 0x7FFF, 15).Must()
    MbPut(mut bits, 0x3FFF, 15).Must()
    MbPut(mut bits, 0, 1).Must()
    empty: [0]u8 = []
    stream := MbPack(a, &empty, bits.Done()[..]).Must()
    var r := NewVp8lBits(stream)
    Assert(deep_t.ReadSym(mut r).Must() == 15)
    Assert(deep_t.ReadSym(mut r).Must() == 14)
    Assert(deep_t.ReadSym(mut r).Must() == 0)
}

// MbNormalCode writes a normal prefix code for a 256-symbol alphabet whose
// code-length code gives symbols 1 and 2 one bit each, then the code
// lengths lens (each 1 or 2).
MbNormalCode(a: &Arena, lens: []int): OutOfMemory![]u8 from a {
    var bits := List[u8].New(a)
    try {
        MbPut(mut bits, 0, 1) // normal code
        MbPut(mut bits, 1, 4) // five code-length codes: 17, 18, 0, 1, 2
        MbPut(mut bits, 0, 3)
        MbPut(mut bits, 0, 3)
        MbPut(mut bits, 0, 3)
        MbPut(mut bits, 1, 3)
        MbPut(mut bits, 1, 3)
        MbPut(mut bits, 1, 1) // max_symbol present
        MbPut(mut bits, 1, 3) // nb = 4
        MbPut(mut bits, lens.Len() - 2, 4)
    }
    for l in lens {
        try MbPut(mut bits, l - 1, 1)
    }
    empty: [0]u8 = []
    return try MbPack(a, &empty, bits.Done()[..])
}

test "VP8L normal prefix codes from the stream are Kraft-checked" (sys: &System) {
    a := sys.arena
    over: [3]int = [1, 1, 1]
    data := MbNormalCode(a, &over).Must()
    var r := NewVp8lBits(data)
    var invalid := false
    _ = ReadPrefixCode(a, mut r, 256) else err {
        invalid = IsErrInvalid(err)
    }
    Assert(invalid)

    short: [3]int = [1, 2, 1]
    sdata := MbNormalCode(a, &short).Must()
    var sr := NewVp8lBits(sdata)
    var s_invalid := false
    _ = ReadPrefixCode(a, mut sr, 256) else err {
        s_invalid = IsErrInvalid(err)
    }
    Assert(s_invalid)

    ok: [3]int = [1, 2, 2]
    odata := MbNormalCode(a, &ok).Must()
    var or := NewVp8lBits(odata)
    t := ReadPrefixCode(a, mut or, 256).Must()
    Assert(!t.is_single && t.left.Len() == 2)
}

test "ALPH VP8L alpha decodes under any max_bytes without overflow" (sys: &System) {
    alph := MbVp8l(sys.arena, 16, 16, false, 0, 77).Must()
    file := MbWebpAlph(sys.arena, alph).Must()
    max_int: int = 9223372036854775807
    budgets: [4]int = [0, 16 * 16 * 4, 268435456, max_int]
    for m in budgets {
        img := DecodeWebp(sys.arena, file, MbLimits(m)).Must()
        Assert(img.width == 16 && img.height == 16 && img.pixels == .Rgba8)
        Assert(img.data[3] == 77 && img.data[(16 * 16 - 1) * 4 + 3] == 77)
    }
    Assert(DecodeWebp(sys.arena, file, DefaultLimits).Must().data[3] == 77)
    var too_large := false
    _ = DecodeWebp(sys.arena, file, MbLimits(16 * 16 * 4 - 1)) else err {
        too_large = IsErrTooLarge(err)
    }
    Assert(too_large)
}

test "PNG through Decode honours the caller's limits before allocating" (sys: &System) {
    // 1024x1024 Gray8: 1 MiB of pixels, more to inflate.
    data := MbPng(sys.arena, 1024, 1024).Must()
    var cap := mem.Limit.New(sys.heap.Alloc(), 512 * 1024)
    var cnt := mem.Counting.New(cap.Alloc())
    var ar := Arena.NewIn(cnt.Alloc()).Must()
    defer ar.Free()
    var too_large := false
    _ = Decode(&ar, data, MbLimits(64 * 1024)) else err {
        too_large = IsErrTooLarge(err)
    }
    Assert(too_large)
    Assert(cnt.Peak() <= 256 * 1024)

    small := MbPng(sys.arena, 16, 8).Must()
    narrow := Limits(max_width: 8, max_height: 16384, ..zero)
    short := Limits(max_height: 4, ..zero)
    for lim in [narrow, short] {
        var dim_large := false
        _ = Decode(&ar, small, lim) else err {
            dim_large = IsErrTooLarge(err)
        }
        Assert(dim_large)
    }
    max_int: int = 9223372036854775807
    unlimited := Zero[Limits]()
    huge := Limits(max_width: max_int, max_height: max_int, max_bytes: max_int, ..zero)
    for lim in [unlimited, huge, DefaultLimits, MbLimits(16 * 8 * 4)] {
        img := Decode(&ar, small, lim).Must()
        Assert(img.width == 16 && img.height == 8 && img.pixels == .Gray8)
    }
}
