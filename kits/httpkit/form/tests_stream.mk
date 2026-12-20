// Why: a boundary has meaning only at the beginning of a line.
// What: binary bodies, all truncation points and ordered repeated parts.
// How: compare a complete wire image with every useful input partition.

import std.text

const Parts: []Part = [
    Part(header: Header(name: "title;v", filename: none, content_type: none), data: b"hello"),
    Part(header: Header(name: "item", filename: some(""), content_type: none), data: b""),
    Part(header: Header(name: "item", filename: some("one.bin"),
        content_type: some("application/octet-stream")), data: b"\x00\xff\r\n--frienDa\r\n--fren\r\r"),
]

view struct Pieces {
    bytes: []u8
    size: int
    start: int
    stop: int
}

ReadPiece(s: mut Pieces, io: Io, dst: mut []u8): ReadError!int {
    if s.start == s.stop { fail ReadError }
    if s.start == s.bytes.Len() { return 0 }
    end := if s.stop < s.bytes.Len() { s.stop } else { s.bytes.Len() }
    left := end - s.start
    cap := if left < s.size { left } else { s.size }
    n := if cap < dst.Len() { cap } else { dst.Len() }
    (mut dst[..n]).CopyFrom(s.bytes[s.start..s.start + n])
    s.start += n
    return n
}

const PiecesIn = text.Source[Pieces].New(ReadPiece)

Verify(a: &Arena, io: Io, src: mut Reader, limits: Limits): InputError|WriteError|OutOfMemory!void {
    var d := try Decoder.New(a, io, src, "friend", limits)
    for i, part in Parts {
        h := (try d.Next()).Must()
        Assert(h.name == part.header.name)
        if i == 0 {
            Assert(h.filename.IsNone() && h.content_type.IsNone())
        } else if i == 1 {
            Assert(h.filename.Must() == "" && h.content_type.IsNone())
        } else {
            Assert(h.filename.Must() == "one.bin" && h.content_type.Must() == "application/octet-stream")
        }
        match d.Next() {
            err(Invalid(problem)) { Assert(problem == Problem.State) }
            _ { Assert(false) }
        }
        var bytes: [80]u8 = Zero()
        var cap := text.Capped.New(mut bytes)
        var w := cap.Writer()
        Assert(try d.Copy(mut w) == part.data.Len())
        Assert(cap.Dropped() == 0 && cap.Bytes().Len() == part.data.Len())
        for j, c in part.data { Assert(cap.Bytes()[j] == c) }
    }
    Assert((try d.Next()).IsNone() && (try d.Next()).IsNone())
}

Sample(io: Io, dst: mut []u8): int {
    var cap := text.Capped.New(dst)
    var w := cap.Writer()
    n := Write(io, mut w, "friend", Parts, Limits.Default()).Must()
    Assert(cap.Dropped() == 0 && n == cap.Bytes().Len())
    return n
}

Drain(a: &Arena, io: Io, input: []u8, limits: Limits): InputError|WriteError|OutOfMemory!int {
    var src := Reader.Of(input)
    var d := try Decoder.New(a, io, mut src, "friend", limits)
    var n := 0
    for (try d.Next()).IsSome() { n += try d.Skip() }
    return n
}

test "HTTP Kit multipart handles split delimiters, binary data and EOF" (sys: &System) {
    var wire: [1024]u8 = Zero()
    n := Sample(sys.io, mut wire)
    var tmp := try sys.arena.Sub()
    defer tmp.Free()
    limits := Limits.Default()
    for size in 1..n + 1 {
        tmp.Reset()
        var s := Pieces(bytes: wire[..n], size, start: 0, stop: n + 1)
        var b: [1]u8 = Zero()
        var r := (&PiecesIn).Reader(sys.io, mut s, mut b[..0])
        try Verify(&tmp, sys.io, mut r, limits)
    }
    for length in 0..n + 2 {
        tmp.Reset()
        match Drain(&tmp, sys.io, wire[..length], limits) {
            ok(total) {
                Assert(length == n || length == n - 2)
                Assert(total == Parts[0].data.Len() + Parts[2].data.Len())
            }
            err(Invalid) { Assert(length != n && length != n - 2) }
            _ { Assert(false) }
        }
    }
    Assert(try Drain(&tmp, sys.io, b"--friend--", limits) == 0)
}

test "HTTP Kit multipart boundary syntax and invalid metadata" (sys: &System) {
    Assert(try Boundary("multipart/form-data; boundary=friend") == "friend")
    Assert(try Boundary("MULTIPART/form-data; charset=utf-8; Boundary=\"a ?+b\"") == "a ?+b")
    for raw in ["text/plain; boundary=abc", "multipart/form-data", "multipart/form-data; boundary=",
        "multipart/form-data; boundary=one; boundary=two", "multipart/form-data; boundary=abc?",
        "multipart/form-data; boundary=\"\"", "multipart/form-data; boundary=\"a \"",
        "multipart/form-data; boundary=\"a\r\nb\"",
        "multipart/form-data; boundary=01234567890123456789012345678901234567890123456789012345678901234567890"] {
        _ = Boundary(raw) else continue
        Assert(false)
    }
    for raw in ["name=a; name=b", "name=", "name=\"\"", "name=a; filename=x; filename=y",
        "name=x; filename*=ignored", "name=a\r\nContent-Length: 1",
        "name=a\r\nContent-Disposition: form-data; name=b", "name=x; filename=\"bad\\name\"",
        "name=a\r\nContent-Transfer-Encoding: base64", "name=x\r\n folded: line"] {
        s := try sys.arena.Fmt(
            "--friend\r\nContent-Disposition: form-data; {raw}\r\n\r\nx\r\n--friend--",
            (raw),
        )
        match Drain(sys.arena, sys.io, s.AsBytes(), Limits.Default()) {
            err(Invalid(problem)) { Assert(problem == Problem.Header) }
            _ { Assert(false) }
        }
    }
}
