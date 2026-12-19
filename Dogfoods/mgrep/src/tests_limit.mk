// Why: filling the last byte of the input budget does not imply excess.
// What: test the stdin path at a small limit and at a cancelled read.
// How: use in-memory input and a simulated file with a short buffer.

import std.fs
import std.sim

test "stdin limit accepts final lines with or without LF" (sys: &System) {
    for text in ["", "elm", "elm\n", "oak\nfir", "oak\nfir\n"] {
        for limit in [text.Len(), text.Len() + 1] {
            var r := Reader.Of(text.AsBytes())
            got := try ReadAll(sys.arena, mut r, limit)
            Assert(str.From(got).Must() == text)
        }
    }
}

test "stdin limit consumes one excess byte and keeps the following byte" (sys: &System) {
    for limit in [0, 1, 4, 7, 1024, 4096, 6000] {
        data := try sys.arena.Slice[u8](limit + 2)
        data[limit + 1] = b'Z'
        var r := Reader.Of(data[..])
        _ = ReadAll(sys.arena, mut r, limit) else e {
            match e {
                InputTooLarge {}
                _ { Panic("unexpected stdin error") }
            }
            rest := try ReadAll(sys.arena, mut r, 1)
            Assert(rest.Len() == 1 && rest[0] == b'Z')
            continue
        }
        Panic("accepted excess input")
    }
}

test "stdin limit preserves read errors and cancellation" (sys: &System) {
    var machine := try sim.Sim.New(sys.arena, 42)
    defer machine.Free()
    io := machine.Io()
    try fs.WriteAll(io, "lines", b"elm\nfir")
    for cancel in [false, true] {
        var f := try fs.Open(io, "lines")
        defer f.Abandon()
        var buf: [2]u8 = [0; 2]
        var r := f.Reader(io, mut buf)
        var failed := false
        scope s := io.Scope() {
            if cancel {
                s.Cancel()
            } else {
                machine.FailNext(sim.Op.Read, sim.Fault.Denied)
            }
            _ = ReadAll(sys.arena, mut r, 7) else e {
                match e {
                    ReadError { failed = true }
                    _ { Panic("wrong read error") }
                }
                b""
            }
        }
        Assert(failed)
        got := try ReadAll(sys.arena, mut r, 7)
        Assert(str.From(got).Must() == "elm\nfir")
    }
}
