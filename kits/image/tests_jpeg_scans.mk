// Why: every scan of a JPEG goes through all blocks of its channels, also one
// that says in a few bytes that they all stay as they are. The time then grows
// with the scans times the blocks, and no bound on size or memory ends it. A scan
// whose data are missing must not go on without them either.
//
// What: JpegParts, which writes small JPEG files by hand, and tests that
// Limits.max_block_visits ends the work before a scan and never refuses a file
// that stays within it, and that a scan never gets more bits than it has.
//
// How: one block has one code for its mean and one for its end, so a flat image
// is a few bits for each block. Scans without changes follow, in which one code
// stands for up to 32,767 blocks. The counts come from the sizes, never from a
// clock.

import std.image

// JpegParts collects the bytes of a JPEG, and the bits of a scan.
view struct JpegParts {
    out: List[u8]
    held: u32
    count: int
}

NewJpegParts(a: &Arena): OutOfMemory!JpegParts from a {
    var parts := JpegParts(out: List[u8].New(a), held: 0, count: 0)
    try parts.out.Extend(&[0xFF, 0xD8])
    return parts
}

// Segment writes a marker, the length and the body.
JpegParts.Segment(mut self, marker: u8, body: []u8): OutOfMemory!void {
    size := body.Len() + 2
    try self.out.Extend(&[0xFF, marker, Trunc[u8](size >> 8), Trunc[u8](size)])
    try self.out.Extend(body)
}

// Tables writes steps of 8 for every number, so that the first number of a block
// is its mean minus 128, codes of four bits for differences of 0 to 8 bits, a
// code of one bit for the end of a block, and one of two bits for the end of 2^14
// blocks and of as many more as the 14 bits behind it say.
JpegParts.Tables(mut self): OutOfMemory!void {
    var steps: [65]u8 = [8; 65]
    steps[0] = 0
    try self.Segment(0xDB, &steps)
    var means: [26]u8 = [0; 26]
    means[4] = 9
    for i in 0..9 {
        means[17 + i] = Trunc[u8](i)
    }
    try self.Segment(0xC4, &means)
    var ends: [19]u8 = [0; 19]
    ends[0] = 0x10
    ends[1] = 1
    ends[2] = 1
    ends[18] = 0xE0
    try self.Segment(0xC4, &ends)
}

// Frame writes the header of an image whose channels all have one sample per
// pixel.
JpegParts.Frame(mut self, marker: u8, width: int, height: int, channels: int): OutOfMemory!void {
    var body: [18]u8 = [0; 18]
    body[0] = 8
    body[1] = Trunc[u8](height >> 8)
    body[2] = Trunc[u8](height)
    body[3] = Trunc[u8](width >> 8)
    body[4] = Trunc[u8](width)
    body[5] = Trunc[u8](channels)
    for i in 0..channels {
        body[6 + i * 3] = Trunc[u8](i + 1)
        body[7 + i * 3] = 0x11
    }
    try self.Segment(marker, body[..6 + channels * 3])
}

// Scan writes the header of a scan over the first channels, from the number first
// of each block to the number end. last is its last byte, the bits that came
// before and the bits that are left.
JpegParts.Scan(mut self, channels: int, first: u8, end: u8, last: u8): OutOfMemory!void {
    var body: [12]u8 = [0; 12]
    body[0] = Trunc[u8](channels)
    for i in 0..channels {
        body[1 + i * 2] = Trunc[u8](i + 1)
    }
    body[1 + channels * 2] = first
    body[2 + channels * 2] = end
    body[3 + channels * 2] = last
    try self.Segment(0xDA, body[..4 + channels * 2])
}

// Bits writes the lowest count bits of value, and a zero behind each 0xFF.
JpegParts.Bits(mut self, value: u32, count: int): OutOfMemory!void {
    for i in 0..count {
        self.held = (self.held << 1) | ((value >> Trunc[u32](count - 1 - i)) & 1)
        self.count += 1
        if self.count == 8 {
            byte := Trunc[u8](self.held)
            try self.out.Push(byte)
            if byte == 0xFF {
                try self.out.Push(0)
            }
            self.held = 0
            self.count = 0
        }
    }
}

// Mean writes how far the mean of a block is from the one before.
JpegParts.Mean(mut self, step: int): OutOfMemory!void {
    size := if step < 0 { -step } else { step }
    var bits := 0
    for (size >> Trunc[u32](bits)) != 0 {
        bits += 1
    }
    try self.Bits(Trunc[u32](bits), 4)
    // A negative difference is written as one less, without its sign.
    stored := if step < 0 { step + (1 << Trunc[u32](bits)) - 1 } else { step }
    try self.Bits(Trunc[u32](stored), bits)
}

// EndScan fills the last byte of a scan with ones.
JpegParts.EndScan(mut self): OutOfMemory!void {
    for self.count != 0 {
        try self.Bits(1, 1)
    }
}

// Done ends the file.
JpegParts.Done(mut self): OutOfMemory![]u8 from self {
    try self.out.Extend(&[0xFF, 0xD9])
    return self.out.Items()
}

// Unchanged writes the data of a scan in which so many blocks get nothing new.
JpegParts.Unchanged(mut self, blocks: int): OutOfMemory!void {
    var left := blocks
    for left >= 1 << 14 {
        run := if left < 1 << 15 { left } else { (1 << 15) - 1 }
        try self.Bits(0b10, 2)
        try self.Bits(Trunc[u32](run - (1 << 14)), 14)
        left -= run
    }
    for _ in 0..left {
        try self.Bits(0, 1)
    }
    try self.EndScan()
}

