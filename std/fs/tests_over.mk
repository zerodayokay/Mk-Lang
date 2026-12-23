// Why: a commit that promises to destroy nothing unseen is worth its promise
// only while others are at the same name.
//
// What: Native tests of StagedFile.CommitOver: its outcomes, a stranger that
// saves at each moment, and writers that run in a loop.
//
// How: the check of a commit is the last moment before the files move, so it
// plays the stranger too. The writers in the loop keep a book: every content
// that was ever at the name is replaced knowingly once, or is left in a file.

import std.atomic
import std.core

const OverWriters: int = 4
const OverRounds: int = 100
const OverHeld: bool = Target.os == core.Os.Windows

// OverName is the outcome in one word, with its cause.
OverName(a: &Arena, r: OverResult): str from a {
    return match r {
        .Published { "Published" }
        .Unconfirmed(cause) { a.Fmt("Unconfirmed {c}", (c: TfsName(a, cause))).Must() }
        .Refused { "Refused" }
        .Failed(cause) { a.Fmt("Failed {c}", (c: TfsName(a, cause))).Must() }
        .Left(published, cause) {
            why := if c := cause { TfsName(a, c) } else { "refused" }
            a.Fmt("Left {published} {why}", (published, why)).Must()
        }
    }
}

// OverPlace is a directory with a file `output` that holds "old".
view struct OverPlace {
    a: &Arena
    io: Io
    dir: str
    path: str
    aside: str
}

OverPlace.New(sys: &System): Error|OutOfMemory!OverPlace from sys {
    a := sys.arena
    io := sys.io
    dir := try TestMakeTempDir(a, io, "mk-over-")
    path := try TestJoinPath(a, dir, "output")
    try WriteAll(io, path, b"old")
    return OverPlace(a, io, dir, path, aside: try TestJoinPath(a, dir, "output.earlier"))
}

OverPlace.Free(&self) {
    RemoveAll(self.io.NoCancel(), self.dir) else {}
}

// Holds: the directory has these files with these contents and no other.
OverPlace.Holds(&self, path: ?str, aside: ?str): bool {
    var want := 0
    if text := path {
        want += 1
        if ReadText(self.a, self.io, self.path).Must() != text {
            return false
        }
    }
    if text := aside {
        want += 1
        if ReadText(self.a, self.io, self.aside).Must() != text {
            return false
        }
    }
    var d := Dir.Open(self.io, self.dir).Must()
    defer d.Close()
    var seen := 0
    for (d.Next(self.a, self.io).Must()).IsSome() {
        seen += 1
    }
    return seen == want
}

OverPlace.Stage(&self, buf: mut []u8): StagedFile from self, buf {
    return CommitStage(self.a, self.io, self.path, buf, "new")
}

OverAlways(at: str): Error!bool {
    return true
}

test "CommitOver replaces what the check allows and changes nothing after a no or an error" (sys: &System) {
    o := try OverPlace.New(sys)
    defer o.Free()
    a := o.a
    io := o.io
    var buf: [2]u8 = [0; 2]
    var calls := 0
    no := o.Stage(mut buf).CommitOver(o.aside, fn(at: str): Error!bool {
        calls += 1
        Assert(at == o.path)
        return false
    })
    Assert(OverName(a, no) == "Refused" && calls == 1 && o.Holds(some("old"), none))
    failed := o.Stage(mut buf).CommitOver(o.aside, fn(at: str): Error!bool {
        fail NoSpace
    })
    Assert(OverName(a, failed) == "Failed NoSpace" && o.Holds(some("old"), none))
    calls = 0
    yes := o.Stage(mut buf).CommitOver(o.aside, fn(at: str): Error!bool {
        calls += 1
        return ReadText(a, io, at).Must() == "old"
    })
    Assert(OverName(a, yes) == "Published" && o.Holds(some("new"), none))
    Assert(calls == if OverHeld { 1 } else { 2 })
}

test "CommitOver needs a file at the path and nothing at the other name" (sys: &System) {
    o := try OverPlace.New(sys)
    defer o.Free()
    a := o.a
    io := o.io
    var buf: [2]u8 = [0; 2]
    try WriteAll(io, o.aside, b"mine")
    Assert(OverName(a, o.Stage(mut buf).CommitOver(o.aside, OverAlways)) == "Failed Exists")
    Assert(o.Holds(some("old"), some("mine")))
    try Remove(io, o.aside)
    try Remove(io, o.path)
    Assert(OverName(a, o.Stage(mut buf).CommitOver(o.aside, OverAlways)) == "Failed NotFound")
    Assert(o.Holds(none, none))
    try MakeDir(io, o.path)
    gone := OverName(a, o.Stage(mut buf).CommitOver(o.aside, OverAlways))
    if OverHeld {
        Assert(gone == "Failed IsDirectory" && (try Stat(io, o.path)).kind == Kind.Dir)
    }
}

test "CommitOver never touches the file behind a link" (sys: &System) {
    o := try OverPlace.New(sys)
    defer o.Free()
    a := o.a
    io := o.io
    var buf: [2]u8 = [0; 2]
    try Rename(io, o.path, o.aside)
    // Windows without the privilege to make links has nothing to test.
    Symlink(io, "output.earlier", o.path) else return
    other := try TestJoinPath(a, o.dir, "other")
    end := OverName(a, o.Stage(mut buf).CommitOver(other, OverAlways))
    kind := (try StatLink(io, o.path)).kind
    if OverHeld {
        Assert(end == "Failed Unsupported" && kind == Kind.Link)
    } else {
        Assert(end == "Published" && kind == Kind.File && o.Holds(some("new"), some("old")))
    }
    Assert(try ReadText(a, io, o.aside) == "old")
}

