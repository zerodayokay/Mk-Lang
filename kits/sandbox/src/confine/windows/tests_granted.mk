// Why: a removal that trusts a path costs the user a directory, and a path
// can change its meaning between any two calls.
//
// What: RemoveGranted over what CreateDirectory made and over everything
// that only looks like it, by every way to reach it, while another thread
// puts links in place of entries and of the parent.
//
// How: each refused directory is compared with itself from before. The two
// races assert nothing about the calls that lost them, only that nothing
// behind a link changed and that a later removal works.

import c.windows
import src.confine.record
import std.atomic
import std.fs
import std.raw
import std.runtime
import std.simd
import std.time

const Someone: str = "S-1-15-2-1-2-3-4-5-6-7"
const ParentIsLink: str = "a parent of the directory is a link"
const IsLinkItself: str = "the directory is a link"
const NoDirectory: str = "the path does not name a directory"
const NotOurs: str = "the directory was not made by CreateDirectory"
const SwapRounds: int = 12
const ParentRounds: int = 150
const RenameTries: int = 5000
const Tick: time.Duration = time.Millis(1)

// Make is CreateDirectory for Someone, and Drop is RemoveGranted as text:
// "" for success, the reason of a refusal, or the code of a failure.
Make(a: &Arena, io: Io, path: str, modify: bool): str from a {
    CreateDirectory(a, io, &PlaceAt(path), Someone, modify) else e return Reason(a, e)
    return ""
}

Drop(a: &Arena, io: Io, path: str): str from a {
    left := RemoveGranted(a, io, &PlaceAt(path)) else e return Reason(a, e)
    return if left == 0 { "" } else { "left" }
}

Reason(a: &Arena, e: record.Error | record.Refused): str from a {
    return match e {
        record.Refused(reason) { reason }
        record.Failed(code, ..) { a.Fmt("{code}", (code)).Must() }
        OutOfMemory { "out of memory" }
    }
}

// Seen is what must not change: the access list and the names of a
// directory, and the access list, the attributes and the text of the file
// kept.txt in it.
struct Seen {
    access: [512]u8
    names: str
    file: [512]u8
    attributes: u32
    text: str
}

Look(a: &Arena, io: Io, m: &Maker, path: str): Seen from a {
    directory := m.At(a, path)
    defer CloseRaw(directory)
    // Windows gives nobody the right to write to a read-only file.
    (handle: file, status) := m.entries.Open(
        directory,
        Units(a, "kept.txt"),
        LookAccess,
        IsNotDirectory,
        OpenIt,
        0,
    )
    Assert(status == 0)
    defer CloseRaw(file)
    kept := a.Fmt("{path}\\kept.txt", (path)).Must()
    return Seen(
        access: Security(directory),
        names: Names(a, io, path),
        file: Security(file),
        attributes: Attributes(a, kept),
        text: fs.ReadText(a, io, kept).Must(),
    )
}

Seen.Same(&self, other: &Seen): bool {
    return simd.Equal(&self.access, &other.access) && self.names == other.names &&
        simd.Equal(&self.file, &other.file) &&
        self.attributes == other.attributes &&
        self.text == other.text
}

// Fill puts kept.txt into the directory path. It is read-only on request.
Fill(a: &Arena, io: Io, path: str, read_only: bool) {
    kept := a.Fmt("{path}\\kept.txt", (path)).Must()
    fs.WriteAll(io, kept, b"kept").Must()
    if read_only {
        SetAttributes(a, kept, Cast[u32](windows.FileAttributeReadonly))
    }
}

SetAttributes(a: &Arena, path: str, attributes: u32) {
    unsafe "kernel32; the name is terminated" {
        Assert(windows.SetFileAttributesW(raw.Data(Wide(a, path).Must()), attributes) != 0)
    }
}

