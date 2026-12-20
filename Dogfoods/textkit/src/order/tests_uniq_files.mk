// Why: a finished input must not leave a reader or its pending text in
// the command arena. Only the first spelling and counts cross files.
// What: storage, output order and recovery for uniq with several inputs.
// How: feed the command simulated files and count its arena separately
// from the disk, argument list, output and per-file storage.

import std.coll
import std.fs
import std.mem
import std.sim
import src.input

FileBytes(sys: &System, io: Io, args: []str, want: str): OutOfMemory!int {
    counting := mem.Counting.New(sys.heap.Alloc())
    var arena := try Arena.NewIn(counting.Alloc())
    ctx := input.Ctx(arena: &arena, heap: sys.heap, io)
    var out := Text.New(sys.arena)
    var err := Text.New(sys.arena)
    var streams := input.Streams(out: out.Writer(), err: err.Writer())
    var reader := Reader.Of(b"")
    status := Uniq(&ctx, mut streams, mut reader, args)
    Assert(status == input.Ok && err.Str() == "" && out.Str() == want)
    bytes := counting.Bytes()
    arena.Free()
    Assert(counting.Live() == 0 && counting.Bytes() == 0)
    return bytes
}

test "textkit uniq file storage stays bounded across repeated inputs" (sys: &System) {
    var disk := try sim.Sim.New(sys.arena, 17)
    defer disk.Free()
    var long := Text.New(sys.arena)
    for _ in 0..8192 {
        try long.Push("abcd")
    }
    for line in ["elm", long.Str()] {
        for zero in [false, true] {
            row := try sys.arena.Fmt("{line}{end}", (line, end: if zero { "\0" } else { "\n" }))
            try fs.WriteAll(disk.Io(), "rows", row.AsBytes())
            options := if zero { 2 } else { 1 }
            var paths := List[str].New(sys.arena)
            try paths.Push("--global")
            if zero {
                try paths.Push("--zero")
            }
            for _ in 0..64 {
                try paths.Push("rows")
            }
            args := paths.Done()
            var first := 0
            for n in [1, 8, 64] {
                bytes := try FileBytes(sys, disk.Io(), args[..options + n], row)
                try sys.Print("length {len}, NUL {zero}, files {n}, retained {bytes}\n",
                    (len: line.Len(), zero, n, bytes))
                if n == 1 {
                    first = bytes
                }
                Assert(bytes == first)
            }
        }
    }
}

const FileOrderArgs: []str = ["--global", "--count", "--fold", "one", "bad", "two", "one"]
const FileAdjacentArgs: []str = ["--count", "one", "two"]
const FileRetryArgs: []str = ["--global", "one", "two"]

test "textkit uniq file boundaries preserve runs and first spellings after a bad input" (sys: &System) {
    var disk := try sim.Sim.New(sys.arena, 19)
    defer disk.Free()
    io := disk.Io()
    try fs.WriteAll(io, "one", b"Elm\nash")
    try fs.WriteAll(io, "two", b"ash\noak\nELM\n")
    try fs.WriteAll(io, "bad", b"cedar\n\xff\n")
    _ = try FileBytes(sys, io, FileAdjacentArgs,
        "      1 Elm\n      2 ash\n      1 oak\n      1 ELM\n")
    for fault in [false, true] {
        if fault {
            disk.FailNext(sim.Op.Read, sim.Fault.Denied)
        }
        ctx := input.Ctx(arena: sys.arena, heap: sys.heap, io)
        var out := Text.New(sys.arena)
        var err := Text.New(sys.arena)
        var s := input.Streams(out: out.Writer(), err: err.Writer())
        var r := Reader.Of(b"")
        args := if fault { FileRetryArgs } else { FileOrderArgs }
        Assert(Uniq(&ctx, mut s, mut r, args) == input.Failed)
        if fault {
            Assert(out.Str() == "ash\noak\nELM\n" && err.Str().Has("one: ReadError"))
        } else {
            Assert(out.Str() == "      3 Elm\n      3 ash\n      1 cedar\n      1 oak\n")
            Assert(err.Str().Has("bad: BadUtf8"))
        }
    }
}

