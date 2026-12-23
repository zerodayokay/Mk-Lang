// Why: removal walks a tree that an attacker built and with the rights of
// the user, so one followed link would reach the user's own files.
//
// What: RemoveDirectory over a locked, linked, deep and oddly named tree,
// over directories that shut out their owner, and over one that is in use,
// a profile whose folder holds such a directory, and a folder that lost its
// profile.
//
// How: this process plays the attacker. It owns what it makes, as a confined
// program of the same user does. It keeps a handle that can open a directory
// again when no other way is left. Each test asserts only after it has
// cleaned up. tests/programs/sandboxwindows does this from inside.

import c.windows
import src.confine.record
import std.fs
import std.raw
import std.simd

const Everything: u32 = 0x001F_01FF

// FILE_OPEN_BY_FILE_ID: the name is the number of a file.
const ByNumber: u32 = 0x2000
const Profile: str = "mk-sandbox-test-locked"

// A chain of this many directories with names of this length fits a path.
// Two of them do not.
const ChainLinks: int = 150
const LinkUnits: int = 200
const WideEntries: int = 600

// A tag of no vendor whose directory may hold entries.
const AnyTag: u32 = 0x1000_1234
const ReparseUnits: int = 512

type TestError = record.Error | fs.Error | Canceled

// Maker makes entries. Of its access lists, list admits this user, empty
// admits nobody but lets the owner change it, and shut shuts out the owner
// as well.
struct Maker {
    entries: Entries
    list: uint
    shut: uint
    empty: uint
}

MakerOf(a: &Arena, io: Io): record.Error!Maker {
    user := try UserSid(a, io)
    return Maker(
        entries: try LoadEntries(io),
        list: try ParseDescriptor(a, io, try a.Fmt("D:P(A;OICI;FA;;;{user})", (user))),
        shut: try ParseDescriptor(a, io, "D:P(A;;RC;;;OW)"),
        empty: try ParseDescriptor(a, io, "D:P"),
    )
}

// At opens the directory path.
Maker.At(&self, a: &Arena, path: str): uint {
    (handle, status) := self.entries.At(a, &PlaceAt(path), Everything, OpenIt, 0).Must()
    Assert(status == 0)
    return handle
}

PlaceAt(path: str): record.Place from path {
    return record.Place(drive: path[0..3], below: path[3..])
}

Maker.Get(&self, parent: uint, name: []u16, kind: u32, how: u32): uint {
    (handle, status) := self.entries.Open(
        parent,
        name,
        Everything,
        kind | Synchronous,
        how,
        if how == CreateNew { self.list } else { 0 },
    )
    Assert(status == 0)
    return handle
}

Maker.Directory(&self, a: &Arena, parent: uint, name: str): uint {
    return self.Get(parent, Units(a, name), IsDirectory, CreateNew)
}

Units(a: &Arena, name: str): []u16 from a {
    wide := Wide(a, name).Must()
    return wide[0..wide.Len() - 1]
}

// File makes an empty file with an access list of its own.
Maker.File(&self, a: &Arena, parent: uint, name: str, access: uint) {
    file := self.Get(parent, Units(a, name), IsNotDirectory, CreateNew)
    Assert(SetAccess(file, access))
    CloseRaw(file)
}

// Lock puts a file into directory and gives both this access list.
Maker.Lock(&self, a: &Arena, directory: uint, access: uint) {
    self.File(a, directory, "inside", access)
    Assert(SetAccess(directory, access))
}

// Shut makes a directory with a file in it that this access list shuts, and
// gives a handle that can open it again. That is opened by number, since
// Windows moves no directory while something below it is open by name.
Maker.Shut(&self, a: &Arena, parent: uint, name: str, access: uint): uint {
    directory := self.Directory(a, parent, name)
    defer CloseRaw(directory)
    var about := Zero[windows.ByHandleFileInformation]()
    unsafe "kernel32; about is the record that the call fills" {
        Assert(windows.GetFileInformationByHandle(
            Address(directory),
            raw.OfMut(mut about),
        ) != 0)
    }
    number: [4]u16 = [
        Trunc[u16](about.n_file_index_low),
        Trunc[u16](about.n_file_index_low >> 16),
        Trunc[u16](about.n_file_index_high),
        Trunc[u16](about.n_file_index_high >> 16),
    ]
    (handle: key, status) := self.entries.Open(
        parent,
        &number,
        Cast[u32](windows.WriteDac),
        ByNumber,
        OpenIt,
        0,
    )
    Assert(status == 0)
    self.Lock(a, directory, access)
    return key
}

