// Why: a decoder must bound output even when ZIP omits the local lengths.
// What: exact limits, path conflicts, sticky errors and partial writes.
// How: lower each budget by one, inject an output failure at boundaries,
// and corrupt one independent field at a time.

import std.text

Rejected(a: &Arena, io: Io, format: Format, data: []u8, limits: Limits, reason: Problem) {
    match Drain(a, io, format, data, limits) {
        err(Invalid(problem)) { Assert(problem == reason) }
        _ { Assert(false) }
    }
}

test "Archive exact limits on entries paths wire and output" (sys: &System) {
    a := sys.arena
    io := sys.io
    for format in [Format.Tar, Format.Zip] {
        var buf: [4096]u8 = Zero()
        var cap := text.Capped.New(mut buf)
        var w := cap.Writer()
        try WriteSample(a, io, format, mut w)
        data := cap.Bytes()
        name := "src/café.txt".Len()
        exact := Limits(
            entries: 3,
            name,
            names: name + 7,
            depth: 2,
            file: 9,
            total: 13,
            wire: data.Len(),
        )
        Assert(try Drain(a, io, format, data, exact) == 3)
        for setting in 0..7 {
            var small := exact
            match setting {
                0 { small.entries -= 1 }
                1 { small.name -= 1 }
                2 { small.names -= 1 }
                3 { small.depth -= 1 }
                4 { small.file -= 1 }
                5 { small.total -= 1 }
                _ { small.wire -= 1 }
            }
            Rejected(a, io, format, data, small, Problem.Limits)
        }
        var tiny := exact
        tiny.total = 3
        Rejected(a, io, format, data, tiny, Problem.Limits)
    }
}

test "Archive portable path rules and implicit directories" (sys: &System) {
    limits := Limits.Default()
    for path in ["", "/", ".", "..", "/abs", "//server/share", "a/../b", "a/./b", "a//b",
        "a/", "a\\b", "C:rel", "C:/root", "NUL.txt", "cOn .bad", "COM1", "Lpt².txt",
        "x/prn", "CONIN$", "a.", "name ", "x?", "x*", "a\x00b", "b\n", "x:b"] {
        match CheckPath(path, limits) {
            err(Invalid(problem)) { Assert(problem == Problem.Path) }
            _ { Assert(false) }
        }
    }
    for path in [".hidden", "a..b", "café/მზე", "my file.txt", "COM10"] {
        try CheckPath(path, limits)
    }
    for duplicate in ["x/y", "x", "X/y", "X", "x/Y", "x/y/more", "X/other"] {
        var table := try Index.New(sys.arena, sys.io, limits)
        try table.Register(Entry.File("x/y", some(0)))
        match table.Register(Entry.File(duplicate, some(0))) {
            err(Invalid(problem)) { Assert(problem == Problem.Conflict) }
            _ { Assert(false) }
        }
    }
    var index := try Index.New(sys.arena, sys.io, limits)
    try index.Register(Entry.File("x/y/z", some(0)))
    try index.Register(Entry.Directory("x"))
    try index.Register(Entry.Directory("x/y"))
    match index.Register(Entry.Directory("x/y")) {
        err(Invalid(problem)) { Assert(problem == Problem.Conflict) }
        _ { Assert(false) }
    }
}

struct ShortSink {
    left: int
    written: int
}

WritePrefix(s: mut ShortSink, data: []u8): WriteError!void {
    accepted := if s.left < data.Len() { s.left } else { data.Len() }
    s.left -= accepted
    s.written += accepted
    if accepted < data.Len() { fail WriteError }
}

const ShortPort = text.Sink[ShortSink].New(WritePrefix)

test "Archive creation propagates an output error through the final flush" (sys: &System) {
    for format in [Format.Tar, Format.Zip] {
        var data: [4096]u8 = Zero()
        var cap := text.Capped.New(mut data)
        var out := cap.Writer()
        try WriteSample(sys.arena, sys.io, format, mut out)
        end := cap.Bytes().Len()
        for limit in [0, 1, 30, 34, 64, 100, 168, end - 33, end - 1, end] {
            var scratch := try sys.arena.Sub()
            defer scratch.Free()
            var state := ShortSink(left: limit, written: 0)
            var b: [17]u8 = Zero()
            var w := (&ShortPort).Writer(mut state, mut b)
            match WriteSample(&scratch, sys.io, format, mut w) {
                ok(_) { Assert(limit == end) }
                err(WriteError) { Assert(limit < end) }
                _ { Assert(false) }
            }
            Assert(state.written == limit)
        }
    }
}

test "Archive rejects a bad CRC even when skipping and a disagreement in the central directory" (sys: &System) {
    var data: [4096]u8 = Zero()
    var cap := text.Capped.New(mut data)
    var w := cap.Writer()
    try WriteSample(sys.arena, sys.io, Format.Zip, mut w)
    n := cap.Bytes().Len()
    central := int(Word(data[..n], n - 6))
    for offset in [central - 1, central + 16, central + 42, central + 46, n - 12, n - 6] {
        data[offset] ^= 1
        reason := if offset == central - 1 { Problem.Checksum } else { Problem.Directory }
        Rejected(sys.arena, sys.io, Format.Zip, data[..n], Limits.Default(), reason)
        data[offset] ^= 1
    }
    // A central entry claiming a Unix symlink is never extracted.
    data[central + 41] = 0xa1
    Rejected(sys.arena, sys.io, Format.Zip, data[..n], Limits.Default(), Problem.Unsupported)
}

test "Archive failed encoder and failed copy cannot resume" (sys: &System) {
    var bytes: [4096]u8 = Zero()
    var cap := text.Capped.New(mut bytes)
    {
        var w := cap.Writer()
        var enc := try Encoder.New(sys.arena, sys.io, mut w, Format.Zip, Limits.Default())
        defer enc.Abandon()
        var r := Reader.Of(b"data")
        match enc.Store(Entry.File("file", some(4)), 0, mut r) {
            err(Invalid(problem)) { Assert(problem == Problem.Checksum) }
            _ { Assert(false) }
        }
        match enc.Add(Entry.File("x", none), mut r) {
            err(Invalid(problem)) { Assert(problem == Problem.State) }
            _ { Assert(false) }
        }
    }
    cap.Reset()
    var out := cap.Writer()
    try WriteSample(sys.arena, sys.io, Format.Zip, mut out)
    var r := Reader.Of(cap.Bytes())
    var dec := try Decoder.New(sys.arena, sys.io, mut r, Format.Zip, Limits.Default())
    Assert((try dec.Next()).IsSome())
    _ = try dec.Skip()
    Assert((try dec.Next()).IsSome())
    var sink := ShortSink(left: 2, written: 0)
    var b: [1]u8 = [0]
    var writer := (&ShortPort).Writer(mut sink, mut b[..0])
    match dec.Copy(mut writer) {
        err(WriteError) {}
        _ { Assert(false) }
    }
    Assert(sink.written == 2)
    match dec.Skip() {
        err(Invalid(problem)) { Assert(problem == Problem.State) }
        _ { Assert(false) }
    }
}
