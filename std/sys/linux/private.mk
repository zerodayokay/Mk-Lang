// Why: a new directory lets the group and everybody else in unless the umask
// says otherwise. A program that keeps somebody's work needs a directory of
// its own, and needs to see whether an existing one is open to others.
//
// What: MakePrivateDir, HoldDir and HoldPrivateDir, OthersAt, OthersOf and
// EntryAt.
//
// How: mkdirat with mode 0o700, then statx through a held descriptor, since a
// umask can take more and a file system can keep no modes at all. OthersAt
// and OthersOf read owner and mode bits with one statx. The mask of an access list shows
// as the group's bits, so a list that lets somebody in shows there too.
//
// Owner and mode mean something only where this system alone decides who gets
// in. A mount can show 0o700 for everything (umask=077), or keep every mode
// although another system behind it goes by rights of its own (WSL's drives,
// network shares). Both functions therefore ask for the type of the file
// system, and one that is not in OwnersKept is not trusted.

import std.core
import std.raw

const AtEmptyName: uint = 0x1000
// TYPE | MODE | NLINK | UID.
const StatxOwnerMask: uint = 0x1 | 0x2 | 0x4 | 0x8
const OwnerAll: u32 = 0o700
const OthersAny: u32 = 0o077
const OthersWrite: u32 = 0o022
const OthersPass: u32 = 0o011
const StickyBit: u32 = 0o1000
// LinkedFile stands beside the mode bits of a file, not a directory, that has
// a second name.
const LinkedFile: u32 = 0x1_0000
// OwnersKept is statfs's f_type of the local file systems that keep an owner
// and a mode for each file (include/uapi/linux/magic.h, and the last three
// from their own sources): ext2 to ext4, XFS, Btrfs, tmpfs, ramfs, F2FS,
// bcachefs, overlayfs, eCryptfs, EROFS, SquashFS, ReiserFS, NILFS, JFFS2, JFS,
// UBIFS and ZFS.
const OwnersKept: [17]u64 = [
    0xEF53,
    0x5846_5342,
    0x9123_683E,
    0x0102_1994,
    0x8584_58F6,
    0xF2F5_2010,
    0xCA45_1A4E,
    0x794C_7630,
    0xF15F,
    0xE0F5_E1E2,
    0x7371_7368,
    0x5265_4973,
    0x3434,
    0x72B6,
    0x3153_464A,
    0x2405_1905,
    0x2FC1_2FC1,
]

// KeepsOwners reports whether h, which may be an O_PATH descriptor, is on a
// file system of OwnersKept. One that does not tell its type is not.
KeepsOwners(h: uint): bool {
    // struct statfs has 120 bytes and begins with f_type.
    var b: [15]u64 = [0; 15]
    unsafe "system call; b holds a struct statfs" {
        if IsErr(Syscall(Nrs().fstatfs, h, raw.Addr(raw.DataMut(mut b)), 0, 0, 0, 0)) {
            return false
        }
    }
    for x in OwnersKept {
        if b[0] == x {
            return true
        }
    }
    return false
}

// OwnerMode is one statx: value is the mode bits and LinkedFile, os 1 when the owner is
// neither this process's user nor, with root, root.
OwnerMode(dir: uint, name: uint, flags: uint, root: bool): OsResult {
    var b: [32]u64 = [0; 32]
    unsafe "system calls; name is NUL-terminated and b holds 256 bytes" {
        q := raw.PtrCast[u64, u8](raw.DataMut(mut b))
        r := Syscall(Nrs().statx, dir, name, flags, StatxOwnerMask, raw.Addr(q), 0)
        if IsErr(r) {
            return FailCall(i64(-r))
        }
        uid := Get32(q, 20)
        mine := int(uid) == Syscall(Nrs().geteuid, 0, 0, 0, 0, 0, 0) || (root && uid == 0)
        mode := u32(Get16(q, 28))
        linked := (mode & 0o170000) != 0o040000 && Get32(q, 16) > 1
        return OsResult(
            value: i64((mode & 0o7777) | (if linked { LinkedFile } else { 0 })),
            err: core.SysErr.None,
            os: if mine { 0 } else { 1 },
        )
    }
}

