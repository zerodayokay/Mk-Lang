// Why: A real replacement must keep its destination readable until rename
// and its memory bound independent of the length of the output.
//
// What: Native StageAtomic publication, abandonment and storage tests.
//
// How: Work inside a fresh temporary directory. Compare the same bytes
// produced incrementally and as a single slice in a counted arena.

import std.mem

CheckAtomicPublished(r: CommitResult) {
    match r {
        .Published {}
        _ { Assert(false) }
    }
}

test "StageAtomic leaves the old file until commit, cleans up on abandon and replaces with an empty file" (sys: &System) {
    io := sys.io
    dir := try TestMakeTempDir(sys.arena, io, "mk-stage-")
    defer RemoveAll(io.NoCancel(), dir) else {}
    p := try TestJoinPath(sys.arena, dir, "output")
    try WriteAtomic(sys.arena, io, p, b"old")
    var buf: [4]u8 = [0; 4]
    var discard := try StageAtomic(sys.arena, io, p, mut buf)
    onerr discard.Abandon()
    var unwanted := discard.Writer()
    try unwanted.Str("discard")
    try unwanted.Str("tail")
    discard.Abandon()
    Assert(try ReadText(sys.arena, io, p) == "old")
    var stage := try StageAtomic(sys.arena, io, p, mut buf)
    onerr stage.Abandon()
    var w := stage.Writer()
    try w.Str("first")
    try w.Flush()
    try w.Str("last")
    Assert(try ReadText(sys.arena, io, p) == "old")
    CheckAtomicPublished(stage.Commit())
    Assert(try ReadText(sys.arena, io, p) == "firstlast")
    empty := try StageAtomic(sys.arena, io, p, mut buf)
    CheckAtomicPublished(empty.Commit())
    Assert(try ReadText(sys.arena, io, p) == "")
    var d := try Dir.Open(io, dir)
    defer d.Close()
    Assert(d.Next(sys.arena, io).Must().Must().name.Str().Must() == "output")
    Assert(d.Next(sys.arena, io).Must().IsNone())
}

// AtomicStorage charges the 64 KiB output buffer or the whole slice and
// the temporary path to the same allocator. The source block and the
// independent readback buffer are identical in both runs.
AtomicStorage(sys: &System, p: str, blocks: int, streaming: bool): int {
    c := mem.Counting.New(sys.heap.Alloc())
    requests := mem.Failing.New(c.Alloc(), -1)
    var a := Arena.NewIn(requests.Alloc()).Must()
    var block: [4096]u8 = [0; 4096]
    for i in 0..block.Len() {
        block[i] = Trunc[u8](i)
    }
    n := blocks * block.Len() + 19
    if streaming {
        buf := a.BytesUninit(64 * 1024).Must()
        var stage := StageAtomic(&a, sys.io, p, buf).Must()
        before := requests.Requests()
        var w := stage.Writer()
        for _ in 0..blocks {
            w.Bytes(block[..]).Must()
        }
        w.Bytes(block[..19]).Must()
        CheckAtomicPublished(stage.Commit())
        Assert(requests.Requests() == before)
    } else {
        all := a.BytesUninit(n).Must()
        for i in 0..blocks {
            (mut all[i * block.Len()..(i + 1) * block.Len()]).CopyFrom(block[..])
        }
        (mut all[n - 19..]).CopyFrom(block[..19])
        WriteAtomic(&a, sys.io, p, all[..]).Must()
    }
    a.Free()
    Assert(c.Live() == 0 && c.Bytes() == 0)
    var f := Open(sys.io, p).Must()
    var got: [4096]u8 = [0; 4096]
    var pos := 0
    for true {
        k := f.Read(sys.io, mut got).Must()
        if k == 0 {
            break
        }
        for i in 0..k {
            Assert(got[i] == Trunc[u8](pos + i))
        }
        pos += k
    }
    f.Close(sys.io).Must()
    Assert(pos == n)
    sys.Print(
        "bytes {n}, streaming {streaming}, peak {peak}, requests {count}\n",
        (n, streaming, peak: c.Peak(), count: requests.Requests()),
    ).Must()
    return c.Peak()
}

test "StageAtomic retains one output buffer across tiny, typical and large files" (sys: &System) {
    dir := try TestMakeTempDir(sys.arena, sys.io, "mk-stage-")
    defer RemoveAll(sys.io.NoCancel(), dir) else {}
    p := try TestJoinPath(sys.arena, dir, "records")
    tiny := AtomicStorage(sys, p, 0, true)
    Assert(AtomicStorage(sys, p, 0, false) < tiny)
    for n in [32, 1024] {
        Assert(AtomicStorage(sys, p, n, true) == tiny)
        Assert(AtomicStorage(sys, p, n, false) > tiny)
    }
}