// ShortPath is path with the short name that Windows made for each part.
ShortPath(a: &Arena, path: str): str from a {
    var units: [1024]u16 = [0; 1024]
    unsafe "kernel32; the name is terminated and the call writes at most units" {
        n := windows.GetShortPathNameW(
            raw.Data(Wide(a, path).Must()),
            raw.DataMut(mut units),
            1024,
        )
        Assert(n > 0 && n < 1024)
        return TextAt(a, raw.Data(&units)).Must()
    }
}

test "Sandbox directories are removed by every spelling of their path" (sys: &System) {
    a := sys.arena
    io := sys.io
    (dir, lock) := Alone(a, io, "mk-sandbox-test-spelling").Must()
    defer lock.Abandon()
    Assert(Kept(a, io, dir) == 0)
    fs.MakeDirAll(io, dir).Must()
    path := a.Fmt("{dir}\\a granted directory", (dir)).Must()
    var good := Drop(a, io, path) == ""
    for modify in [false, true] {
        for way in 0..3 {
            good = good && Make(a, io, path, modify) == ""
            good = good && Make(a, io, path, modify) == "183"
            Fill(a, io, path, true)
            spelled := if way == 0 {
                path
            } else if way == 1 {
                ShortPath(a, path)
            } else {
                path.ToUpper(a).Must()
            }
            good = good && Drop(a, io, spelled) == "" && !IsThere(io, path)
        }
    }
    left := Kept(a, io, dir)
    Assert(good && left == 0)
}