/// MakePrivateDir makes the directory p with mode 0o700, whatever the umask,
/// so nobody but its owner and root reaches what is inside. Exists when
/// anything is at p. Unsupported, with nothing left at p, on a file system
/// that does not keep the mode or the owner, or where another system decides
/// too who gets in.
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

/// HoldPrivateDir is MakePrivateDir whose value is an O_PATH descriptor of the
/// directory, which is opened after it is made. What is returned is this
/// user's and closed to others, whatever somebody put at p in between.
export HoldPrivateDir(p: []u8): OsResult {
    var c: [4096]u8 = [0; 4096]
    if !CBytes(p, mut c) {
        return FailWith(core.SysErr.InvalidPath)
    }
    unsafe "system calls; c, empty and link are NUL-terminated, h is closed when it is not returned" {
        at := raw.Addr(raw.Data(&c))
        r := Syscall(Nrs().mkdirat, AtFdcwd, at, uint(OwnerAll), 0, 0, 0)
        if IsErr(r) {
            return ResultCall(r)
        }
        fd := Syscall(
            Nrs().openat,
            AtFdcwd,
            at,
            OPath | ODirectory() | ONoFollowAt() | OCloExec,
            0,
            0,
            0,
        )
        var m := if IsErr(fd) { FailCall(i64(-fd)) } else { Ok(0) }
        if m.err == core.SysErr.None {
            empty := raw.Addr(raw.StrData("\u{0}"))
            h := Trunc[uint](fd)
            m = OwnerMode(h, empty, AtEmptyName, false)
            if m.err == core.SysErr.None && m.os == 0 && (Trunc[u32](m.value) & OwnerAll) != OwnerAll {
                // The umask took from the owner. fchmodat takes no O_PATH
                // descriptor, but the link that procfs has for it.
                var link: [40]u8 = [0; 40]
                ProcFdPath(h, mut link)
                _ = Syscall(
                    Nrs().fchmodat,
                    AtFdcwd,
                    raw.Addr(raw.Data(&link)),
                    uint(OwnerAll),
                    0,
                    0,
                    0,
                )
                m = OwnerMode(h, empty, AtEmptyName, false)
            }
            if m.err == core.SysErr.None &&
                (!KeepsOwners(h) || m.os != 0 || (Trunc[u32](m.value) & 0o777) != OwnerAll) {
                m = FailWith(core.SysErr.Unsupported)
            }
            if m.err == core.SysErr.None {
                return Ok(i64(fd))
            }
            _ = Syscall(Nrs().close, h, 0, 0, 0, 0, 0)
        }
        _ = Syscall(Nrs().unlinkat, AtFdcwd, at, AtRemoveDir, 0, 0, 0)
        return m
    }
}

/// HoldDir opens the directory p, following links on the way: value is an
/// O_PATH descriptor that OthersOf and HandlePath take. It goes on meaning the
/// same directory, but anybody who may rename that still can. NotDirectory for
/// anything else.
/// O(1) system calls; allocates nothing (the path is copied into a stack
/// buffer).
export HoldDir(p: []u8): OsResult {
    var c: [4096]u8 = [0; 4096]
    if !CBytes(p, mut c) {
        return FailWith(core.SysErr.InvalidPath)
    }
    unsafe "system call; c is NUL-terminated" {
        return ResultCall(Syscall(
            Nrs().openat,
            AtFdcwd,
            raw.Addr(raw.Data(&c)),
            OPath | ODirectory() | OCloExec,
            0,
            0,
            0,
        ))
    }
}

