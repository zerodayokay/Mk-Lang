// Why: a rejected archive must not silently leave a new output tree or
// change an existing destination.
// What: tree round trips, exclusive names, late failures and cancellation.
// How: use an isolated simulated filesystem and inject file-write errors.

import std.fs
import std.sim
import std.text

Missing(io: Io, path: str) {
    match fs.StatLink(io, path) {
        err(fs.NotFound) {}
        _ { Assert(false) }
    }
}

test "Archive tree round trip does not merge with an existing root" (sys: &System) {
    a := sys.arena
    var s := try sim.Sim.New(a, 4)
    defer s.Free()
    io := s.Io()
    try fs.MakeDirAll(io, "tree/sub/empty")
    try fs.WriteAll(io, "tree/sub/café.txt", b"hello")
    try fs.WriteAll(io, "tree/example", b"world")
    for format in [Format.Tar, Format.Zip] {
        var bytes: [8192]u8 = Zero()
        var cap := text.Capped.New(mut bytes)
        var w := cap.Writer()
        try CreateTree(a, io, mut w, format, "tree", Limits.Default())
        Assert(cap.Dropped() == 0)
        var src := Reader.Of(cap.Bytes())
        try Extract(a, io, mut src, format, "copy", Limits.Default(), Metadata.Ignore)
        Assert((try fs.Stat(io, "copy/sub/empty")).kind == fs.Kind.Dir)
        Assert(try fs.ReadText(a, io, "copy/sub/café.txt") == "hello")
        Assert(try fs.ReadText(a, io, "copy/example") == "world")
        try fs.WriteAll(io, "copy/example", b"keep me")
        var again := Reader.Of(cap.Bytes())
        match Extract(a, io, mut again, format, "copy", Limits.Default(), Metadata.Ignore) {
            err(fs.Exists) {}
            _ { Assert(false) }
        }
        Assert(try fs.ReadText(a, io, "copy/example") == "keep me")
        try fs.RemoveAll(io, "copy")
    }
}

test "Archive cleanup after a bad trailer or a full disk" (sys: &System) {
    a := sys.arena
    var s := try sim.Sim.New(a, 6)
    defer s.Free()
    io := s.Io()
    for format in [Format.Tar, Format.Zip] {
        var bytes: [4096]u8 = Zero()
        var cap := text.Capped.New(mut bytes)
        var out := cap.Writer()
        try WriteSample(a, io, format, mut out)
        var short := Reader.Of(cap.Bytes()[..cap.Bytes().Len() - 1])
        match Extract(a, io, mut short, format, "part", Limits.Default(), Metadata.Ignore) {
            err(Invalid(problem)) { Assert(problem == Problem.Truncated) }
            _ { Assert(false) }
        }
        Missing(io, "part")
        s.FailNext(sim.Op.Write, sim.Fault.NoSpace)
        var full := Reader.Of(cap.Bytes())
        match Extract(a, io, mut full, format, "part", Limits.Default(), Metadata.Ignore) {
            err(WriteError) {}
            _ { Assert(false) }
        }
        Missing(io, "part")
        var again := Reader.Of(cap.Bytes())
        try Extract(a, io, mut again, format, "part", Limits.Default(), Metadata.Ignore)
        Assert(try fs.ReadText(a, io, "part/src/café.txt") == "data")
        try fs.RemoveAll(io, "part")
    }
}

test "Archive cancellation is terminal even with a memory source" (sys: &System) {
    a := sys.arena
    io := sys.io
    var bytes: [4096]u8 = Zero()
    var cap := text.Capped.New(mut bytes)
    var out := cap.Writer()
    try WriteSample(a, io, Format.Zip, mut out)
    var r := Reader.Of(cap.Bytes())
    var d := try Decoder.New(a, io, mut r, Format.Zip, Limits.Default())
    Assert((try d.Next()).IsSome())
    _ = try d.Skip()
    Assert((try d.Next()).IsSome())
    scope sc := io.Scope() {
        sc.Cancel()
        match d.Skip() {
            err(Canceled) {}
            _ { Assert(false) }
        }
    }
    match d.Next() {
        err(Invalid(problem)) { Assert(problem == Problem.State) }
        _ { Assert(false) }
    }
    var buf: [16]u8 = Zero()
    var sink := text.Capped.New(mut buf)
    var w := sink.Writer()
    var enc := try Encoder.New(a, io, mut w, Format.Zip, Limits.Default())
    defer enc.Abandon()
    scope sc := io.Scope() {
        sc.Cancel()
        var empty := Reader.Of(b"")
        match enc.Add(Entry.Directory("never"), mut empty) {
            err(Canceled) {}
            _ { Assert(false) }
        }
    }
    Assert(enc.cursor.failed && enc.cursor.pos == 0)
}
