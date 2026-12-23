// Why: a program that replaces a file must not destroy what another program
// saved there a moment ago, and Windows has no step that exchanges two files.
//
// What: Supersede, which puts a new file in the place of one that the caller
// has looked at.
//
// How: both files are held by handles that share only reading (OpenFile with
// core.IoOpenHeld), so nobody writes, renames or replaces them meanwhile. The
// earlier file goes to a free name, the new one takes its place, and only then
// the earlier one is deleted, through the handle that held it all along. No
// rename may replace anything, also none on the way back, so whatever another
// program puts at the free name in between stays there. Between the two
// renames the name is empty for a moment, and a process that ends there leaves
// the earlier file at its other name.

import std.core

const ErrorDiskFull: u32 = 112

/// Supersede puts the file open as fresh at path, where the file open as held
/// is, and deletes that. aside is a free path on the same volume. value says how
/// far it came (core.IoSupersede*) and err why not further. Unsupported, with
/// nothing changed, on a file system without FileRenameInfoEx.
/// O(1) system calls; the paths convert as Rename's.
export Supersede(held: uint, fresh: uint, aside: []u8, path: []u8): OsResult {
    var sa: [1024]u16 = [0; 1024]
    var sp: [1024]u16 = [0; 1024]
    a := WidePath(PathOf(aside), mut sa)
    if a.err != core.SysErr.None {
        return FailWith(a.err)
    }
    p := WidePath(PathOf(path), mut sp)
    if p.err != core.SysErr.None {
        FreePath(a)
        return FailWith(p.err)
    }
    r := SupersedeAt(held, fresh, a.p, p.p)
    FreePath(a)
    FreePath(p)
    return r
}

SupersedeAt(held: uint, fresh: uint, aside: *u16, path: *u16): OsResult {
    away := if IsNameOf(aside, held) {
        // Not every drive refuses a name that the held file has already. The
        // look is a step of its own: a hard link of held made at aside after it
        // goes unseen, and the way back below would remove that link.
        ErrorAlreadyExists
    } else {
        RenameHandle(held, aside, false)
    }
    if away != 0 {
        return if NoSuchRename(away) { FailWith(core.SysErr.Unsupported) } else { RenameFail(
            away,
            aside,
        ) }
    }
    _ = TestPoint(16)
    placed := if TestPoint(17) { ErrorDiskFull } else { RenameHandle(fresh, path, false) }
    if placed == 0 {
        r := DeleteHandle(held, aside, false)
        return OsResult(value: core.IoSupersedeDone, err: r.err, os: r.os)
    }
    why := RenameFail(placed, path)
    back := RenameHandle(held, path, false)
    if back == 0 {
        return why
    }
    taken := RenameFail(back, path)
    if taken.err == core.SysErr.Exists || taken.err == core.SysErr.IsDirectory {
        return OsResult(value: core.IoSupersedeKept, err: core.SysErr.Exists, os: taken.os)
    }
    return OsResult(value: core.IoSupersedeStranded, err: why.err, os: why.os)
}
