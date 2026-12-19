// Why: a caller may supply just one byte of a delimiter at a time.
// What: agreement on admission, metadata and body contents across splits.
// How: hash each accepted part from two independent readers. Separately
// wrap arbitrary bytes in a valid field and compare the payload exactly.

import std.hash
import std.mem
import std.testing
import std.text

Fingerprint(a: &Arena, io: Io, r: mut Reader): InputError|WriteError|OutOfMemory!u32 {
    cap := Limits(parts: 8, headers: 2048, part: 8192, total: 16384, wire: 32768)
    var d := try Decoder.New(a, io, r, "friend", cap)
    var check := hash.Crc32State.New()
    var count := 0
    var total := 0
    var body: [8192]u8 = Zero()
    for h := try d.Next() {
        check.Bytes(h.name.AsBytes())
        check.Bytes(b"\x00")
        if file := h.filename { check.Bytes(file.AsBytes()) }
        check.Bytes(b"\x00")
        if kind := h.content_type { check.Bytes(kind.AsBytes()) }
        var sink := text.Capped.New(mut body)
        var w := sink.Writer()
        n := try d.Copy(mut w)
        Assert(n == sink.Bytes().Len() && sink.Dropped() == 0)
        check.Bytes(sink.Bytes())
        total += n
        count += 1
        Assert(count <= cap.parts && total <= cap.total)
    }
    return check.Sum()
}

Verdict(a: &Arena, io: Io, r: mut Reader): i64 {
    sum := Fingerprint(a, io, r) else e {
        match e {
            Invalid(problem) { Assert(problem != Problem.State) }
            _ { Assert(false) }
        }
        return -1
    }
    return i64(sum)
}

Exercise(sys: &System, data: []u8) {
    n := if data.Len() > 32768 { 32768 } else { data.Len() }
    source := data[..n]
    var whole := Reader.Of(source)
    expected := Verdict(sys.arena, sys.io, mut whole)
    var state := Pieces(bytes: source, size: 1 + n % 43, start: 0, stop: n + 1)
    var buf: [3]u8 = Zero()
    var split := (&PiecesIn).Reader(sys.io, mut state, mut buf)
    Assert(Verdict(sys.arena, sys.io, mut split) == expected)

    // Only a line beginning with this delimiter can prevent encoding.
    parts := [Part(header: Parts[0].header, data: source)]
    var wire: [33024]u8 = Zero()
    var dest := text.Capped.New(mut wire)
    var w := dest.Writer()
    _ = Write(sys.io, mut w, "test-boundary", parts[..], Limits.Default()) else e {
        match e {
            Invalid(problem) { Assert(problem == Problem.Boundary && dest.Bytes().Len() == 0) }
            _ { Assert(false) }
        }
        return
    }
    Assert(dest.Dropped() == 0)
    var r := Reader.Of(dest.Bytes())
    var d := Decoder.New(sys.arena, sys.io, mut r, "test-boundary", Limits.Default()).Must()
    Assert(d.Next().Must().Must().name == "title;v")
    var bytes: [32768]u8 = Zero()
    var result := text.Capped.New(mut bytes)
    var out := result.Writer()
    Assert(d.Copy(mut out).Must() == n)
    Assert(d.Next().Must().IsNone())
    Assert(result.Dropped() == 0 && result.Bytes().Len() == n)
    for i, b in source { Assert(result.Bytes()[i] == b) }
}

test "fuzz_form_stream" (sys: &System) {
    testing.FuzzSys(sys, Exercise)
}

Peak(sys: &System, src: []u8): InputError|WriteError|OutOfMemory!int {
    parts := [Part(header: Parts[0].header, data: src)]
    wire := try sys.arena.Slice[u8](src.Len() + 512)
    var dst := text.Capped.New(wire)
    var w := dst.Writer()
    _ = try Write(sys.io, mut w, "friend", parts[..], Limits.Default())
    Assert(dst.Dropped() == 0)
    measured := mem.Counting.New(sys.heap.Alloc())
    {
        var a := try Arena.NewIn(measured.Alloc())
        defer a.Free()
        Assert(try Drain(&a, sys.io, dst.Bytes(), Limits.Default()) == src.Len())
    }
    Assert(measured.Live() == 0 && measured.Bytes() == 0)
    return measured.Peak()
}

test "HTTP Kit multipart scratch is independent of the payload" (sys: &System) {
    data := try sys.arena.Slice[u8](2097152)
    for i in 0..data.Len() { data[i] = if i % 2 == 0 { 13 } else { 10 } }
    small := try Peak(sys, data[..128])
    large := try Peak(sys, data[..])
    Assert(small == large && large < 65536)
    try sys.Print("multipart bytes 128 and 2097152 peak {small} {large} held 0\n", (small, large))
}