test "Sandbox removal refuses what CreateDirectory did not make and changes nothing" (sys: &System) {
    a := sys.arena
    io := sys.io
    (dir, lock) := Alone(a, io, "mk-sandbox-test-refused").Must()
    defer lock.Abandon()
    Assert(Kept(a, io, dir) == 0)
    fs.MakeDirAll(io, dir).Must()
    m := MakerOf(a, io).Must()
    base := m.At(a, dir)
    user := UserSid(a, io).Must()
    own := a.Fmt("(A;OICI;FA;;;{user})", (user)).Must()
    system := "(A;OICI;FA;;;SY)"
    read := a.Fmt("(A;OICI;0x1200a9;;;{Someone})", (Someone)).Must()
    var wrong := false

    // Each list differs from a granted one in one thing.
    lists: [10]str = [
        "D:",
        a.Fmt("D:{own}{system}{read}", (own, system, read)).Must(),
        a.Fmt("D:P{own}{system}", (own, system)).Must(),
        a.Fmt("D:P{own}{system}(A;OICI;0x1200a9;;;AC)", (own, system)).Must(),
        a.Fmt("D:P{own}{system}(A;OICI;0x1200a9;;;S-1-15-2-2)", (own, system)).Must(),
        a.Fmt("D:P{own}{system}(A;OICI;0x1200a9;;;S-1-15-3-1-2-3-4-5-6-7-8)", (own, system)).Must(),
        a.Fmt("D:P{own}{system}(A;OICI;FA;;;{Someone})", (own, system, Someone)).Must(),
        a.Fmt("D:P{own}{system}(A;OICI;FR;;;WD){read}", (own, system, read)).Must(),
        a.Fmt("D:P{own}{system}(A;OICI;0x1200a9;;;{Someone}-8){read}", (own, system, Someone, read)).Must(),
        a.Fmt("D:P(A;OICI;FA;;;WD){system}{read}", (system, read)).Must(),
    ]
    for i, list in lists {
        path := a.Fmt("{dir}\\list{i}", (dir, i)).Must()
        if list == "D:" {
            fs.MakeDirAll(io, path).Must()
        } else {
            access := ParseDescriptor(a, io, list).Must()
            (handle, status) := m.entries.At(
                a,
                &PlaceAt(path),
                LookAccess,
                CreateNew,
                access,
            ).Must()
            Assert(status == 0)
            CloseRaw(handle)
        }
        Fill(a, io, path, true)
        before := Look(a, io, &m, path)
        for spelled in [path, ShortPath(a, path)] {
            if Drop(a, io, spelled) != NotOurs {
                wrong = true
                sys.Print("list {i} is taken\n", (i)).Must()
            }
        }
        if !before.Same(&Look(a, io, &m, path)) {
            wrong = true
            sys.Print("list {i} changed\n", (i)).Must()
        }
    }

    // A granted directory, and the ways to it that lead through a link.
    inner := a.Fmt("{dir}\\inner", (dir)).Must()
    granted := a.Fmt("{inner}\\granted", (inner)).Must()
    fs.MakeDirAll(io, inner).Must()
    Assert(Make(a, io, granted, true) == "")
    Fill(a, io, granted, false)
    before := Look(a, io, &m, granted)
    for symbolic in [false, true] {
        if !LinkAt(a, &m, base, "way", inner, symbolic) {
            continue
        }
        Assert(LinkAt(a, &m, base, "end", granted, symbolic))
        way := a.Fmt("{dir}\\way", (dir)).Must()
        through := Drop(a, io, a.Fmt("{way}\\granted", (way)).Must())
        beyond := Drop(a, io, a.Fmt("{way}\\nothing", (way)).Must())
        made := Make(a, io, a.Fmt("{way}\\made", (way)).Must(), true)
        itself := Drop(a, io, a.Fmt("{dir}\\end", (dir)).Must())
        for reason in [through, beyond, made] {
            wrong = wrong || reason != ParentIsLink
        }
        // What the refusal asks for: the path behind the link.
        real := a.Fmt("{p}\\made", (p: fs.RealPath(a, io, way).Must())).Must()
        wrong = wrong || Make(a, io, real, true) != "" || Drop(a, io, real) != ""
        wrong = wrong || itself != IsLinkItself || !IsThere(io, a.Fmt("{dir}\\end", (dir)).Must())
        for name in ["way", "end"] {
            link := m.Get(base, Units(a, name), IsDirectory, OpenIt)
            Assert(Dispose(link) == 0)
            CloseRaw(link)
        }
    }
    // A program can make a link of its own Modify directory while that is
    // empty. The link still has the list that CreateDirectory gave.
    turned := a.Fmt("{dir}\\turned", (dir)).Must()
    Assert(Make(a, io, turned, true) == "")
    entry := m.At(a, turned)
    Junction(a, entry, granted)
    CloseRaw(entry)
    wrong = wrong || Drop(a, io, turned) != IsLinkItself
    fs.Remove(io, turned).Must()
    wrong = wrong || IsThere(io, turned)

    file := a.Fmt("{granted}\\kept.txt", (granted)).Must()
    wrong = wrong || Drop(a, io, file) != NoDirectory
    wrong = wrong || Drop(a, io, a.Fmt("{file}\\below", (file)).Must()) != ""
    wrong = wrong || !before.Same(&Look(a, io, &m, granted))
    wrong = wrong || Drop(a, io, granted) != "" || IsThere(io, granted)
    CloseRaw(base)
    left := Kept(a, io, dir)
    Assert(!wrong && left == 0)
}

// LinkAt makes a junction or a symbolic link to the directory path. Windows
// may keep the second from a user who is not elevated.
LinkAt(a: &Arena, m: &Maker, parent: uint, name: str, path: str, symbolic: bool): bool {
    entry := m.Directory(a, parent, name)
    defer CloseRaw(entry)
    if !symbolic {
        Junction(a, entry, path)
        return true
    }
    target := Units(a, a.Fmt("\\??\\{path}", (path)).Must())
    var units: [ReparseUnits]u16 = [0; ReparseUnits]
    bytes := Cast[u16](target.Len() * 2)
    head: [10]u16 = [
        Trunc[u16](windows.IoReparseTagSymlink),
        Trunc[u16](windows.IoReparseTagSymlink >> 16),
        bytes + 12,
        0,
        0,
        bytes,
        0,
        bytes,
        0,
        0,
    ]
    (mut units[0..10]).CopyFrom(&head)
    (mut units[10..10 + target.Len()]).CopyFrom(target)
    if !CanTag(entry, units[0..10 + target.Len()]) {
        Assert(Dispose(entry) == 0)
        return false
    }
    return true
}