// Chain makes ChainLinks directories, each in the one before, below a new
// one called name, and gives the last.
Maker.Chain(&self, a: &Arena, parent: uint, name: str): uint {
    link: [LinkUnits]u16 = [110; LinkUnits]
    var at := self.Directory(a, parent, name)
    for _ in 0..ChainLinks {
        next := self.Get(at, link[..], IsDirectory, CreateNew)
        CloseRaw(at)
        at = next
    }
    return at
}

// Tagged makes a directory that is a reparse point and still holds entries.
// Windows' own removal of a profile fails at it.
Maker.Tagged(&self, a: &Arena, parent: uint, name: str) {
    tagged := self.Directory(a, parent, name)
    self.File(a, tagged, "inside", self.empty)
    CloseRaw(self.Directory(a, tagged, "below"))
    // The tag, the size of the data, a GUID and the data.
    units: [16]u16 = [
        Trunc[u16](AnyTag),
        Trunc[u16](AnyTag >> 16),
        8,
        0,
        1,
        2,
        3,
        4,
        5,
        6,
        7,
        8,
        9,
        10,
        11,
        12,
    ]
    Tag(tagged, &units)
    CloseRaw(tagged)
}

// Tag makes entry a reparse point.
Tag(entry: uint, units: []u16) {
    Assert(CanTag(entry, units))
}

// CanTag makes entry a reparse point, or gives false.
CanTag(entry: uint, units: []u16): bool {
    var got: u32 = 0
    unsafe "kernel32; units is a whole REPARSE_DATA_BUFFER" {
        return windows.DeviceIoControl(
            Address(entry),
            Cast[u32](windows.FsctlSetReparsePoint),
            raw.PtrCast[u16, void](raw.Data(units)),
            Cast[u32](units.Len() * 2),
            raw.Null[void](),
            0,
            raw.OfMut(mut got),
            raw.Null[windows.Overlapped](),
        ) != 0
    }
}

// Junction makes entry a junction to the directory path.
Junction(a: &Arena, entry: uint, path: str) {
    Tag(entry, JunctionTo(a, path))
}

// JunctionTo is the REPARSE_DATA_BUFFER of a junction to the directory path.
JunctionTo(a: &Arena, path: str): []u16 from a {
    target := Wide(a, a.Fmt("\\??\\{path}", (path)).Must()).Must()
    bytes := Cast[u16](target.Len() * 2)
    units := a.Slice[u16](8 + target.Len() + 1).Must()
    head: [8]u16 = [
        Trunc[u16](windows.IoReparseTagMountPoint),
        Trunc[u16](windows.IoReparseTagMountPoint >> 16),
        bytes + 10,
        0,
        0,
        bytes - 2,
        bytes,
        0,
    ]
    (mut units[0..8]).CopyFrom(&head)
    (mut units[8..8 + target.Len()]).CopyFrom(target)
    // The empty name to show.
    units[8 + target.Len()] = 0
    return units[..]
}

// Security is the owner and the access list of an open entry.
Security(entry: uint): [512]u8 {
    var bytes: [512]u8 = [0; 512]
    var got: u32 = 0
    unsafe "advapi32; the call writes at most bytes" {
        Assert(windows.GetKernelObjectSecurity(
            Address(entry),
            Cast[u32](windows.OwnerSecurityInformation | windows.DaclSecurityInformation),
            raw.PtrCast[u8, void](raw.DataMut(mut bytes)),
            512,
            raw.OfMut(mut got),
        ) != 0)
    }
    return bytes
}

// Kept is how many directories a removal leaves, or the negative code of its
// error.
Kept(a: &Arena, io: Io, dir: str): i64 {
    return i64(RemoveDirectory(a, io, dir) else e return Negative(e))
}

Negative(e: record.Error): i64 {
    return match e {
        record.Failed(code, ..) { -code }
        OutOfMemory { -1 }
    }
}

IsThere(io: Io, path: str): bool {
    _ = fs.Stat(io, path) else return false
    return true
}

// Alone takes the lock of one test and gives the path of its directory.
Alone(a: &Arena, io: Io, name: str): TestError!(dir: str, lock: fs.File) from a {
    dir := try a.Fmt("{t}\\{name}", (t: try fs.TempDir(a, io), name))
    var shared := fs.DefaultOptions
    shared.write = true
    shared.create = true
    lock := try fs.OpenWith(io, try a.Fmt("{dir}.lock", (dir)), shared)
    onerr lock.Abandon()
    try lock.Lock(io, fs.LockMode.Exclusive)
    return (dir, lock)
}

