// Why: a program that owns what it creates can make its directory hard to
// remove and plant ways out of it, and the parent has to clean up after it.
//
// What: Ruin and Swap, which a program runs over a directory that it may
// write to, Plant, with which the parent makes the links that Windows denied
// the program, and AccessOf, with which it sees that nothing else changed.
//
// How: some Windows machines let a confined program make a link and some do
// not. Ruin tries it, writes a line for each that is denied and goes on. All
// its other steps are allowed everywhere. A path starts with \\?\ so that it
// may be 32,767 characters long.

import c.windows
import std.raw

const LongName: int = 200
const LongDepth: int = 140
const JunctionTag: u32 = 0xA000_0003
const LooseTag: u32 = 0x1000_1234
const LinkUnits: int = 1024
const AccessBytes: int = 1024
const DescriptorBytes: int = 64
const DescriptorRevision: u32 = 1
const SidBytes: int = 72
const NoOne: []i32 = &[]
const AccessDenied: u32 = 5

// How a line about a denied link starts. The path follows after a bar.
const DeniedLink: str = "denied link"
const DeniedMark: str = "denied mark"

// Ruin fills dir with a directory that shuts everyone out and holds a link
// to target, a link to target of its own, a nest that no path is long
// enough for, and a directory with an entry that is itself a link of an
// unknown kind. It gives 0, or the number of the first step that failed. A
// link that Windows denies is no failure, but a line for Plant.
Ruin(sys: &System, dir: str, target: str): Failure!int {
    a := sys.arena
    locked := try a.Fmt("\\\\?\\{dir}\\locked", (dir))
    inside := try a.Fmt("{locked}\\inside", (locked))
    deepest := try a.Fmt("{inside}\\link", (inside))
    if !(try MakeOpen(a, locked)) || !(try MakeOpen(a, inside)) || !(try MakeOpen(a, deepest)) {
        return 1
    }
    direct := try a.Fmt("\\\\?\\{dir}\\link", (dir))
    if !(try Linked(sys, deepest, target)) || !(try MakeOpen(a, direct)) || !(try Linked(
        sys,
        direct,
        target,
    )) {
        return 2
    }
    if !(try ShutOut(a, inside)) || !(try ShutOut(a, locked)) {
        return 3
    }
    loose := try a.Fmt("\\\\?\\{dir}\\loose", (dir))
    if !(try MakeOpen(a, loose)) || !(try MakeOpen(a, try a.Fmt("{loose}\\entry", (loose)))) {
        return 4
    }
    marked := try MarkLoose(a, loose)
    if try IsDenied(a, loose, marked) {
        try sys.Print("{DeniedMark}|{loose}\n", (DeniedMark, loose))
    } else if marked != 0 {
        return 5
    }
    first := try Nest(a, try a.Fmt("\\\\?\\{dir}\\first", (dir))) else return 6
    second := try a.Fmt("\\\\?\\{dir}\\second", (dir))
    _ = try Nest(a, second) else return 7
    unsafe "kernel32; both names are terminated" {
        if windows.MoveFileW(
            raw.Data(try Wide(a, second)),
            raw.Data(try Wide(a, try a.Fmt("{first}\\x", (first)))),
        ) == 0 {
            return 8
        }
    }
    return 0
}

// Plant makes each link that said, the output of a confined program, names as
// denied, and gives the other lines and its own failures.
Plant(a: &Arena, said: str, target: str): OutOfMemory!str from a {
    var rest := ""
    for line in said.Lines() {
        (before: what, after: path) := line.SplitOnce("|") else { (before: "", after: "") }
        if what != DeniedLink && what != DeniedMark {
            rest = try a.Fmt("{rest}{line}\n", (rest, line))
            continue
        }
        code := if what == DeniedLink {
            try LinkTo(a, path, target)
        } else {
            try MarkLoose(a, path)
        }
        if code != 0 {
            rest = try a.Fmt("{rest}{line}, and outside: error {code}\n", (rest, line, code))
        }
    }
    return rest
}