// Swapper is a thread that changes the tree while another one removes it.
// link is a junction to a directory that must not change.
struct Swapper {
    entries: Entries
    access: uint
    base: uint
    link: []u16
    stop: atomic.AtomicBool
    swaps: atomic.AtomicInt
}

// Start runs body on a thread of the pool until Stop.
Swapper.Run(&self, io: Io, body: fn(uint): uint) {
    unsafe "the swapper outlives the scope that waits for this task" {
        _ = runtime.Blocking(io.NoCancel(), raw.Addr(raw.Of(self)), body) else { 0 }
    }
}

// Try opens an entry with every right, or gives 0.
Swapper.Try(&self, parent: uint, name: []u16, kind: u32, how: u32): uint {
    return self.entries.Open(
        parent,
        name,
        Everything,
        kind | Synchronous,
        how,
        if how == CreateNew { self.access } else { 0 },
    ).handle
}

SwapEntries(swapper: uint): uint {
    unsafe "swapper is the address of a live Swapper" {
        s := &*raw.FromAddr[Swapper](swapper)
        for !s.stop.Load() {
            s.SwapEntry()
        }
    }
    return swapper
}

// SwapEntry makes a directory with the same names in it as the target of
// the link, empties it, and makes the link of the very same directory.
Swapper.SwapEntry(&self) {
    var entry := self.Try(self.base, &[101], IsDirectory, CreateNew)
    if entry == 0 {
        entry = self.Try(self.base, &[101], IsDirectory, OpenIt)
    }
    if entry == 0 {
        return
    }
    defer CloseRaw(entry)
    for kind in [IsDirectory, IsNotDirectory] {
        name: [1]u16 = [if kind == IsDirectory { 100 } else { 120 }]
        CloseTried(self.Try(entry, &name, kind, CreateNew))
    }
    for kind in [IsDirectory, IsNotDirectory] {
        name: [1]u16 = [if kind == IsDirectory { 100 } else { 120 }]
        inside := self.Try(entry, &name, kind, OpenIt)
        if inside != 0 {
            _ = Dispose(inside)
        }
        CloseTried(inside)
    }
    if CanTag(entry, self.link) {
        _ = self.swaps.Add(1)
    }
    _ = Dispose(entry)
}

CloseTried(handle: uint) {
    if handle != 0 {
        CloseRaw(handle)
    }
}

test "Sandbox removal follows no link that a program puts in place of an entry meanwhile" (sys: &System) {
    a := sys.arena
    io := sys.io
    (dir, lock) := Alone(a, io, "mk-sandbox-test-swap").Must()
    defer lock.Abandon()
    Assert(Kept(a, io, dir) == 0)
    outside := a.Fmt("{dir}\\outside", (dir)).Must()
    fs.MakeDirAll(io, a.Fmt("{outside}\\d", (outside)).Must()).Must()
    fs.WriteAll(io, a.Fmt("{outside}\\x", (outside)).Must(), b"kept").Must()
    fs.WriteAll(io, a.Fmt("{outside}\\d\\x", (outside)).Must(), b"kept").Must()
    Fill(a, io, outside, false)
    m := MakerOf(a, io).Must()
    before := Look(a, io, &m, outside)
    granted := a.Fmt("{dir}\\granted", (dir)).Must()
    var swaps: i64 = 0
    var removed := true
    for _ in 0..SwapRounds {
        Assert(Make(a, io, granted, true) == "")
        swapper := Swapper(
            entries: LoadEntries(io).Must(),
            access: m.list,
            base: m.At(a, granted),
            link: JunctionTo(a, outside),
            stop: atomic.AtomicBool.New(false),
            swaps: atomic.AtomicInt.New(0),
        )
        scope s := io.Scope() {
            s.go swapper.Run(io, SwapEntries)
            for swapper.swaps.Load() == 0 {
                io.Sleep(Tick) else break
            }
            // It may lose against the swaps, but only by an error.
            _ = Drop(a, io, granted)
            swapper.stop.Store(true)
        }
        swaps += swapper.swaps.Load()
        CloseRaw(swapper.base)
        removed = removed && Drop(a, io, granted) == "" && !IsThere(io, granted)
    }
    same := before.Same(&Look(a, io, &m, outside)) &&
        IsThere(io, a.Fmt("{outside}\\d\\x", (outside)).Must())
    left := Kept(a, io, dir)
    Assert(swaps >= i64(SwapRounds) && removed && same && left == 0)
}

