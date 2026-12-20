// Why: only first occurrences need to live for the whole uniq command.
// What: checks of uniq --global's output and durable arena backing.
// How: count the command arena's chunks separately from the input, the
// per-line scratch arena and the writers, then check that Free returns them.

import std.fs
import std.mem
import std.sim
import src.input

const WholeArgs: []str = ["--global", "--buffer", "4"]
const FoldArgs: []str = ["--global", "--buffer", "4", "--key", "2", "--separator", "|", "--fold"]
const RecordArgs: []str = ["--global", "--buffer", "1", "--key", "2", "--zero"]
const CountArgs: []str = ["--global", "--buffer", "5", "--count", "--repeated"]
const RetryArgs: []str = ["--global", "--buffer", "7", "--fold", "rows", "rows"]

GlobalBytes(sys: &System, args: []str, source: str, want: str): OutOfMemory!int {
    counting := mem.Counting.New(sys.heap.Alloc())
    var arena := try Arena.NewIn(counting.Alloc())
    ctx := input.Ctx(arena: &arena, heap: sys.heap, io: sys.io)
    var out := Text.New(sys.arena)
    var err := Text.New(sys.arena)
    var streams := input.Streams(out: out.Writer(), err: err.Writer())
    var reader := Reader.Of(source.AsBytes())
    status := Uniq(&ctx, mut streams, mut reader, args)
    Assert(status == input.Ok && err.Str() == "" && out.Str() == want)
    bytes := counting.Bytes()
    arena.Free()
    Assert(counting.Live() == 0 && counting.Bytes() == 0)
    return bytes
}

CheckDuplicates(sys: &System, args: []str, rows: str, want: str): OutOfMemory|WriteError!void {
    var data := Text.New(sys.arena)
    for _ in 0..4096 {
        try data.Push(rows)
    }
    once := try GlobalBytes(sys, args, rows, want)
    many := try GlobalBytes(sys, args, data.Str(), want)
    try sys.Print("arena backing for one group {once}, for 4096 groups {many}\n", (once, many))
    Assert(once == many)
}

test "textkit global uniq keeps only distinct whole lines" (sys: &System) {
    try CheckDuplicates(sys, WholeArgs, "pear\n\nelm\n", "pear\n\nelm\n")
}

test "textkit global uniq keeps only the first spelling of folded fields" (sys: &System) {
    try CheckDuplicates(sys, FoldArgs, "a|Straße\nb|ELM\nc|STRASSE\n", "a|Straße\nb|ELM\n")
}

test "textkit global uniq groups selected and missing fields in NUL records" (sys: &System) {
    try CheckDuplicates(sys, RecordArgs, "a sky\0x\0b sky\0\0", "a sky\0x\0")
}

test "textkit global uniq emits counts in reverse input order through table growth" (sys: &System) {
    var data := Text.New(sys.arena)
    var want := Text.New(sys.arena)
    for i in 0..256 {
        row := try sys.arena.Fmt("shared-prefix-{n:03}\n", (n: 255 - i))
        try data.Push(row)
        try want.Push("      2 ")
        try want.Push(row)
    }
    try data.Push("once\n")
    for i in 0..256 {
        try data.Push(try sys.arena.Fmt("shared-prefix-{i:03}\n", (i)))
    }
    _ = try GlobalBytes(sys, CountArgs, data.Str(), want.Str())
}

test "textkit global uniq can read the next file after refused growth" (sys: &System) {
    var disk := try sim.Sim.New(sys.arena, 17)
    defer disk.Free()
    var data := Text.New(sys.arena)
    for i in 0..256 {
        try data.Push(try sys.arena.Fmt("Straße-{i}\n", (i)))
    }
    try fs.WriteAll(disk.Io(), "rows", data.Str().AsBytes())
    // Request zero creates the command arena itself. Refuse each later
    // request once, then persistently. The second input repeats the first.
    for persistent in [false, true] {
        var at := 1
        for {
            counting := mem.Counting.New(sys.heap.Alloc())
            failing := if persistent {
                mem.Failing.NewFrom(counting.Alloc(), at)
            } else {
                mem.Failing.New(counting.Alloc(), at)
            }
            var arena := try Arena.NewIn(failing.Alloc())
            ctx := input.Ctx(arena: &arena, heap: sys.heap, io: disk.Io())
            var out := Text.New(sys.arena)
            var err := Text.New(sys.arena)
            var streams := input.Streams(out: out.Writer(), err: err.Writer())
            var reader := Reader.Of("".AsBytes())
            status := Uniq(&ctx, mut streams, mut reader, RetryArgs)
            arena.Free()
            Assert(counting.Live() == 0 && counting.Bytes() == 0)
            if failing.Failed() == 0 {
                Assert(at > 1 && status == input.Ok && err.Str() == "" && out.Str() == data.Str())
                try sys.Print(
                    "refused {n} arena growth requests, persistent {persistent}\n",
                    (n: at - 1, persistent),
                )
                break
            }
            Assert(status == input.NoMemory && err.Str().Has("OutOfMemory"))
            if persistent {
                Assert(data.Str().StartsWith(out.Str()))
                Assert(out.Str() == "" || out.Str().EndsWith("\n"))
            } else {
                Assert(out.Str() == data.Str())
            }
            at += 1
        }
    }
}