// Swap puts a link to target in place of a full directory below dir, over and
// over for ms, or until something ends this program when ms is 0. It says
// once that it could.
Swap(sys: &System, dir: str, target: str, ms: i64): Failure!void {
    a := sys.arena
    entry := try a.Fmt("\\\\?\\{dir}\\entry", (dir))
    // A file of the target has the same name.
    inside := try a.Fmt("{entry}\\kept.txt", (entry))
    var told := false
    start := ClockNs()
    for ms == 0 || ClockNs() - start < ms * 1_000_000 {
        // Only then is it not still the link, through which this program
        // could itself delete the file of the target.
        if try MakeOpen(a, entry) {
            _ = try OpenPath(a, inside, Write, CreateNew)
            _ = try DeletePath(a, inside)
        }
        linked := try LinkTo(a, entry, target)
        if linked == 0 && !told {
            told = true
            try sys.Print("swaps")
            var out := sys.Stdout()
            try out.Flush()
        }
        _ = try RemoveEmpty(a, entry)
    }
}

// Nest makes LongDepth directories, each in the one before, and gives the
// path of the last.
Nest(a: &Arena, top: str): OutOfMemory!?str from a {
    name := try a.Slice[u8](LongName)
    for i in 0..LongName {
        name[i] = b'n'
    }
    var path := try a.Dup(top)
    if !(try MakeOpen(a, path)) {
        return none
    }
    for _ in 0..LongDepth {
        path = try a.Fmt("{path}\\{n}", (path, n: str.From(name[..]) else { "n" }))
        if !(try MakeOpen(a, path)) {
            return none
        }
    }
    return some(path)
}

// MakeOpen creates the directory path so that anyone may do anything to it,
// this program in its container included.
MakeOpen(a: &Arena, path: str): OutOfMemory!bool {
    wide := try Wide(a, path)
    var room: [AccessBytes / 8]u64 = [0; AccessBytes / 8]
    unsafe "advapi32 and kernel32; the name is terminated and the access list outlives the call" {
        access := AccessFor(&[windows.WinWorldSid, windows.WinBuiltinAnyPackageSid], mut room)
        var attributes := windows.SecurityAttributes(
            n_length: Cast[u32](SizeOf[windows.SecurityAttributes]()),
            lp_security_descriptor: raw.PtrCast[u64, void](access),
            b_inherit_handle: 0,
        )
        return windows.CreateDirectoryW(raw.Data(wide), raw.OfMut(mut attributes)) != 0
    }
}

// ShutOut gives path an access list with no entry.
ShutOut(a: &Arena, path: str): OutOfMemory!bool {
    wide := try Wide(a, path)
    var room: [AccessBytes / 8]u64 = [0; AccessBytes / 8]
    unsafe "advapi32; the name is terminated and the access list outlives the call" {
        return windows.SetFileSecurityW(
            raw.Data(wide),
            Cast[u32](windows.DaclSecurityInformation) | windows.ProtectedDaclSecurityInformation,
            raw.PtrCast[u64, void](AccessFor(NoOne, mut room)),
        ) != 0
    }
}

// AccessFor builds a descriptor in room whose access list gives everything
// to each of these well-known identities and nothing to anyone else.
AccessFor(identities: []i32, room: mut [AccessBytes / 8]u64): *u64 {
    var sid: [SidBytes / 8]u64 = [0; SidBytes / 8]
    unsafe "advapi32; the descriptor, the list behind it and each identity fit their aligned rooms" {
        top := raw.DataMut(room)
        access := raw.PtrCast[u64, void](top)
        list := raw.PtrCast[u64, windows.Acl](raw.Offset(top, DescriptorBytes / 8))
        _ = windows.InitializeSecurityDescriptor(access, DescriptorRevision)
        _ = windows.InitializeAcl(
            list,
            Cast[u32](AccessBytes - DescriptorBytes),
            Cast[u32](windows.AclRevision),
        )
        for identity in identities {
            var size := Cast[u32](SidBytes)
            at := raw.PtrCast[u64, void](raw.DataMut(mut sid))
            _ = windows.CreateWellKnownSid(identity, raw.Null[void](), at, raw.OfMut(mut size))
            _ = windows.AddAccessAllowedAce(
                list,
                Cast[u32](windows.AclRevision),
                Cast[u32](windows.FileAllAccess),
                at,
            )
        }
        _ = windows.SetSecurityDescriptorDacl(access, 1, list, 0)
        return top
    }
}

// Linked is LinkTo that says why it failed, or that Windows denied the link,
// which Plant then makes. For any other failure the code alone does not name the
// refused half: Windows opens the link, and for a confined program the target
// too, so each is tried by itself, and a link that stays in this directory.
Linked(sys: &System, path: str, target: str): Failure!bool {
    a := sys.arena
    code := try LinkTo(a, path, target)
    if code == 0 {
        return true
    }
    if try IsDenied(a, path, code) {
        try sys.Print("{DeniedLink}|{path}\n", (DeniedLink, path))
        return true
    }
    try sys.Print(
        "link {path} to {target}: error {code}, open the link {l}, write to the target {w}, read it {r}, link to itself {i}\n",
        (
            path,
            target,
            code,
            l: try OpenPath(a, path, Write, OpenExisting),
            w: try OpenPath(a, target, Write, OpenExisting),
            r: try OpenPath(a, target, Read, OpenExisting),
            i: try LinkTo(a, path, path[4..]),
        ),
    )
    return false
}

