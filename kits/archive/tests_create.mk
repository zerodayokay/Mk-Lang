// Why: no seek or backpatch is available on a pipe.
// What: empty directories, compressed and stored files, stream lengths,
// checked short input and output boundaries.
// How: collect a small independent wire image in a fixed buffer.

import std.text
import std.hash

WriteSample(a: &Arena, io: Io, format: Format, w: mut Writer): Error!void {
    var enc := try Encoder.New(a, io, w, format, Limits.Default())
    onerr enc.Abandon()
    var empty := Reader.Of(b"")
    try enc.Add(Entry.Directory("src"), mut empty)
    var file := Entry.File("src/café.txt", some(4))
    file.modified = some(1700000001)
    file.permissions = some(0o640)
    var r := Reader.Of(b"data")
    try enc.Add(file, mut r)
    var other := Reader.Of(b"123456789")
    second := Entry.File("copy", some(9))
    if format == Format.Zip {
        try enc.Store(second, hash.Crc32(b"123456789"), mut other)
    } else {
        try enc.Add(second, mut other)
    }
    try enc.Finish()
}

test "Archive create tar and ZIP without a seek" (sys: &System) {
    var bytes: [4096]u8 = Zero()
    for format in [Format.Tar, Format.Zip] {
        var cap := text.Capped.New(mut bytes)
        var out := cap.Writer()
        try WriteSample(sys.arena, sys.io, format, mut out)
        Assert(cap.Dropped() == 0)
        data := cap.Bytes()
        if format == Format.Tar {
            Assert(data.Len() == 3584)
            Assert(data[156] == b'5' && data[512 + 156] == b'0')
            Assert(str.From(data[1024..1028]).Must() == "data")
            Assert(AllZero(data[data.Len() - 1024..]))
        } else {
            Assert(Word(data, 0) == Local && Short(data, 26) == 4)
            Assert(Word(data, 34) == Local && Short(data, 42) == 8)
            Assert(Word(data, data.Len() - 22) == EndZip)
            Assert(Short(data, data.Len() - 12) == 3)
        }
    }
}
