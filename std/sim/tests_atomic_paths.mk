// Why: A stage must be distinct from the requested name and sync the
// directory that actually receives the rename.
//
// What: Short aliases on the host and path interpretation through a
// Recorder and its Replayer.
//
// How: Hold the name generator fixed. Exercise a literal backslash on
// POSIX and model the same calls on every target.

import std.core
import std.fs
import std.raw
import std.task

AtomicHostDir(sys: &System): fs.Error|OutOfMemory!str from sys {
    (file, path) := try fs.CreateTemp(sys.arena, sys.io, "", "mk-stage-dir-")
    var f := file
    onerr f.Abandon()
    try f.Close(sys.io)
    try fs.Remove(sys.io, path)
    try fs.MakeDir(sys.io, path)
    return path
}

AtomicHostTable(): core.IoTable {
    var t := task.NativeTable
    t.random = AtomicZeros
    return t
}

const AtomicHost = AtomicHostTable()

AtomicAbsent(io: Io, path: str): fs.Error!bool {
    _ = fs.Stat(io, path) else e {
        match e {
            fs.NotFound { return true }
            _ { fail e }
        }
    }
    return false
}

test "StageAtomic keeps an NTFS short alias private until rename" (sys: &System) {
    if Target.os != core.Os.Windows {
        return
    }
    dir := try AtomicHostDir(sys)
    defer fs.RemoveAll(sys.io.NoCancel(), dir) else {}
    path := try sys.arena.Fmt("{dir}/TMP-00~1", (dir))
    candidate := try sys.arena.Fmt("{dir}/.tmp-0000000000000000", (dir))
    try fs.WriteAll(sys.io, candidate, b"control")
    enabled := !(try AtomicAbsent(sys.io, path))
    if enabled {
        Assert(try fs.ReadText(sys.arena, sys.io, path) == "control")
    }
    try sys.Print("8.3 alias observed on this volume: {enabled}\n", (enabled))
    try fs.Remove(sys.io, candidate)
    io := core.MakeIo(raw.Of(&AtomicHost), 0)
    var buf: [0]u8 = []
    // Also try the alias of the alternative prefix and both long names.
    for name in [
        "TMP-00~1",
        "tmp-00~1",
        "0TMP-0~1",
        ".tmp-0000000000000000",
        "0tmp-0000000000000000",
    ] {
        dst := try sys.arena.Fmt("{dir}/{name}", (dir, name))
        Assert(try AtomicAbsent(sys.io, dst))
        var stage := try fs.StageAtomic(sys.arena, io, dst, mut buf)
        onerr stage.Abandon()
        var w := stage.Writer()
        try w.Str("partial")
        Assert(try AtomicAbsent(sys.io, dst))
        try w.Str(" and complete")
        AtomicPublished(stage.Commit())
        Assert(try fs.ReadText(sys.arena, sys.io, dst) == "partial and complete")
        try fs.Remove(sys.io, dst)
    }
}

// The Sim has no slash-free representation of a literal backslash.
// Translate only the final POSIX name. A wrong parent for the temporary
// file fails because /root/a is absent. Force a known error at the
// expected directory sync so that omitting it also fails the test.
AtomicPosixRename(io: Io, src: str, dst: str): core.IoResult {
    Assert(src.StartsWith("/root/") && !src[6..].Has("/"))
    Assert(dst == "/root/a\\name")
    return SimRename(io, src, "/root/result")
}

AtomicPosixCall(io: Io, a: *core.IoCallArgs): core.IoResult {
    unsafe "the caller's path bytes remain live until this entry returns" {
        if (*a).op == core.IoOpPathStyle {
            return Ok(core.IoPathPosix)
        }
        if (*a).op == core.IoOpDirSync {
            Assert(raw.Str((*a).p, (*a).pn) == "/root")
            return Fail(core.SysErr.Denied)
        }
    }
    return SimCall(io, a)
}

AtomicPosixTable(): core.IoTable {
    var t := SimTable
    t.rename = AtomicPosixRename
    t.call = AtomicPosixCall
    return t
}

const AtomicPosix = AtomicPosixTable()

AtomicTapeSave(a: &Arena, io: Io, path: str): fs.Error|OutOfMemory|WriteError!fs.CommitResult {
    var buf: [8]u8 = [0; 8]
    var stage := try fs.StageAtomic(a, io, path, mut buf)
    onerr stage.Abandon()
    var w := stage.Writer()
    try w.Str("finished")
    return stage.Commit()
}

AtomicPosixOutcome(result: fs.CommitResult) {
    match result {
        .Unconfirmed(cause) {
            match cause {
                fs.Denied {}
                _ { Assert(false) }
            }
        }
        _ { Assert(false) }
    }
}

test "StageAtomic records and replays the POSIX parent of a literal backslash" (sys: &System) {
    var s := try Sim.New(sys.arena, 139)
    defer s.Free()
    try fs.MakeDir(s.Io(), "/root")
    inner := core.MakeIo(raw.Of(&AtomicPosix), core.IoFlags(s.Io()))
    rec := try Recorder.New(inner)
    defer rec.Free()
    path := "/root/a\\name"
    AtomicPosixOutcome(try AtomicTapeSave(sys.arena, rec.Io(), path))
    Assert(try fs.ReadText(sys.arena, s.Io(), "/root/result") == "finished")
    replay := try Replayer.New(try rec.Log(sys.arena))
    defer replay.Free()
    AtomicPosixOutcome(try AtomicTapeSave(sys.arena, replay.Io(), path))
    Assert(!replay.Diverged() && replay.Done())
}

test "StageAtomic records and replays a host backslash in its actual parent" (sys: &System) {
    dir := try AtomicHostDir(sys)
    defer fs.RemoveAll(sys.io.NoCancel(), dir) else {}
    if Target.os == core.Os.Windows {
        try fs.MakeDir(sys.io, try sys.arena.Fmt("{dir}/a", (dir)))
    }
    path := try sys.arena.Fmt("{dir}/a\\name", (dir))
    rec := try Recorder.New(sys.io)
    defer rec.Free()
    AtomicPublished(try AtomicTapeSave(sys.arena, rec.Io(), path))
    Assert(try fs.ReadText(sys.arena, sys.io, path) == "finished")
    try fs.Remove(sys.io, path)
    replay := try Replayer.New(try rec.Log(sys.arena))
    defer replay.Free()
    AtomicPublished(try AtomicTapeSave(sys.arena, replay.Io(), path))
    Assert(!replay.Diverged() && replay.Done())
    Assert(try AtomicAbsent(sys.io, path))
}

test "StageAtomic replays an ordinary path from the original file calls without a path query" (sys: &System) {
    var s := try Sim.New(sys.arena, 41)
    defer s.Free()
    try fs.MakeDir(s.Io(), "/root")
    rec := try Recorder.New(s.Io())
    defer rec.Free()
    io := rec.Io()
    path := "/root/report"
    (file, path: temp) := try fs.CreateTemp(sys.arena, io, "/root", ".tmp-")
    var f := file
    onerr f.Abandon()
    try f.WriteAll(io, b"finished")
    try f.SyncData(io)
    try f.Close(io)
    try fs.Rename(io, temp, path)
    try fs.SyncDir(io, "/root")
    replay := try Replayer.New(try rec.Log(sys.arena))
    defer replay.Free()
    AtomicPublished(try AtomicTapeSave(sys.arena, replay.Io(), path))
    Assert(!replay.Diverged() && replay.Done())
}