// IsDenied is whether code, which Mark gave for path, means that Windows
// opens the directory to write and denies only the link.
IsDenied(a: &Arena, path: str, code: u32): OutOfMemory!bool {
    return code == AccessDenied && (try OpenPath(a, path, Write, OpenExisting)) == 0
}

// LinkTo makes the empty directory path a junction to target. It gives 0 or
// the error code.
LinkTo(a: &Arena, path: str, target: str): OutOfMemory!u32 {
    name := try Wide(a, try a.Fmt("\\??\\{target}", (target)))
    bytes := Cast[u16](name.Len() * 2)
    units := try a.Slice[u16](LinkUnits)
    // The name with its end, then an empty name to show.
    head: [8]u16 = [
        Trunc[u16](JunctionTag),
        Trunc[u16](JunctionTag >> 16),
        bytes + 10,
        0,
        0,
        bytes - 2,
        bytes,
        0,
    ]
    (mut units[0..8]).CopyFrom(&head)
    (mut units[8..8 + name.Len()]).CopyFrom(name)
    return try Mark(a, path, units[0..name.Len() + 9])
}

// MarkLoose makes the directory path a link of an unknown kind. It gives 0 or
// the error code.
MarkLoose(a: &Arena, path: str): OutOfMemory!u32 {
    // Eight bytes of a tag, sixteen of an owner and none of data.
    tag: [12]u16 = [Trunc[u16](LooseTag), Trunc[u16](LooseTag >> 16), 0, 0, 1, 2, 3, 4, 5, 6, 7, 8]
    return try Mark(a, path, &tag)
}

// Mark makes the directory path the link that units describe. It gives 0 or
// the error code.
Mark(a: &Arena, path: str, units: []u16): OutOfMemory!u32 {
    wide := try Wide(a, path)
    var got: u32 = 0
    unsafe "kernel32; the name is terminated, units is live and the handle is closed at once" {
        h := windows.CreateFileW(
            raw.Data(wide),
            Write,
            ShareAll,
            raw.Null[windows.SecurityAttributes](),
            OpenExisting,
            BackupSemantics | Cast[u32](windows.FileFlagOpenReparsePoint),
            raw.Null[void](),
        )
        if raw.Addr(h) == Invalid {
            return windows.GetLastError()
        }
        defer { _ = windows.CloseHandle(h) }
        done := windows.DeviceIoControl(
            h,
            Cast[u32](windows.FsctlSetReparsePoint),
            raw.PtrCast[u16, void](raw.Data(units)),
            Cast[u32](units.Len() * 2),
            raw.Null[void](),
            0,
            raw.OfMut(mut got),
            raw.Null[windows.Overlapped](),
        ) != 0
        return if done { 0 } else { windows.GetLastError() }
    }
}

// AccessOf is the owner and the access list of path in hexadecimal, or
// empty when they cannot be read.
AccessOf(a: &Arena, path: str): OutOfMemory!str from a {
    wide := try Wide(a, path)
    var room: [AccessBytes / 8]u64 = [0; AccessBytes / 8]
    var got: u32 = 0
    unsafe "advapi32; the name is terminated and the call writes at most room" {
        if windows.GetFileSecurityW(
            raw.Data(wide),
            Cast[u32](windows.OwnerSecurityInformation | windows.DaclSecurityInformation),
            raw.PtrCast[u64, void](raw.DataMut(mut room)),
            Cast[u32](AccessBytes),
            raw.OfMut(mut got),
        ) == 0 {
            return ""
        }
    }
    var out := ""
    for word in room[0..(Cast[int](got) + 7) / 8] {
        out = try a.Fmt("{out}{word:016x}", (out, word))
    }
    return out
}

// OpenHandles is how many handles this process holds.
OpenHandles(): int {
    var n: u32 = 0
    unsafe "kernel32; n is live" {
        _ = windows.GetProcessHandleCount(windows.GetCurrentProcess(), raw.OfMut(mut n))
    }
    return Cast[int](n)
}