FileState(a: &Arena, alloc: &Alloc, zero: bool): UniqState {
    return UniqState(
        arena: a,
        alloc,
        keying: Keying(..zero),
        filter: Filter(zero, ..zero),
        global: true,
        size: 4096,
        line: HeapText.New(alloc),
        key: HeapText.New(alloc),
        seen: coll.IndexMap[str, Seen].New(a),
        run: 0,
    )
}

test "textkit uniq file scratch is released on refusal and the next input can retry" (sys: &System) {
    var data := Text.New(sys.arena)
    for _ in 0..8192 {
        try data.Push("word")
    }
    for zero in [false, true] {
        var at := 0
        for {
            counting := mem.Counting.New(sys.heap.Alloc())
            failing := mem.Failing.New(counting.Alloc(), at)
            var st := FileState(sys.arena, failing.Alloc(), zero)
            var out := Text.New(sys.arena)
            var s := input.Streams(out: out.Writer(), err: sys.Stderr())
            var r := Reader.Of(data.Str().AsBytes())
            var refused := false
            UniqInput(mut st, mut s, mut r) else e {
                Assert(input.StatusOf(&e) == input.NoMemory)
                refused = true
            }
            Assert(counting.Live() == 0 && counting.Bytes() == 0)
            Assert(refused == (failing.Failed() > 0))
            if refused {
                var next := Reader.Of(data.Str().AsBytes())
                UniqInput(mut st, mut s, mut next).Must()
            }
            Finish(mut s.out, &st).Must()
            UniqState(line, key, ..) := st
            line.Free(failing.Alloc())
            key.Free(failing.Alloc())
            Assert(counting.Live() == 0 && counting.Bytes() == 0)
            Assert(out.Len() == data.Len() + 1 && out.Str().StartsWith(data.Str()))
            if !refused {
                try sys.Print("NUL {zero}, scratch requests {at}\n", (zero, at))
                Assert(at >= 4)
                break
            }
            at += 1
        }
    }
}

test "textkit uniq file cancellation releases a partial record and permits retry" (sys: &System) {
    var disk := try sim.Sim.New(sys.arena, 27)
    defer disk.Free()
    io := disk.Io()
    try fs.WriteAll(io, "partial", b"ax")
    for zero in [false, true] {
        counting := mem.Counting.New(sys.heap.Alloc())
        var out := Text.New(sys.arena)
        var s := input.Streams(out: out.Writer(), err: sys.Stderr())
        // Leave the start of an unfinished record in the reader. The
        // canceled refill must release both scratch arenas.
        var f := try fs.Open(io, "partial")
        onerr f.Abandon()
        var buf: [8]u8 = [0; 8]
        var r := f.Reader(io, mut buf)
        var first: [1]u8 = [0]
        Assert(try r.Read(mut first) == 1 && first[0] == b'a')
        var st := FileState(sys.arena, counting.Alloc(), zero)
        var canceled := false
        scope reads := io.Scope() {
            reads.Cancel()
            UniqInput(mut st, mut s, mut r) else e {
                match e {
                    ReadError { canceled = true }
                    _ { Panic("unexpected input error") }
                }
            }
        }
        Assert(canceled && counting.Peak() > 0)
        Assert(counting.Live() == 0 && counting.Bytes() == 0)
        var next := Reader.Of(b"elm")
        UniqInput(mut st, mut s, mut next).Must()
        Finish(mut s.out, &st).Must()
        UniqState(line, key, ..) := st
        line.Free(counting.Alloc())
        key.Free(counting.Alloc())
        try f.Close(io)
        Assert(out.Str() == (if zero { "elm\0" } else { "elm\n" }))
        Assert(counting.Live() == 0 && counting.Bytes() == 0)
    }
}