test "CommitOver on Windows keeps everybody from the earlier file while it is checked" (sys: &System) {
    if !OverHeld {
        return
    }
    o := try OverPlace.New(sys)
    defer o.Free()
    a := o.a
    io := o.io
    var buf: [2]u8 = [0; 2]
    other := try TestJoinPath(a, o.dir, "other")
    try WriteAll(io, other, b"stranger")
    r := o.Stage(mut buf).CommitOver(o.aside, fn(at: str): Error!bool {
        Assert(CommitName(a, WriteAll(io, at, b"late")) == "Denied")
        Assert(CommitName(a, Rename(io, other, at)) == "Denied")
        Assert(CommitName(a, Rename(io, at, o.aside)) == "Denied")
        Assert(CommitName(a, Remove(io, at)) == "Denied")
        return ReadText(a, io, at).Must() == "old"
    })
    try Remove(io, other)
    Assert(OverName(a, r) == "Published" && o.Holds(some("new"), none))
    // Somebody who writes it, and a file that may not be changed.
    f := try OpenWith(io, o.path, ReadWrite)
    Assert(OverName(a, o.Stage(mut buf).CommitOver(o.aside, OverAlways)) == "Failed Denied")
    f.Close(io).Must()
    try SetPermissions(io, o.path, Permissions(mode: 0o444))
    Assert(OverName(a, o.Stage(mut buf).CommitOver(o.aside, OverAlways)) == "Failed Denied")
    try SetPermissions(io, o.path, Permissions(mode: 0o644))
    Assert(o.Holds(some("new"), none))
}

test "CommitOver elsewhere keeps what a stranger saved after the check" (sys: &System) {
    if OverHeld {
        return
    }
    o := try OverPlace.New(sys)
    defer o.Free()
    a := o.a
    io := o.io
    var buf: [2]u8 = [0; 2]
    other := try TestJoinPath(a, o.dir, "other")
    var calls := 0
    r := o.Stage(mut buf).CommitOver(o.aside, fn(at: str): Error!bool {
        calls += 1
        is_old := ReadText(a, io, at).Must() == "old"
        if calls == 1 {
            WriteAll(io, other, b"stranger").Must()
            Rename(io, other, at).Must()
        }
        return is_old
    })
    Assert(OverName(a, r) == "Left true refused" && calls == 2)
    Assert(o.Holds(some("new"), some("stranger")))
}

// OverBook knows for each content who replaced it knowingly.
struct OverBook {
    // The number of commits that saw this content and deleted it.
    replaced: [401]atomic.AtomicInt
    // Whether this content was ever at the name.
    was_there: [401]atomic.AtomicInt
}

// OverRun replaces the file OverRounds times, each time by a number of its own,
// and only the number that it read before.
OverRun(io: Io, heap: &Heap, dir: str, p: str, id: int, book: &OverBook, left: &atomic.AtomicInt) {
    var a := Arena.New(heap).Must()
    defer a.Free()
    var buf: [16]u8 = [0; 16]
    for round in 0..OverRounds {
        a.Reset()
        // Between two renames of another writer the name is empty on Windows.
        seen := OverNumber(io, p) else continue
        mine := id * OverRounds + round + 1
        aside := a.Fmt("{dir}/left-{mine}", (dir, mine)).Must()
        stage := CommitStage(&a, io, p, mut buf, a.Fmt("{mine}", (mine)).Must())
        match stage.CommitOver(aside, fn(at: str): Error!bool {
            return (try OverNumber(io, at)) == seen
        }) {
            .Published {
                _ = book.was_there[mine].Add(1)
                Assert(book.replaced[seen].Add(1) == 1)
            }
            .Left(published, cause) {
                if !published || OverHeld {
                    Panic(OverName(&a, OverResult.Left(published, cause)))
                }
                _ = book.was_there[mine].Add(1)
                _ = left.Add(1)
            }
            .Refused | .Failed(..) {}
            .Unconfirmed(..) { Assert(false) }
        }
    }
}

OverNumber(io: Io, p: str): Error!int {
    var f := try Open(io, p)
    defer f.Abandon()
    var text: [16]u8 = [0; 16]
    n := try f.Read(io, mut text)
    return int(str.From(text[..n]).Must().ParseInt().Must())
}

test "CommitOver in a loop loses no content that a writer did not see" (sys: &System) {
    io := sys.io
    a := sys.arena
    dir := try TestMakeTempDir(a, io, "mk-over-")
    defer RemoveAll(io.NoCancel(), dir) else {}
    p := try TestJoinPath(a, dir, "count")
    try WriteAll(io, p, b"0")
    book := OverBook(..zero)
    _ = book.was_there[0].Add(1)
    left := atomic.AtomicInt.New(0)
    scope s := io.Scope() {
        for id in 0..OverWriters {
            s.go OverRun(io, sys.heap, dir, p, id, &book, &left)
        }
    }
    // What is still in a file, by its number.
    var d := try Dir.Open(io, dir)
    defer d.Close()
    var files := 0
    for e := try d.Next(a, io) {
        n := try OverNumber(io, try TestJoinPath(a, dir, e.name.Str().Must()))
        Assert(book.replaced[n].Add(1) == 1)
        files += 1
    }
    var replaced := 0
    for n in 0..401 {
        Assert(book.was_there[n].Load() == book.replaced[n].Load())
        replaced += int(book.replaced[n].Load())
    }
    Assert(files == int(left.Load()) + 1 && replaced > files)
    sys.Print(
        "replaced {replaced}, left {left}\n",
        (replaced: replaced - files, left: left.Load()),
    ).Must()
}
