// Why: a read can split any ZIP or tar field or span several records.
// What: body state, CRCs, final metadata, offsets and short reads.
// How: feed known images in small pieces, then cut each byte in turn.

import std.text

view struct Pieces {
    bytes: []u8
    pos: int
    size: int
}

Piece(s: mut Pieces, io: Io, dst: mut []u8): ReadError!int {
    n := if s.size < dst.Len() { s.size } else { dst.Len() }
    take := if s.bytes.Len() - s.pos < n { s.bytes.Len() - s.pos } else { n }
    (mut dst[..take]).CopyFrom(s.bytes[s.pos..s.pos + take])
    s.pos += take
    return take
}

const PieceSource = text.Source[Pieces].New(Piece)

ReadSample(a: &Arena, io: Io, format: Format, src: mut Reader): Error!void {
    var d := try Decoder.New(a, io, src, format, Limits.Default())
    match d.At(0) {
        err(Invalid(problem)) { Assert(problem == Problem.State) }
        ok(_) { Assert(false) }
    }
    dir := (try d.Next()).Must()
    Assert(dir.name == "src" && dir.kind == Kind.Directory && dir.size.Must() == 0)
    match d.Next() {
        err(Invalid(problem)) { Assert(problem == Problem.State) }
        _ { Assert(false) }
    }
    Assert(try d.Skip() == 0)
    first := (try d.Next()).Must()
    Assert(first.name == "src/café.txt" && first.kind == Kind.File)
    Assert(first.size.IsNone() == (format == Format.Zip))
    Assert(first.modified.Must() == 1700000001)
    var bytes: [20]u8 = Zero()
    var cap := text.Capped.New(mut bytes)
    {
        var w := cap.Writer()
        Assert(try d.Copy(mut w) == 4)
    }
    Assert(str.From(cap.Bytes()).Must() == "data")
    second := (try d.Next()).Must()
    Assert(second.name == "copy" && second.size.Must() == 9)
    Assert(try d.Skip() == 9)
    Assert((try d.Next()).IsNone())
    Assert((try d.Next()).IsNone())
    Assert((try d.At(-1)).IsNone() && (try d.At(3)).IsNone())
    verified := (try d.At(1)).Must()
    Assert(verified.name == "src/café.txt" && verified.permissions.Must() == 0o640)
    Assert(verified.size.Must() == 4)
}

test "Archive fragmented bodies and final metadata" (sys: &System) {
    var storage: [4096]u8 = Zero()
    for format in [Format.Tar, Format.Zip] {
        var cap := text.Capped.New(mut storage)
        var w := cap.Writer()
        try WriteSample(sys.arena, sys.io, format, mut w)
        for size in [1, 2, 3, 5, 11, 16, 29, 128, 511, 512, 1024, 8192] {
            var tmp := try sys.arena.Sub()
            defer tmp.Free()
            var s := Pieces(bytes: cap.Bytes(), pos: 0, size)
            var b: [1]u8 = [0]
            var r := (&PieceSource).Reader(sys.io, mut s, mut b[..0])
            try ReadSample(&tmp, sys.io, format, mut r)
            Assert(s.pos == cap.Bytes().Len())
        }
    }
}

Drain(a: &Arena, io: Io, format: Format, bytes: []u8, limits: Limits): Error!int {
    var r := Reader.Of(bytes)
    var d := try Decoder.New(a, io, mut r, format, limits)
    var count := 0
    for (try d.Next()).IsSome() {
        _ = try d.Skip()
        count += 1
    }
    return count
}

test "Archive every truncated prefix and an extra nonzero byte" (sys: &System) {
    var storage: [4096]u8 = Zero()
    for format in [Format.Tar, Format.Zip] {
        var cap := text.Capped.New(mut storage)
        {
            var w := cap.Writer()
            try WriteSample(sys.arena, sys.io, format, mut w)
        }
        var tmp := try sys.arena.Sub()
        defer tmp.Free()
        for cut in 0..cap.Bytes().Len() {
            tmp.Reset()
            match Drain(&tmp, sys.io, format, cap.Bytes()[..cut], Limits.Default()) {
                err(Invalid(problem)) { Assert(problem != Problem.State) }
                _ { Assert(false) }
            }
        }
        var w := cap.Writer()
        try w.Bytes(b"x")
        match Drain(&tmp, sys.io, format, cap.Bytes(), Limits.Default()) {
            err(Invalid(problem)) { Assert(problem != Problem.State) }
            _ { Assert(false) }
        }
    }
}
