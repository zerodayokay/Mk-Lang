// Why: a new directory lets the group and everybody else in unless the umask
// says otherwise. A program that keeps somebody's work needs a directory of
// its own, and needs to see whether an existing one is open to others.
//
// What: MakePrivateDir, HoldDir and HoldPrivateDir, OthersAt, OthersOf and
// EntryAt.
//
// How: mkdir with mode 0o700, then a look at the open directory, since a umask
// can take more and a file system can keep no modes at all. OthersAt and
// OthersOf read owner and mode bits with one stat. macOS keeps access lists
// beside the mode bits and does not show them there. Nothing here looks at them.

import std.core
import std.raw

const OwnerAll: u32 = 0o700
const OthersAny: u32 = 0o077
const OthersWrite: u32 = 0o022
const OthersPass: u32 = 0o011
const StickyBit: u32 = 0o1000

// OwnerIs reports whether st, a filled struct stat, belongs to this process's
// user, or with root to root.
OwnerIs(st: &[18]u64, root: bool): bool {
    uid := Trunc[u32](st[2])
    unsafe "geteuid takes nothing and cannot fail" {
        return uid == geteuid() || (root && uid == 0)
    }
}

/// MakePrivateDir makes the directory p with mode 0o700, whatever the umask,
/// so nobody but its owner and root reaches what is inside. Exists when
/// anything is at p. Unsupported, with nothing left at p, on a file system
/// that does not keep the mode or the owner. An access list that p inherits
/// from above is not looked at.
/// O(1) system calls; allocates nothing (the path is copied into a stack
/// buffer).
export MakePrivateDir(p: []u8): OsResult {
    r := HoldPrivateDir(p)
    if r.err != core.SysErr.None {
        return r
    }
    _ = Close(Trunc[uint](r.value))
    return Ok(0)
}

/// HoldPrivateDir has std/sys/linux's contract, with a descriptor that can also
/// be read.
export HoldPrivateDir(p: []u8): OsResult {
    var c: [1024]u8 = [0; 1024]
    if !FsCBytes(p, mut c) {
        return FailWith(core.SysErr.InvalidPath)
    }
    var st: [18]u64 = [0; 18]
    unsafe "c is NUL-terminated" {
        if mkdir(raw.Data(&c), Trunc[u16](OwnerAll)) != 0 {
            return FsFailCall(Errno())
        }
        seen := PathStat(&c, true, mut st) == 0
        if seen && OwnerIs(&st, false) && (StatMode(&st) & 0o777) != OwnerAll {
            // The umask took from the owner.
            _ = chmod(raw.Data(&c), Trunc[u16](OwnerAll))
        }
        var r := OpenPath(&c, ORdOnly | ODirectory | ONoFollow | OCloExec, 0)
        if r.err == core.SysErr.None {
            if StatFd(Trunc[uint](r.value), mut st) == 0 && OwnerIs(&st, false) &&
                (StatMode(&st) & 0o777) == OwnerAll {
                return r
            }
            _ = Close(Trunc[uint](r.value))
            r = FailWith(core.SysErr.Unsupported)
        }
        _ = rmdir(raw.Data(&c))
        return r
    }
}

/// HoldDir has std/sys/linux's contract, with a descriptor that can also be
/// read, so p must be readable.
export HoldDir(p: []u8): OsResult {
    var c: [1024]u8 = [0; 1024]
    if !FsCBytes(p, mut c) {
        return FailWith(core.SysErr.InvalidPath)
    }
    return OpenPath(&c, ORdOnly | ODirectory | OCloExec, 0)
}

/// OthersAt looks at the resolved path p alone. value has core.IoOthersIn when
/// its owner is somebody else (not root; then core.IoOthersOwner is there too),
/// or its mode lets the group or others in, or, with above, lets them rename or
/// replace what is in the directory p. With above it is core.IoOthersOut when
/// nobody else passes the directory, so that nothing below it is within their
/// reach. An open file with a second hard link, which can be in any directory,
/// has core.IoOthersUnknown too. Access lists are not looked at.
/// O(1) system calls; allocates nothing (the path is copied into a stack
/// buffer).
export OthersAt(p: []u8, above: bool): OsResult {
    var c: [1024]u8 = [0; 1024]
    if !FsCBytes(p, mut c) {
        return FailWith(core.SysErr.InvalidPath)
    }
    var st: [18]u64 = [0; 18]
    if PathStat(&c, false, mut st) != 0 {
        return FsFailCall(Errno())
    }
    return OthersIn(&st, above)
}

/// OthersOf is OthersAt for what h has open. p is not used.
/// O(1) system calls; allocates nothing.
export OthersOf(h: uint, p: []u8, above: bool): OsResult {
    var st: [18]u64 = [0; 18]
    if StatFd(h, mut st) != 0 {
        return FsFailCall(Errno())
    }
    return OthersIn(&st, above)
}

/// EntryAt has std/sys/linux's contract.
export EntryAt(dir: uint, name: []u8, p: []u8, w: mut core.IoWords): OsResult {
    var c: [1024]u8 = [0; 1024]
    if !NameAt(name, true) || !FsCBytes(name, mut c) {
        return FailWith(core.SysErr.InvalidPath)
    }
    var st: [18]u64 = [0; 18]
    if FsStatAt(Trunc[i32](dir), raw.Data(&c), FsAtSymlinkNoFollow, mut st) != 0 {
        return FsFailCall(Errno())
    }
    var facts := Zero[core.IoStat]()
    FsStatInto(&st, mut facts)
    w.a = i64(facts.kind)
    // struct stat has st_nlink behind st_mode.
    w.d = if facts.kind == core.IoKindDir { 1 } else { Trunc[i64](st[0] >> 48) }
    var r := OthersIn(&st, false)
    if facts.kind == core.IoKindLink && (r.value & core.IoOthersOwner) == 0 {
        r.value &= ~core.IoOthersIn
    }
    return r
}

// OthersIn is OthersAt's answer for a filled struct stat.
OthersIn(st: &[18]u64, above: bool): OsResult {
    mode := StatMode(st)
    foreign := !OwnerIs(st, true)
    if foreign && !above {
        return Ok(core.IoOthersIn | core.IoOthersOwner)
    }
    if !above {
        if (mode & OthersAny) == 0 {
            return Ok(0)
        }
        // struct stat has st_nlink behind st_mode.
        linked := (mode & 0o170000) != 0o040000 && (st[0] >> 48) > 1
        return Ok(if linked { core.IoOthersIn | core.IoOthersUnknown } else { core.IoOthersIn })
    }
    if !foreign && (mode & OthersPass) == 0 {
        return Ok(core.IoOthersOut)
    }
    // In a sticky directory, as /tmp, each entry is its owner's to rename.
    return Ok(if foreign || ((mode & OthersWrite) != 0 && (mode & StickyBit) == 0) { core.IoOthersIn } else { 0 })
}