test "Sandbox removal takes locked, deep and odd entries and changes nothing behind a link" (sys: &System) {
    a := sys.arena
    io := sys.io
    (dir, lock) := Alone(a, io, "mk-sandbox-test-tree").Must()
    defer lock.Abandon()
    Assert(Kept(a, io, dir) == 0)
    tree := a.Fmt("{dir}\\tree", (dir)).Must()
    outside := a.Fmt("{dir}\\outside", (dir)).Must()
    kept := a.Fmt("{outside}\\kept.txt", (outside)).Must()
    fs.MakeDirAll(io, tree).Must()
    fs.MakeDirAll(io, outside).Must()
    fs.WriteAll(io, kept, b"kept").Must()

    m := MakerOf(a, io).Must()
    beyond := m.At(a, outside)
    root := m.At(a, tree)
    before := Security(beyond)

    locked := m.Directory(a, root, "locked")
    deeper := m.Directory(a, locked, "deeper")
    link := m.Directory(a, deeper, "link")
    Junction(a, link, outside)
    CloseRaw(link)
    m.Lock(a, deeper, m.empty)
    m.Lock(a, locked, m.empty)
    CloseRaw(deeper)
    CloseRaw(locked)
    direct := m.Directory(a, root, "direct")
    Junction(a, direct, outside)
    CloseRaw(direct)
    // A second name of the same file, whose read-only mark it shares.
    unsafe "kernel32; both names are terminated" {
        name := Wide(a, a.Fmt("{tree}\\hard", (tree)).Must()).Must()
        Assert(windows.CreateHardLinkW(
            raw.Data(name),
            raw.Data(Wide(a, kept).Must()),
            raw.Null[windows.SecurityAttributes](),
        ) != 0)
        Assert(windows.SetFileAttributesW(
            raw.Data(name),
            Cast[u32](windows.FileAttributeReadonly),
        ) != 0)
    }
    for name in ["dot.", "space ", "con", "nul.txt"] {
        m.File(a, root, name, m.empty)
        CloseRaw(m.Directory(a, root, a.Fmt("{name}.", (name)).Must()))
    }
    lone: [2]u16 = [0xD800, 0x61]
    CloseRaw(m.Get(root, &lone, IsDirectory, CreateNew))
    m.Tagged(a, root, "tagged")
    // More than one listing holds, half of it directories.
    wide := m.Directory(a, root, "wide")
    for i in 0..WideEntries {
        name := a.Fmt("{i:0100}", (i)).Must()
        if i % 2 == 0 {
            m.File(a, wide, name, m.empty)
        } else {
            CloseRaw(m.Directory(a, wide, name))
        }
    }
    CloseRaw(wide)
    // Two chains joined are too long for any path.
    bottom := m.Chain(a, root, "chain")
    CloseRaw(m.Chain(a, root, "more"))
    more := m.Get(root, Units(a, "more"), IsDirectory, OpenIt)
    Assert(m.entries.Move(more, bottom, 0) == 0)
    CloseRaw(more)
    CloseRaw(bottom)
    CloseRaw(root)

    left := Kept(a, io, tree)
    gone := !IsThere(io, tree)
    after := Security(beyond)
    text := fs.ReadText(a, io, kept).Must()
    attributes := Attributes(a, kept)
    CloseRaw(beyond)
    unsafe "kernel32; the name is terminated" {
        _ = windows.SetFileAttributesW(
            raw.Data(Wide(a, kept).Must()),
            Cast[u32](windows.FileAttributeNormal),
        )
    }
    fs.RemoveAll(io, outside).Must()
    Assert(left == 0 && gone)
    Assert(simd.Equal(&before, &after) && text == "kept")
    Assert(attributes & Cast[u32](windows.FileAttributeReadonly) != 0)
    Assert(Kept(a, io, dir) == 0)
}

Attributes(a: &Arena, path: str): u32 {
    unsafe "kernel32; the name is terminated" {
        return windows.GetFileAttributesW(raw.Data(Wide(a, path).Must()))
    }
}

