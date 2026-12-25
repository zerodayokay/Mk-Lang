// Why: strict conversion must reject a bad file as a whole even when
// it reads one byte at a time, and release staged output on every exit.
// What: split UTF-16, cumulative limits, allocation refusals and cleanup.
// How: use simulated files for the command, and run StrictInput with its
// scratch arena and text both charged to one counting allocator.

import std.encoding
import std.fs
import std.mem
import std.sim
import src.input

test "strict conversion withholds a malformed prefix and charges the file against the limit" (sys: &System) {
    var disk := try sim.Sim.New(sys.arena, 11)
    defer disk.Free()
    try {
        fs.WriteAll(disk.Io(), "broken", b"\xff\xfeA\x00=\xd8\x00")
        fs.WriteAll(disk.Io(), "good", b"\xff\xfeA\x00=\xd8\x00\xde")
        fs.WriteAll(disk.Io(), "extra", b"B\x00")
    }
    for size in ["1", "3", "8"] {
        args := [
            "--strict",
            "--from",
            "utf-16le",
            "--buffer",
            size,
            "--limit",
            "15",
            "broken",
            "good",
            "extra",
        ]
        var out := Text.New(sys.arena)
        var err := Text.New(sys.arena)
        Assert(RunConvert(sys, &disk, &args, mut out, mut err) == input.Failed)
        Assert(out.Str() == "A\u{1F600}")
        Assert(err.Str() == "textkit: broken: malformed UTF-16LE at byte 4\ntextkit: extra: TooLarge(limit: 0)\n")
    }
}

test "strict conversion checks the byte limit before reporting a malformed file" (sys: &System) {
    var disk := try sim.Sim.New(sys.arena, 31)
    defer disk.Free()
    try fs.WriteAll(disk.Io(), "over", b"\xffabcd")
    try fs.WriteAll(disk.Io(), "fits", b"next")
    args := ["--strict", "--buffer", "1", "--limit", "4", "over", "fits"]
    var out := Text.New(sys.arena)
    var err := Text.New(sys.arena)
    Assert(RunConvert(sys, &disk, &args, mut out, mut err) == input.Failed)
    Assert(out.Str() == "next")
    Assert(err.Str() == "textkit: over: TooLarge(limit: 4)\n")
}

test "strict conversion accepts the largest byte limit for a short input" (sys: &System) {
    var disk := try sim.Sim.New(sys.arena, 59)
    defer disk.Free()
    try fs.WriteAll(disk.Io(), "short", b"AA")
    args := ["--strict", "--limit", "9223372036854775807", "short"]
    var out := Text.New(sys.arena)
    var err := Text.New(sys.arena)
    Assert(RunConvert(sys, &disk, &args, mut out, mut err) == input.Ok)
    Assert(out.Str() == "AA" && err.Len() == 0)
}

StrictRun(a: &Arena, alloc: &Alloc, limit: int): input.Error!void {
    var scratch := try Arena.NewIn(alloc)
    defer scratch.Free()
    text := "A long enough input to grow the staged text across several one-byte reads. \u{1F600}"
    var reader := Reader.Of(text.AsBytes())
    var out := Text.New(a)
    var err := Text.New(a)
    var streams := input.Streams(out: out.Writer(), err: err.Writer())
    var st := ConvertState(
        from: encoding.Utf8,
        to: encoding.Utf8,
        strict: true,
        size: 1,
        limit,
        dump: Dumper.New(.Raw),
        bad: 0,
    )
    st.StrictInput(&scratch, alloc, mut streams, mut reader, "-") else e {
        Assert(out.Len() == 0 && err.Len() == 0 && st.limit == limit)
        fail e
    }
    Assert(out.Str() == text && err.Len() == 0 && st.limit == limit - text.Len())
}

test "strict conversion grows with text instead of the limit and releases staging on refusal" (sys: &System) {
    small := mem.Counting.New(sys.heap.Alloc())
    try StrictRun(sys.arena, small.Alloc(), 128)
    Assert(small.Live() == 0 && small.Bytes() == 0)
    large := mem.Counting.New(sys.heap.Alloc())
    probe := mem.Failing.New(large.Alloc(), -1)
    try StrictRun(sys.arena, probe.Alloc(), input.WholeLimit)
    Assert(large.Peak() == small.Peak() && large.Live() == 0 && large.Bytes() == 0)
    Assert(probe.Requests() > 2)
    for at in 0..probe.Requests() {
        once := mem.Failing.New(large.Alloc(), at)
        match StrictRun(sys.arena, once.Alloc(), input.WholeLimit) {
            ok(_) {}
            err(OutOfMemory) {}
            err(_) { Assert(false) }
        }
        Assert(once.Failed() == 1 && large.Live() == 0 && large.Bytes() == 0)
        always := mem.Failing.NewFrom(large.Alloc(), at)
        match StrictRun(sys.arena, always.Alloc(), input.WholeLimit) {
            err(OutOfMemory) {}
            _ { Assert(false) }
        }
        Assert(always.Failed() > 0 && large.Live() == 0 && large.Bytes() == 0)
    }
    try StrictRun(sys.arena, large.Alloc(), input.WholeLimit)
    Assert(large.Live() == 0 && large.Bytes() == 0)
}
