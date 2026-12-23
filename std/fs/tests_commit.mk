// Why: a save that promises to replace nothing, or only what it was made
// from, is worth its promise only while other writers are at the same name.
//
// What: Native tests of RenameNew, StagedFile.CommitNew and
// StagedFile.CommitIf, alone and against writers that run in a loop.
//
// How: In the loops the name itself is the lock: who published it reads its
// own bytes back and removes it, so a replacement shows as a foreign content
// or a second owner. The checked saves count in the file, so a lost update
// shows as a wrong sum.

import std.atomic
import std.core

const CommitWriters: i64 = 4
const CommitRounds: i64 = 150

// CommitOnly: dir holds name and nothing else, so no temporary file.
CommitOnly(a: &Arena, io: Io, dir: str, name: str): bool {
    var d := Dir.Open(io, dir).Must()
    defer d.Close()
    var seen := false
    for e := d.Next(a, io).Must() {
        if e.name.Str().Must() != name {
            return false
        }
        seen = true
    }
    return seen
}

CommitRefusedExists(r: CommitResult) {
    match r {
        .Failed(cause) {
            match cause {
                Exists {}
                _ { Assert(false) }
            }
        }
        _ { Assert(false) }
    }
}

CommitStage(a: &Arena, io: Io, p: str, buf: mut []u8, text: str): StagedFile from a, p, buf {
    var stage := StageAtomic(a, io, p, buf).Must()
    var w := stage.Writer()
    w.Str(text).Must()
    return stage
}

test "RenameNew moves a file and a directory to a free name and leaves every kind of entry at a taken one" (sys: &System) {
    io := sys.io
    a := sys.arena
    dir := try TestMakeTempDir(a, io, "mk-rename-")
    defer RemoveAll(io.NoCancel(), dir) else {}
    src := try TestJoinPath(a, dir, "src")
    dst := try TestJoinPath(a, dir, "dst")
    try WriteAll(io, src, b"new")
    try RenameNew(io, src, dst)
    Assert(try ReadText(a, io, dst) == "new")
    Assert(CommitName(a, RenameNew(io, src, try TestJoinPath(a, dir, "other"))) == "NotFound")
    // Taken by a file, by itself, by a directory and by a dangling link.
    try WriteAll(io, src, b"second")
    Assert(CommitName(a, RenameNew(io, src, dst)) == "Exists")
    Assert(CommitName(a, RenameNew(io, src, src)) == "Exists")
    Assert(try ReadText(a, io, dst) == "new")
    sub := try TestJoinPath(a, dir, "sub")
    try MakeDir(io, sub)
    Assert(CommitName(a, RenameNew(io, src, sub)) == "Exists")
    Assert(CommitName(a, RenameNew(io, sub, dst)) == "Exists")
    link := try TestJoinPath(a, dir, "link")
    var linked := true
    Symlink(io, "nowhere", link) else {
        // Windows without the privilege to make links.
        linked = false
    }
    if linked {
        Assert(CommitName(a, RenameNew(io, src, link)) == "Exists")
        Assert((try StatLink(io, link)).kind == Kind.Link)
    }
    Assert(try ReadText(a, io, src) == "second")
    moved := try TestJoinPath(a, dir, "moved")
    RenameNew(io, sub, moved) else e {
        // A file system that has the step for hard links alone.
        Assert(TfsName(a, e) == "Unsupported" && Target.os != core.Os.Windows)
        return
    }
    Assert((try Stat(io, moved)).kind == Kind.Dir)
}

CommitName(a: &Arena, r: Error!void): str {
    r else e return TfsName(a, e)
    return "ok"
}

test "CommitNew publishes at a free name and removes its file when the name is taken" (sys: &System) {
    io := sys.io
    a := sys.arena
    dir := try TestMakeTempDir(a, io, "mk-commit-")
    defer RemoveAll(io.NoCancel(), dir) else {}
    p := try TestJoinPath(a, dir, "output")
    var buf: [4]u8 = [0; 4]
    CheckAtomicPublished(CommitStage(a, io, p, mut buf, "the first").CommitNew())
    CommitRefusedExists(CommitStage(a, io, p, mut buf, "the second").CommitNew())
    Assert(try ReadText(a, io, p) == "the first")
    Assert(CommitOnly(a, io, dir, "output"))
}

test "CommitIf checks once, with the new file whole and closed, and replaces only what the check allows" (sys: &System) {
    io := sys.io
    a := sys.arena
    dir := try TestMakeTempDir(a, io, "mk-commit-")
    defer RemoveAll(io.NoCancel(), dir) else {}
    p := try TestJoinPath(a, dir, "output")
    try WriteAll(io, p, b"old")
    var buf: [4]u8 = [0; 4]
    var calls := 0
    stage := CommitStage(a, io, p, mut buf, "a new content")
    temp := a.Fmt("{t}", (t: stage.TempPath())).Must()
    r := stage.CommitIf(fn(): Error!bool {
        calls += 1
        Assert(ReadText(a, io, temp).Must() == "a new content")
        return ReadText(a, io, p).Must() == "old"
    })
    CheckAtomicPublished(r.Must())
    Assert(calls == 1 && try ReadText(a, io, p) == "a new content")
    no := CommitStage(a, io, p, mut buf, "unwanted").CommitIf(fn(): Error!bool {
        return ReadText(a, io, p).Must() == "old"
    })
    Assert(no.IsNone())
    failed := CommitStage(a, io, p, mut buf, "unwanted").CommitIf(fn(): Error!bool {
        fail Exists
    })
    CommitRefusedExists(failed.Must())
    Assert(try ReadText(a, io, p) == "a new content")
    Assert(CommitOnly(a, io, dir, "output"))
}