test "Sandbox removal leaves only a directory that shuts out its owner" (sys: &System) {
    a := sys.arena
    io := sys.io
    (dir, lock) := Alone(a, io, "mk-sandbox-test-shut").Must()
    defer lock.Abandon()
    Assert(Kept(a, io, dir) == 0)
    fs.MakeDirAll(io, dir).Must()
    m := MakerOf(a, io).Must()
    root := m.At(a, dir)
    m.File(a, root, "file", m.empty)
    above := m.Directory(a, root, "above")
    // Nothing is in this one, so its parent's rights are enough.
    vacant := m.Directory(a, above, "vacant")
    Assert(SetAccess(vacant, m.shut))
    CloseRaw(vacant)
    shut := m.Shut(a, above, "shut", m.shut)
    // This one may be listed, but nothing in it may be deleted.
    user := UserSid(a, io).Must()
    read := ParseDescriptor(
        a,
        io,
        a.Fmt("D:P(A;;FR;;;{user})(A;;RC;;;OW)", (user)).Must(),
    ).Must()
    partly := m.Shut(a, above, "partly", read)
    CloseRaw(above)
    CloseRaw(root)

    first := Kept(a, io, dir)
    second := Kept(a, io, dir)
    // The one directory left holds the two under their numbers.
    names := if first == 0 { "" } else { Names(a, io, dir) }
    opened := SetAccess(shut, m.list) && SetAccess(partly, m.list)
    CloseRaw(shut)
    CloseRaw(partly)
    last := Kept(a, io, dir)
    Assert(opened && last == 0 && !IsThere(io, dir))
    // An elevated process that has its backup privilege enabled may open
    // everything.
    if first != 0 {
        Assert(first == 2 && second == 2)
        Assert(names.StartsWith("mk-") && names.Len() == NameUnits + 1)
    }
}

// Names joins the names in the directory path, each with a comma behind it.
Names(a: &Arena, io: Io, path: str): str from a {
    var names := ""
    var listing := fs.Dir.Open(io, path).Must()
    defer listing.Close()
    for entry := listing.Next(a, io).Must() {
        names = a.Fmt("{names}{name},", (names, name: entry.name.Str().Must())).Must()
    }
    return names
}

test "Sandbox removal fails while an entry is in use, and works later" (sys: &System) {
    a := sys.arena
    io := sys.io
    (dir, lock) := Alone(a, io, "mk-sandbox-test-used").Must()
    defer lock.Abandon()
    Assert(Kept(a, io, dir) == 0)
    fs.MakeDirAll(io, dir).Must()
    m := MakerOf(a, io).Must()
    root := m.At(a, dir)
    outer := m.Directory(a, root, "outer")
    inner := m.Directory(a, outer, "inner")
    CloseRaw(outer)
    CloseRaw(root)
    early := Kept(a, io, dir)
    CloseRaw(inner)
    late := Kept(a, io, dir)
    Assert(early == -5)
    Assert(late == 0 && !IsThere(io, dir))
}

test "Sandbox profiles register again over a directory that shuts out its owner" (sys: &System) {
    a := sys.arena
    io := sys.io
    (dir: _, lock) := Alone(a, io, Profile).Must()
    defer lock.Abandon()
    _ = Unregister(a, io, Profile).Must()
    sid := Register(a, io, Profile).Must()
    folder := (WholeFolder(a, io, Profile, sid).Must() else { Panic("no folder") })
    m := MakerOf(a, io).Must()
    part := m.At(a, a.Fmt("{folder}\\AC", (folder)).Must())
    shut := m.Shut(a, part, "shut", m.shut)
    CloseRaw(part)

    left := i64(Unregister(a, io, Profile) else { -1 })
    again := Register(a, io, Profile) else { "" }
    found := IsThere(io, a.Fmt("{folder}\\AC\\shut", (folder)).Must())
    fresh := IsThere(io, a.Fmt("{folder}\\AC", (folder)).Must())
    opened := SetAccess(shut, m.list)
    CloseRaw(shut)
    last := Unregister(a, io, Profile) else { -1 }
    // Windows removes even this one for an elevated process.
    Assert(left == 0 || left == 1)
    Assert(again == sid && fresh && !found)
    Assert(opened && last == 0 && !IsThere(io, folder))
}

test "Sandbox profiles are removed when Windows left only their folder" (sys: &System) {
    a := sys.arena
    io := sys.io
    (dir: _, lock) := Alone(a, io, Profile).Must()
    defer lock.Abandon()
    _ = Unregister(a, io, Profile).Must()
    sid := Register(a, io, Profile).Must()
    folder := (WholeFolder(a, io, Profile, sid).Must() else { Panic("no folder") })
    m := MakerOf(a, io).Must()
    part := m.At(a, a.Fmt("{folder}\\AC", (folder)).Must())
    m.Tagged(a, part, "tagged")
    CloseRaw(part)

    var refused := false
    DeleteProfile(a, io, Profile) else { refused = true }
    // The profile is gone by now, and its folder is not.
    lost := (WholeFolder(a, io, Profile, sid) else { some("") }).IsNone()
    stayed := IsThere(io, folder)
    left := Unregister(a, io, Profile) else { -1 }
    gone := !IsThere(io, folder)
    Assert(refused && lost && stayed)
    Assert(left == 0 && gone)
}
