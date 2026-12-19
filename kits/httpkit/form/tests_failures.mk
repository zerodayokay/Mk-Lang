// Why: skipped data and failed copies still consume stream budgets.
// What: exact bounds, partial output, cancellation and allocation refusal.
// How: exercise each byte limit separately and repeat with a short sink.

import std.mem
import std.testing
import std.text

struct Short {
    left: int
}

SendPrefix(s: mut Short, data: []u8): WriteError!void {
    if data.Len() > s.left {
        s.left = 0
        fail WriteError
    }
    s.left -= data.Len()
}

const ShortOut = text.Sink[Short].New(SendPrefix)

test "HTTP Kit multipart charges every limit including skipped data" (sys: &System) {
    var wire: [1024]u8 = Zero()
    n := Sample(sys.io, mut wire)
    var limits := Limits(parts: 3, headers: Parts[2].header.Length(),
        part: Parts[2].data.Len(), total: Parts[2].data.Len() + 5, wire: n)
    Assert(try Size(sys.io, "friend", Parts, limits) == n)
    Assert(try Drain(sys.arena, sys.io, wire[..n], limits) == limits.total)
    for i in 0..6 {
        var cap := limits
        match i {
            0 { cap.parts -= 1 }
            1 { cap.headers -= 1 }
            2 { cap.part -= 1 }
            3 { cap.total -= 1 }
            4 { cap.wire -= 1 }
            _ { cap.headers = 65537 }
        }
        var dest: [1]u8 = Zero()
        var sink := text.Capped.New(mut dest)
        var w := sink.Writer()
        match Write(sys.io, mut w, "friend", Parts, cap) {
            err(Invalid(problem)) { Assert(problem == Problem.Limit) }
            _ { Assert(false) }
        }
        Assert(sink.Bytes().Len() == 0 && sink.Dropped() == 0)
        match Drain(sys.arena, sys.io, wire[..n], cap) {
            err(Invalid(problem)) { Assert(problem == Problem.Limit) }
            _ { Assert(false) }
        }
    }
    limits.wire = -1
    match Size(sys.io, "friend", Parts, limits) {
        err(Invalid(problem)) { Assert(problem == Problem.Limit) }
        _ { Assert(false) }
    }
}

test "HTTP Kit multipart keeps no reusable state after copy failure" (sys: &System) {
    var wire: [1024]u8 = Zero()
    n := Sample(sys.io, mut wire)
    for stop in [0, 1, n / 2, n - 1] {
        var state := Pieces(bytes: wire[..n], size: 3, start: 0, stop)
        var b: [1]u8 = [0]
        var r := (&PiecesIn).Reader(sys.io, mut state, mut b[..0])
        match Verify(sys.arena, sys.io, mut r, Limits.Default()) {
            err(ReadError) {}
            _ { Assert(false) }
        }
    }
    var r := Reader.Of(wire[..n])
    var d := try Decoder.New(sys.arena, sys.io, mut r, "friend", Limits.Default())
    match d.Skip() {
        err(Invalid(problem)) { Assert(problem == Problem.State) }
        _ { Assert(false) }
    }
    _ = try d.Next()
    var short := Short(left: 3)
    var bytes: [1]u8 = [0]
    var w := (&ShortOut).Writer(mut short, mut bytes[..0])
    match d.Copy(mut w) {
        err(WriteError) {}
        _ { Assert(false) }
    }
    match d.Next() {
        err(Invalid(problem)) { Assert(problem == Problem.State) }
        _ { Assert(false) }
    }
    for stop in [0, 3, 97, n - 1] {
        var limit := Short(left: stop)
        var storage: [1]u8 = [0]
        var out := (&ShortOut).Writer(mut limit, mut storage[..0])
        match Write(sys.io, mut out, "friend", Parts, Limits.Default()) {
            err(WriteError) { Assert(limit.left == 0) }
            _ { Assert(false) }
        }
    }
}

test "HTTP Kit multipart detects delimiter collisions and cancellation" (sys: &System) {
    for data in ["--friend", "line\r\n--friend\r\n", "line\r\n--friend--", "line\r\n--friendX"] {
        bad := [Part(header: Parts[0].header, data: data.AsBytes())]
        match Size(sys.io, "friend", bad[..], Limits.Default()) {
            err(Invalid(problem)) { Assert(problem == Problem.Boundary) }
            _ { Assert(false) }
        }
    }
    var wire: [1024]u8 = Zero()
    n := Sample(sys.io, mut wire)
    var r := Reader.Of(wire[..n])
    var d := try Decoder.New(sys.arena, sys.io, mut r, "friend", Limits.Default())
    _ = try d.Next()
    scope sc := sys.io.Scope() {
        sc.Cancel()
        match d.Skip() {
            err(Canceled) {}
            _ { Assert(false) }
        }
        match Size(sys.io, "friend", Parts, Limits.Default()) {
            err(Canceled) {}
            _ { Assert(false) }
        }
    }
    match d.Next() {
        err(Invalid(problem)) { Assert(problem == Problem.State) }
        _ { Assert(false) }
    }
}

Attempt(alloc: &Alloc, io: Io): InputError|WriteError|OutOfMemory!void {
    var a := try Arena.NewIn(alloc)
    defer a.Free()
    var wire: [1024]u8 = Zero()
    n := Sample(io, mut wire)
    _ = try Drain(&a, io, wire[..n], Limits.Default())
}

test "HTTP Kit multipart releases storage after every allocation refusal" (sys: &System) {
    for persistent in [false, true] {
        result := try testing.CheckAllocations(sys.heap.Alloc(), 0, 16, persistent, fn(
            f: &mem.Failing,
            at: int,
        ) {
            match Attempt(f.Alloc(), sys.io) {
                ok(_) {}
                err(OutOfMemory) {
                    Assert(f.Failed() > 0)
                    if !persistent { Attempt(f.Alloc(), sys.io).Must() }
                }
                _ { Assert(false) }
            }
        })
        Assert(result.points > 0)
        try sys.Print(
            "multipart points={result.points} persistent={persistent} peak={result.peak}\n",
            (result, persistent),
        )
    }
}