/// EntryAt looks at the entry name inside the directory that dir has open, and
/// never at what a link leads to. w.a and w.d are those of core.IoOpEntryAt, and
/// value is what OthersOf answers for it. The mode of a link means nothing, so
/// only its owner counts. p is not used.
/// O(1) system calls; allocates nothing (the name is copied into a stack
/// buffer).
export EntryAt(dir: uint, name: []u8, p: []u8, w: mut core.IoWords): OsResult {
    var c: [4096]u8 = [0; 4096]
    if !NameAt(name, true) || !CBytes(name, mut c) {
        return FailWith(core.SysErr.InvalidPath)
    }
    var st := Zero[core.IoStat]()
    unsafe "system calls; c and the empty name are NUL-terminated, h is closed once" {
        fd := Syscall(
            Nrs().openat,
            dir,
            raw.Addr(raw.Data(&c)),
            OPath | ONoFollowAt() | OCloExec,
            0,
            0,
            0,
        )
        if IsErr(fd) {
            return ResultCall(fd)
        }
        h := Trunc[uint](fd)
        s := StatInto(h, raw.StrData("\u{0}"), AtEmptyName, mut st)
        var r := if IsErr(s) { ResultCall(s) } else { OthersOf(h, p, false) }
        w.a = i64(st.kind)
        names := NamesOf(h)
        w.d = if st.kind == core.IoKindDir {
            1
        } else if names < 0 {
            0
        } else {
            names
        }
        _ = Close(h)
        if st.kind == core.IoKindLink && (r.value & core.IoOthersOwner) == 0 {
            r.value &= ~core.IoOthersIn
        }
        return r
    }
}

/// OthersAt looks at the resolved path p alone. value has core.IoOthersIn when
/// its owner is somebody else (not root; then core.IoOthersOwner is there too),
/// or its mode lets the group or others in, or, with above, lets them rename or
/// replace what is in the directory p. With above it is core.IoOthersOut when
/// nobody else passes the directory, so that nothing below it is within their
/// reach. On a file system whose owners and modes are not all that counts it
/// has core.IoOthersUnknown and core.IoOthersOwnerUnknown instead of
/// core.IoOthersOut and core.IoOthersOwner. An open file with a second hard
/// link, which can be in any directory, has core.IoOthersUnknown too.
/// O(1) system calls; allocates nothing (the path is copied into a stack
/// buffer).
export OthersAt(p: []u8, above: bool): OsResult {
    var c: [4096]u8 = [0; 4096]
    if !CBytes(p, mut c) {
        return FailWith(core.SysErr.InvalidPath)
    }
    unsafe "system calls; c is NUL-terminated, h is closed once" {
        fd := Syscall(Nrs().openat, AtFdcwd, raw.Addr(raw.Data(&c)), OPath | OCloExec, 0, 0, 0)
        if IsErr(fd) {
            return ResultCall(fd)
        }
        h := Trunc[uint](fd)
        r := OthersOf(h, p, above)
        _ = Syscall(Nrs().close, h, 0, 0, 0, 0, 0)
        return r
    }
}

/// OthersOf is OthersAt for what h has open, which can be an O_PATH
/// descriptor. p is not used.
/// O(1) system calls; allocates nothing.
export OthersOf(h: uint, p: []u8, above: bool): OsResult {
    var m := Ok(0)
    unsafe "the empty name is NUL-terminated" {
        m = OwnerMode(h, raw.Addr(raw.StrData("\u{0}")), AtEmptyName, true)
    }
    kept := KeepsOwners(h)
    if m.err != core.SysErr.None {
        return m
    }
    mode := Trunc[u32](m.value)
    foreign := m.os != 0
    // In a sticky directory, as /tmp, each entry is its owner's to rename.
    open := if above { (mode & OthersWrite) != 0 && (mode & StickyBit) == 0 } else { (mode & OthersAny) != 0 }
    others := if foreign || open { core.IoOthersIn } else { 0 }
    if !kept {
        return Ok(others | core.IoOthersUnknown | core.IoOthersOwnerUnknown)
    }
    if above {
        return Ok(if !foreign && (mode & OthersPass) == 0 { core.IoOthersOut } else { others })
    }
    elsewhere := if open && (mode & LinkedFile) != 0 { core.IoOthersUnknown } else { 0 }
    return Ok(others | elsewhere | (if foreign { core.IoOthersOwner } else { 0 }))
}
