// Why: a private directory is worth its name only if what is made inside is
// closed too, and an answer about who reaches a path only if it says Others
// whenever others do.
//
// What: Native tests of MakePrivateDir, ReachOf, OwnerOf and HeldDir.
//
// How: Whether others may move the directory for temporary files is this
// machine's business, so what a path in it is allowed to answer is taken from
// a first private directory: Private or Movable, never Others.

import std.core

PrivateReach(a: &Arena, io: Io, p: str): str {
    r := ReachOf(io, p) else e return TfsName(a, e)
    return ReachName(r)
}

ReachName(r: Reach): str {
    return match r {
        .Private { "private" }
        .Movable { "movable" }
        .Others { "others" }
        .Unknown { "unknown" }
    }
}

PrivateOwner(a: &Arena, io: Io, p: str): str {
    r := OwnerOf(io, p) else e return TfsName(a, e)
    return OwnerName(r)
}

OwnerName(r: Owner): str {
    return match r {
        .Own { "own" }
        .Another { "another" }
        .Unknown { "unknown" }
    }
}

test "MakePrivateDir closes a directory and everything made inside, and leaves what is there" (sys: &System) {
    io := sys.io
    a := sys.arena
    dir := try TestMakeTempDir(a, io, "mk-private-")
    defer RemoveAll(io.NoCancel(), dir) else {}
    mine := try TestJoinPath(a, dir, "mine")
    try MakePrivateDir(io, mine)
    closed := PrivateReach(a, io, mine)
    Assert(closed == "private" || closed == "movable")
    Assert(PrivateOwner(a, io, mine) == "own")
    // The system's directories are nobody else's.
    system := if Target.os == core.Os.Windows { "C:/Windows/System32" } else { "/" }
    Assert(PrivateOwner(a, io, system) == "own" || PrivateOwner(a, io, system) == "NotFound")
    // Taken by a directory and by a file, and no directory to make it in.
    Assert(CommitName(a, MakePrivateDir(io, mine)) == "Exists")
    file := try TestJoinPath(a, mine, "file")
    try WriteAll(io, file, b"kept")
    Assert(CommitName(a, MakePrivateDir(io, file)) == "Exists")
    Assert(try ReadText(a, io, file) == "kept")
    Assert(CommitName(a, MakePrivateDir(io, try TestJoinPath(a, dir, "none/x"))) == "NotFound")
    Assert(CommitName(a, MakePrivateDir(io, "a\u{0}b")) == "InvalidPath")
    Assert(PrivateReach(a, io, try TestJoinPath(a, mine, "none")) == "NotFound")
    // Every way to get a file there: made, replaced by a temporary file and
    // renamed inside, in a directory made plainly.
    try WriteAtomic(a, io, file, b"again")
    Assert(PrivateReach(a, io, file) == closed)
    sub := try TestJoinPath(a, mine, "sub")
    try MakeDir(io, sub)
    Assert(PrivateReach(a, io, sub) == closed)
    inner := try TestJoinPath(a, sub, "inner")
    try WriteAll(io, inner, b"1")
    Assert(PrivateReach(a, io, inner) == closed)
    moved := try TestJoinPath(a, sub, "moved")
    try Rename(io, inner, moved)
    Assert(PrivateReach(a, io, moved) == closed)
    // The user may still read, list and remove it all.
    Assert(try ReadText(a, io, moved) == "1")
    try RemoveAll(io, mine)
    Assert(PrivateReach(a, io, mine) == "NotFound" && PrivateOwner(a, io, mine) == "NotFound")
}

// HeldFails is the name of the error for holding p, made or found, "" when it
// works.
HeldFails(a: &Arena, io: Io, p: str, made: bool): str {
    d := if made { HeldDir.MakePrivate(io, p) } else { HeldDir.Open(io, p) } else e return TfsName(
        a,
        e,
    )
    d.Close()
    return ""
}

HeldPath(a: &Arena, io: Io, p: str): Error|OutOfMemory!str from a {
    d := try HeldDir.Open(io, p)
    defer d.Close()
    return try d.Path(a, io)
}

FileOwner(io: Io, p: str): Error!str {
    f := try Open(io, p)
    defer f.Abandon()
    return OwnerName(try f.Owner(io))
}