// FlatProgressive writes a progressive grayscale image in which every pixel is
// 192, and behind the scan that says so as many that change nothing.
FlatProgressive(a: &Arena, width: int, height: int, empty: int): OutOfMemory![]u8 from a {
    var parts := try NewJpegParts(a)
    try {
        parts.Tables()
        parts.Frame(0xC2, width, height, 1)
        parts.Scan(1, 0, 0, 0x01)
    }
    blocks := ((width + 7) / 8) * ((height + 7) / 8)
    try parts.Mean(32)
    for _ in 1..blocks {
        try parts.Mean(0)
    }
    try parts.EndScan()
    for _ in 0..empty {
        try parts.Scan(1, 1, 63, 0x00)
        try parts.Unchanged(blocks)
    }
    return try Kept(a, mut parts)
}

// Kept ends the file and returns a copy that outlives the parts.
Kept(a: &Arena, parts: mut JpegParts): OutOfMemory![]u8 from a {
    file := try parts.Done()
    kept := try a.Slice[u8](file.Len())
    kept.CopyFrom(file)
    return kept[..]
}

VisitLimits(max_block_visits: int): Limits {
    var limits := DefaultLimits
    limits.max_block_visits = max_block_visits
    return limits
}

// VisitsTooMany reports whether the decoder refuses the file at this limit, and
// checks that it is refused for its work.
VisitsTooMany(sys: &System, file: []u8, max_block_visits: int): OutOfMemory!bool {
    var a := try Arena.New(sys.heap)
    defer a.Free()
    _ = DecodeJpeg(&a, file, VisitLimits(max_block_visits)) else err {
        Assert(IsErrTooLarge(err))
        return true
    }
    return false
}

test "JPEG scans that change nothing are refused at the limit and not decoded" (sys: &System) {
    // 256 by 256 blocks and 60,000 scans of 17 bytes: 1.1 MB that ask for 3.9e9 blocks.
    // To see the time that the limit saves, decode the file with
    // VisitLimits(1 << 40): in a release build, 2,000 such scans (67 KB) took
    // 1,052 ms on one busy PC, and the image without them 7.6 ms.
    file := try FlatProgressive(sys.arena, 2048, 2048, 60_000)
    Assert(file.Len() < 1_060_000)
    Assert(try VisitsTooMany(sys, file, 1 << 18))
    Assert(try VisitsTooMany(sys, file, 0))
}

test "JPEG block visits are counted exactly" (sys: &System) {
    // 3 by 2 blocks, and each of the five scans goes through all of them.
    file := try FlatProgressive(sys.arena, 17, 16, 4)
    Assert(!(try VisitsTooMany(sys, file, 30)))
    Assert(try VisitsTooMany(sys, file, 29))
    img := DecodeJpeg(sys.arena, file, VisitLimits(30)).Must()
    Assert(img.data.Len() == 17 * 16)
    for v in img.data {
        Assert(v == 192)
    }

    // 16 by 16 pixels at 4:2:0 are four blocks and one for each color.
    Assert(!(try VisitsTooMany(sys, &VecBaselineJpeg, 6)))
    Assert(try VisitsTooMany(sys, &VecBaselineJpeg, 5))
    Assert(!(try VisitsTooMany(sys, &VecBaselineJpeg, 0)))
    Assert(!(try VisitsTooMany(sys, &VecBaselineJpeg, -1)))
}

// CutScans writes a progressive grayscale image of 32 blocks with three scans.
// The data of the scan number cut end after so many bits, and a marker follows.
CutScans(a: &Arena, cut: int, bits: int): OutOfMemory![]u8 from a {
    var parts := try NewJpegParts(a)
    try parts.Tables()
    try parts.Frame(0xC2, 64, 32, 1)
    // The means, 4 bits each. Then their last bits, and then an end for each block.
    for i in 0..3 {
        if i == 2 {
            try parts.Scan(1, 1, 63, 0x00)
        } else {
            try parts.Scan(1, 0, 0, if i == 0 { 0x01 } else { 0x10 })
        }
        whole := if i == 0 { 128 } else { 32 }
        for _ in 0.. if i == cut { bits } else { whole } {
            try parts.Bits(0, 1)
        }
        try parts.EndScan()
    }
    return try Kept(a, mut parts)
}

test "a JPEG scan that ends before its blocks is refused" (sys: &System) {
    a := sys.arena
    // All bits are there: every block has the mean 128.
    img := DecodeJpeg(a, try CutScans(a, 0, 128), DefaultLimits).Must()
    Assert(img.width == 64 && img.height == 32)
    for v in img.data {
        Assert(v == 128)
    }
    // Whole bytes are missing, so that no bit of the filling can stand in.
    for cut in 0..3 {
        whole := if cut == 0 { 128 } else { 32 }
        for missing in 1..whole / 8 + 1 {
            file := try CutScans(a, cut, whole - missing * 8)
            _ = DecodeJpeg(a, file, DefaultLimits) else err {
                match err {
                    image.Invalid(why) { Assert(why == .Truncated) }
                    _ { Panic("refused for another reason") }
                }
                continue
            }
            Panic("a scan went on without data")
        }
    }
}

test "restart intervals do not give a JPEG scan more data" (sys: &System) {
    // A new interval behind every block, and not one bit of data.
    var parts := try NewJpegParts(sys.arena)
    try {
        parts.Tables()
        parts.Frame(0xC2, 64, 32, 1)
        parts.Segment(0xDD, &[0, 1])
        parts.Scan(1, 0, 0, 0x01)
    }
    for i in 0..31 {
        try parts.out.Extend(&[0xFF, 0xD0 + Trunc[u8](i % 8)])
    }
    _ = DecodeJpeg(sys.arena, try parts.Done(), DefaultLimits) else err {
        match err {
            image.Invalid(why) { Assert(why == .Truncated) }
            _ { Panic("refused for another reason") }
        }
        return
    }
    Panic("a scan went on without data")
}