SwapParents(swapper: uint): uint {
    unsafe "swapper is the address of a live Swapper" {
        s := &*raw.FromAddr[Swapper](swapper)
        for !s.stop.Load() {
            s.SwapParent()
        }
    }
    return swapper
}

// SwapParent renames the directory 0 to 1, puts the link 2 in its place, and
// undoes both.
Swapper.SwapParent(&self) {
    if !self.Rename(48, 1, 1) {
        return
    }
    if self.Rename(50, 0, 1) {
        _ = self.swaps.Add(1)
        Assert(self.Rename(48, 2, RenameTries))
    }
    Assert(self.Rename(49, 0, RenameTries))
}

// Rename gives the entry with this one digit for a name another number. That
// can fail for a moment while something below the entry is open.
Swapper.Rename(&self, digit: u16, to: int, tries: int): bool {
    name: [1]u16 = [digit]
    for _ in 0..tries {
        entry := self.Try(self.base, &name, IsDirectory, OpenIt)
        moved := entry != 0 && self.entries.Move(entry, self.base, to) == 0
        CloseTried(entry)
        if moved {
            return true
        }
        unsafe "kernel32; this is a thread of the blocking pool" {
            windows.Sleep(1)
        }
    }
    return false
}

test "Sandbox removal takes no directory from a parent that was replaced" (sys: &System) {
    a := sys.arena
    io := sys.io
    (dir, lock) := Alone(a, io, "mk-sandbox-test-parent").Must()
    defer lock.Abandon()
    Assert(Kept(a, io, dir) == 0)
    // Both hold a granted directory, so only the way to it tells them apart.
    here := a.Fmt("{dir}\\0", (dir)).Must()
    path := a.Fmt("{here}\\granted", (here)).Must()
    outside := a.Fmt("{dir}\\outside", (dir)).Must()
    other := a.Fmt("{outside}\\granted", (outside)).Must()
    fs.MakeDirAll(io, here).Must()
    fs.MakeDirAll(io, outside).Must()
    Assert(Make(a, io, path, true) == "" && Make(a, io, other, true) == "")
    Fill(a, io, other, false)
    m := MakerOf(a, io).Must()
    before := Look(a, io, &m, other)
    base := m.At(a, dir)
    swapper := Swapper(
        entries: LoadEntries(io).Must(),
        access: m.list,
        base,
        link: JunctionTo(a, outside),
        stop: atomic.AtomicBool.New(false),
        swaps: atomic.AtomicInt.New(0),
    )
    link := m.Directory(a, base, "2")
    Tag(link, swapper.link)
    CloseRaw(link)
    scope s := io.Scope() {
        s.go swapper.Run(io, SwapParents)
        for swapper.swaps.Load() == 0 {
            io.Sleep(Tick) else break
        }
        for _ in 0..ParentRounds {
            _ = Drop(a, io, path)
            _ = Make(a, io, path, true)
        }
        swapper.stop.Store(true)
    }
    swaps := swapper.swaps.Load()
    raced := before.Same(&Look(a, io, &m, other))
    back := Drop(a, io, path)

    // A real directory in place of the parent, with one of the same name.
    old := m.Get(base, &[48], IsDirectory, OpenIt)
    Assert(m.entries.Move(old, base, 1) == 0)
    CloseRaw(old)
    CloseRaw(base)
    fs.MakeDirAll(io, path).Must()
    Fill(a, io, path, true)
    ordinary := Look(a, io, &m, path)
    refused := Drop(a, io, path)
    same := ordinary.Same(&Look(a, io, &m, path))
    left := Kept(a, io, dir)
    Assert(swaps > 0 && raced && back == "")
    Assert(refused == NotOurs && same && left == 0)
}