// HeldWork makes the directory mine in dir, holds it and works in it.
HeldWork(a: &Arena, io: Io, dir: str, mine: str): Error|OutOfMemory!void {
    d := try HeldDir.MakePrivate(io, mine)
    defer d.Close()
    at := try d.Path(a, io)
    Assert(at == try RealPath(a, io, mine))
    reach := ReachName(try d.Reach(io))
    Assert(reach == PrivateReach(a, io, mine) && (reach == "private" || reach == "movable"))
    Assert(OwnerName(try d.Owner(io)) == "own")
    // What is inside changes as ever, and it can be held twice.
    file := try TestJoinPath(a, mine, "file")
    try WriteAll(io, file, b"1")
    try WriteAtomic(a, io, file, b"2")
    Assert(try FileOwner(io, file) == "own")
    sub := try TestJoinPath(a, mine, "sub")
    try MakeDir(io, sub)
    try Rename(io, sub, try TestJoinPath(a, mine, "sub2"))
    Assert(try HeldPath(a, io, try a.Fmt("{mine}/sub2/..", (mine))) == at)
    // On Windows neither it nor the directory above can move. Elsewhere the
    // answers go with it.
    other := try TestJoinPath(a, dir, "other")
    if Target.os == core.Os.Windows {
        Assert(CommitName(a, Rename(io, mine, other)) == "Denied")
        Assert(CommitName(a, Rename(io, dir, try a.Fmt("{dir}-2", (dir)))) == "Denied")
        Assert(CommitName(a, RemoveAll(io, mine)) == "Denied")
        try WriteAll(io, file, b"2")
        return
    }
    try Rename(io, mine, other)
    try MakeDir(io, mine)
    Assert(try d.Path(a, io) == other)
    Assert(OwnerName(try d.Owner(io)) == "own")
    try Remove(io, mine)
    try Rename(io, other, mine)
    if Target.os == core.Os.Linux {
        gone := try TestJoinPath(a, mine, "gone")
        g := try HeldDir.MakePrivate(io, gone)
        defer g.Close()
        try Remove(io, gone)
        _ = g.Path(a, io) else e {
            Assert(TfsName(a, e) == "NotFound")
            return
        }
        Assert(false)
    }
}

test "HeldDir answers for the directory it opened, wherever that is" (sys: &System) {
    io := sys.io
    a := sys.arena
    dir := try RealPath(a, io, try TestMakeTempDir(a, io, "mk-held-"))
    defer RemoveAll(io.NoCancel(), dir) else {}
    mine := try TestJoinPath(a, dir, "mine")
    file := try TestJoinPath(a, mine, "file")
    try HeldWork(a, io, dir, mine)
    // After Close it moves again.
    other := try TestJoinPath(a, dir, "other")
    try Rename(io, mine, other)
    try Rename(io, other, mine)
    // What cannot be held.
    Assert(HeldFails(a, io, file, false) == "NotDirectory")
    Assert(HeldFails(a, io, try TestJoinPath(a, dir, "none"), false) == "NotFound")
    Assert(HeldFails(a, io, "a\u{0}b", false) == "InvalidPath")
    Assert(HeldFails(a, io, mine, true) == "Exists" && HeldFails(a, io, file, true) == "Exists")
    Assert(try ReadText(a, io, file) == "2")
    Assert(HeldFails(a, io, try TestJoinPath(a, dir, "none/x"), true) == "NotFound")
    Assert(HeldFails(a, io, "a\u{0}b", true) == "InvalidPath")
    // A separator behind the name, and a path that Windows calls long.
    Assert(HeldFails(a, io, try a.Fmt("{dir}/slash/", (dir)), true) == "")
    Assert((try Stat(io, try TestJoinPath(a, dir, "slash"))).kind == Kind.Dir)
    var deep := dir
    for _ in 0..4 {
        deep = try TestJoinPath(
            a,
            deep,
            "a-name-of-eighty-letters-a-name-of-eighty-letters-a-name-of-eighty-letters-a-nam",
        )
        try MakePrivateDir(io, deep)
    }
    Assert(try HeldPath(a, io, deep) == try RealPath(a, io, deep))
}