// CommitOwner takes the name with CommitNew, finds its own bytes there for as
// long as it looks, and removes it, CommitRounds times.
CommitOwner(
    io: Io,
    heap: &Heap,
    dir: str,
    p: str,
    id: i64,
    owners: &atomic.AtomicInt,
    won: &atomic.AtomicInt,
    lost: &atomic.AtomicInt,
) {
    var a := Arena.New(heap).Must()
    defer a.Free()
    var buf: [16]u8 = [0; 16]
    for round in 0..CommitRounds {
        a.Reset()
        text := a.Fmt("writer {id} in round {round}", (id, round)).Must()
        match CommitStage(&a, io, p, mut buf, text).CommitNew() {
            .Published {
                Assert(owners.Add(1) == 1)
                for _ in 0..3 {
                    Assert(ReadText(&a, io, p).Must() == text)
                }
                Assert(owners.Add(-1) == 0)
                Remove(io, p).Must()
                _ = won.Add(1)
            }
            .Failed(cause) {
                name := TfsName(&a, cause)
                // Windows answers Denied while the owner's removal of the
                // name is under way.
                Assert(name == "Exists" || (Target.os == core.Os.Windows && name == "Denied"))
                _ = lost.Add(1)
            }
            .Unconfirmed(..) { Assert(false) }
        }
    }
}

test "CommitNew against writers in a loop never replaces a content and gives a name to one of them" (sys: &System) {
    io := sys.io
    dir := try TestMakeTempDir(sys.arena, io, "mk-commit-")
    defer RemoveAll(io.NoCancel(), dir) else {}
    p := try TestJoinPath(sys.arena, dir, "output")
    owners := atomic.AtomicInt.New(0)
    won := atomic.AtomicInt.New(0)
    lost := atomic.AtomicInt.New(0)
    scope s := io.Scope() {
        for id in 0..CommitWriters {
            s.go CommitOwner(io, sys.heap, dir, p, id, &owners, &won, &lost)
        }
    }
    sys.Print("published {won}, refused {lost}\n", (won: won.Load(), lost: lost.Load())).Must()
    Assert(won.Load() > 0 && won.Load() + lost.Load() == CommitWriters * CommitRounds)
    var d := try Dir.Open(io, dir)
    defer d.Close()
    Assert((try d.Next(sys.arena, io)).IsNone())
}

// CommitAdder adds one to the number in the file, CommitRounds times it
// tries. Its check takes the lock beside the file and holds it until the
// rename is over, which closes the gap between the two.
CommitAdder(
    io: Io,
    heap: &Heap,
    p: str,
    lock: str,
    added: &atomic.AtomicInt,
    refused: &atomic.AtomicInt,
) {
    var a := Arena.New(heap).Must()
    defer a.Free()
    l := OpenWith(io, lock, ReadWrite).Must()
    var buf: [16]u8 = [0; 16]
    for _ in 0..CommitRounds {
        a.Reset()
        seen := CommitCount(&a, io, p)
        text := a.Fmt("{n}", (n: seen + 1)).Must()
        r := CommitStage(&a, io, p, mut buf, text).CommitIf(fn(): Error!bool {
            try l.Lock(io, LockMode.Exclusive)
            return CommitCount(&a, io, p) == seen
        })
        l.Unlock(io).Must()
        if done := r {
            CheckAtomicPublished(done)
            _ = added.Add(1)
        } else {
            _ = refused.Add(1)
        }
    }
    l.Close(io).Must()
}

CommitCount(a: &Arena, io: Io, p: str): i64 {
    return ReadText(a, io, p).Must().ParseInt().Must()
}

test "CommitIf with a lock in its check loses no update of writers in a loop" (sys: &System) {
    io := sys.io
    dir := try TestMakeTempDir(sys.arena, io, "mk-commit-")
    defer RemoveAll(io.NoCancel(), dir) else {}
    p := try TestJoinPath(sys.arena, dir, "count")
    lock := try TestJoinPath(sys.arena, dir, "lock")
    try WriteAll(io, p, b"0")
    try WriteAll(io, lock, b"")
    added := atomic.AtomicInt.New(0)
    refused := atomic.AtomicInt.New(0)
    scope s := io.Scope() {
        for _ in 0..CommitWriters {
            s.go CommitAdder(io, sys.heap, p, lock, &added, &refused)
        }
    }
    sys.Print(
        "added {added}, refused {refused}\n",
        (added: added.Load(), refused: refused.Load()),
    ).Must()
    Assert(added.Load() + refused.Load() == CommitWriters * CommitRounds)
    Assert(CommitCount(sys.arena, io, p) == added.Load())
    try Remove(io, lock)
    Assert(CommitOnly(sys.arena, io, dir, "count"))
}