test "HeldDir.Path and RealPath lead to the directory and not to one whose name Windows confuses with its" (sys: &System) {
    if Target.os != core.Os.Windows {
        return
    }
    io := sys.io
    a := sys.arena
    dir := try RealPath(a, io, try TestMakeTempDir(a, io, "mk-names-"))
    defer RemoveAll(io.NoCancel(), dir) else {}
    // Beside each stands x, closed and planted: where the plain path leads.
    planted := try a.Fmt("{dir}\\x", (dir))
    try MakePrivateDir(io, planted)
    try MakeDir(io, try a.Fmt("{planted}\\in", (planted)))
    try WriteAll(io, try a.Fmt("{planted}\\in\\file", (planted)), b"planted")
    for name in ["x.", "x..", "x ", "nul"] {
        up := try a.Fmt("\\\\?\\{dir}\\{name}", (dir, name))
        try MakeDir(io, up)
        p := try a.Fmt("{up}\\in", (up))
        d := try HeldDir.MakePrivate(io, p)
        defer d.Close()
        try WriteAll(io, try a.Fmt("{p}\\file", (p)), b"held")
        at := try d.Path(a, io)
        Assert(try ReadText(a, io, try a.Fmt("{at}\\file", (at))) == "held")
        Assert(at == try RealPath(a, io, p) && at == p)
        // Nothing is said about a directory above that could be the wrong one.
        Assert(ReachName(try d.Reach(io)) == "unknown" && PrivateReach(a, io, p) == "unknown")
        Assert(OwnerName((try d.Entry(io, "file")).owner) == "unknown")
    }
    // Newer versions of Windows take only the bare NUL for a device.
    for name in ["con", "aux.txt", "com1.x"] {
        up := try a.Fmt("\\\\?\\{dir}\\{name}", (dir, name))
        try MakeDir(io, up)
        try WriteAll(io, try a.Fmt("{up}\\file", (up)), name.AsBytes())
        at := try RealPath(a, io, up)
        Assert(try ReadText(a, io, try a.Fmt("{at}\\file", (at))) == name)
    }
    // Another spelling of a name never comes back: not a stream of the
    // directory, nor its short name on a drive that makes them.
    long := try a.Fmt("{dir}\\a long directory name", (dir))
    try MakeDir(io, long)
    Assert(try RealPath(a, io, try a.Fmt("{long}::$INDEX_ALLOCATION", (long))) == long)
    short := RealPath(a, io, try a.Fmt("{dir}\\ALONGD~1", (dir))) else { long }
    Assert(short == long)
    // Dots and spaces anywhere else are names like all others.
    for name in [".x", "x.y", "x y", " x"] {
        p := try a.Fmt("{dir}\\{name}", (dir, name))
        try MakeDir(io, p)
        Assert(try RealPath(a, io, p) == p)
    }
}

test "a private directory is not made where a link to nothing leads" (sys: &System) {
    io := sys.io
    a := sys.arena
    dir := try TestMakeTempDir(a, io, "mk-nothing-")
    defer RemoveAll(io.NoCancel(), dir) else {}
    link := try TestJoinPath(a, dir, "link")
    gone := try TestJoinPath(a, dir, "gone")
    // Windows has links for directories only, which need one to be made, and
    // lets not every account make them.
    try MakeDir(io, gone)
    Symlink(io, gone, link) else {
        return
    }
    try Remove(io, gone)
    Assert(HeldFails(a, io, link, true) == "Exists")
    Assert(CommitName(a, MakePrivateDir(io, link)) == "Exists")
    Assert(HeldFails(a, io, gone, false) == "NotFound")
}

// EntryText is what Entry says about name, or its error's name.
EntryText(a: &Arena, io: Io, d: &HeldDir, name: str): str {
    e := d.Entry(io, name) else e return TfsName(a, e)
    kind := match e.kind {
        .File { "file" }
        .Dir { "dir" }
        .Link { "link" }
        .Other { "other" }
    }
    return a.Fmt(
        "{kind} {o} {r} {n}",
        (kind, o: OwnerName(e.owner), r: ReachName(e.reach), n: e.names),
    ).Must()
}

test "HeldDir.Entry answers for an entry and not for what a link leads to" (sys: &System) {
    io := sys.io
    a := sys.arena
    dir := try TestMakeTempDir(a, io, "mk-entry-")
    defer RemoveAll(io.NoCancel(), dir) else {}
    mine := try TestJoinPath(a, dir, "mine")
    d := try HeldDir.MakePrivate(io, mine)
    defer d.Close()
    try WriteAll(io, try TestJoinPath(a, mine, "file"), b"1")
    try MakeDir(io, try TestJoinPath(a, mine, "sub"))
    own := try a.Fmt("own {r} 1", (r: PrivateReach(a, io, mine)))
    Assert(EntryText(a, io, &d, "file") == try a.Fmt("file {own}", (own)))
    Assert(EntryText(a, io, &d, "sub") == try a.Fmt("dir {own}", (own)))
    Assert(EntryText(a, io, &d, "none") == "NotFound")
    for name in ["", ".", "..", "sub/x", "a\u{0}b"] {
        Assert(EntryText(a, io, &d, name) == "InvalidPath")
    }
    if Target.os == core.Os.Windows {
        Assert(EntryText(a, io, &d, "sub\\x") == "InvalidPath")
        Assert(EntryText(a, io, &d, "file:x") == "InvalidPath")
        // Windows opens the file for the first two and a device for the last.
        for name in ["file.", "file ", "NUL"] {
            Assert(EntryText(a, io, &d, name) == "InvalidPath")
        }
    }
    // Windows lets not every account make links.
    for i, target in ["file", "sub", "nowhere", dir] {
        name := try a.Fmt("link{i}", (i))
        Symlink(io, target, try TestJoinPath(a, mine, name)) else {
            return
        }
        Assert(EntryText(a, io, &d, name) == try a.Fmt("link {own}", (own)))
    }
}

test "ReachOf and OwnerOf trust no mode of a file system without owners of its own" (sys: &System) {
    if Target.os != core.Os.Linux {
        return
    }
    // The system's file, mode 0o400 and of this user, in a directory that
    // nobody else can change.
    p := "/proc/self/environ"
    info := Stat(sys.io, p) else return
    Assert(info.permissions.mode & 0o077 == 0)
    Assert(PrivateReach(sys.arena, sys.io, p) == "unknown")
    Assert(PrivateOwner(sys.arena, sys.io, p) == "unknown")
}

test "ReachOf follows the mode of a path and of every directory above it" (sys: &System) {
    if Target.os == core.Os.Windows {
        return
    }
    io := sys.io
    a := sys.arena
    dir := try TestMakeTempDir(a, io, "mk-reach-")
    defer RemoveAll(io.NoCancel(), dir) else {}
    top := try TestJoinPath(a, dir, "top")
    try MakePrivateDir(io, top)
    Assert((try Stat(io, top)).permissions.mode & 0o777 == 0o700)
    sub := try TestJoinPath(a, top, "sub")
    file := try TestJoinPath(a, sub, "file")
    try MakeDir(io, sub)
    try WriteAll(io, file, b"1")
    try SetPermissions(io, file, Permissions(mode: 0o644))
    // Open rights below a closed directory reach nobody.
    try SetPermissions(io, sub, Permissions(mode: 0o777))
    Assert(PrivateReach(a, io, file) == PrivateReach(a, io, top))
    try SetPermissions(io, dir, Permissions(mode: 0o755))
    try SetPermissions(io, top, Permissions(mode: 0o755))
    closed := PrivateReach(a, io, dir) != "others"
    // A temporary directory below a closed one shows nothing of this.
    if closed {
        return
    }
    Assert(PrivateReach(a, io, file) == "others")
    try SetPermissions(io, file, Permissions(mode: 0o600))
    Assert(PrivateReach(a, io, file) == "movable")
    // In a sticky directory an entry is its owner's.
    try SetPermissions(io, sub, Permissions(mode: 0o1777))
    Assert(PrivateReach(
        a,
        io,
        file,
    ) == PrivateReach(a, io, top) || PrivateReach(a, io, file) == "private")
    try SetPermissions(io, sub, Permissions(mode: 0o755))
    try SetPermissions(io, top, Permissions(mode: 0o777))
    Assert(PrivateReach(a, io, file) == "movable")
}
