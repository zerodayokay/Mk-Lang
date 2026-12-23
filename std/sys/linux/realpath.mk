// Why: programs need to resolve symbolic links and relative segments to one
// canonical absolute OS path for containment checks, deduplication and module
// resolution.
//
// What: RealPath, and HandlePath for what is open already.
//
// How: opens the target with openat(O_PATH | O_CLOEXEC), letting the Linux VFS
// resolve all symbolic links and dot segments without needing read permission
// on the entry, then reads the canonical path via readlinkat on
// /proc/self/fd/<fd> and closes the descriptor.

import std.core
import std.raw

// O_PATH on Linux is 0o10000000 (0x200000) on both x86_64 and aarch64.
const OPath: uint = 0o10000000
const LinuxPathMax: int = 4096
// STATX_NLINK.
const StatxLinks: uint = 0x4

/// RealPath writes the canonical absolute path of p (all symbolic links and
/// relative segments resolved) into out, returning the byte count written;
/// value == out.Len() means it may be truncated and the caller should retry
/// with a larger buffer. NotFound when p does not exist, InvalidPath for an
/// unrepresentable path; any other error is the OS's.
/// O(path) system calls; allocates nothing.
export RealPath(p: []u8, out: mut []u8): OsResult {
    if p.Len() == 0 {
        return FailWith(core.SysErr.NotFound)
    }
    var c: [LinuxPathMax]u8 = [0; LinuxPathMax]
    if !CBytes(p, mut c) {
        return FailWith(core.SysErr.InvalidPath)
    }
    unsafe "system calls; c is NUL-terminated, fd is opened and closed here" {
        fd := Syscall(Nrs().openat, AtFdcwd, raw.Addr(raw.Data(&c)), OPath | OCloExec, 0, 0, 0)
        if IsErr(fd) {
            return ResultCall(fd)
        }
        h := Trunc[uint](fd)
        r := HandlePath(h, out)
        _ = Syscall(Nrs().close, h, 0, 0, 0, 0, 0)
        return r
    }
}

/// HandlePath is RealPath for what h has open, wherever it is now. NotFound when
/// it has no name any more.
/// O(1) system calls; allocates nothing.
export HandlePath(h: uint, out: mut []u8): OsResult {
    var link: [40]u8 = [0; 40]
    ProcFdPath(h, mut link)
    // The link of a name that is gone ends with " (deleted)", as a name can.
    if NamesOf(h) == 0 {
        return FailWith(core.SysErr.NotFound)
    }
    unsafe "system call; link is NUL-terminated and out is the caller's" {
        return ResultCall(Syscall(
            Nrs().readlinkat,
            AtFdcwd,
            raw.Addr(raw.Data(&link)),
            raw.Addr(raw.DataMut(out)),
            Trunc[uint](out.Len()),
            0,
            0,
        ))
    }
}

// NamesOf is the number of hard links to what h has open, -1 when that cannot be
// told.
NamesOf(h: uint): i64 {
    var b: [32]u64 = [0; 32]
    unsafe "system call; the empty name is NUL-terminated and b holds 256 bytes" {
        p := raw.PtrCast[u64, u8](raw.DataMut(mut b))
        empty := raw.Addr(raw.StrData("\u{0}"))
        r := Syscall(Nrs().statx, h, empty, AtEmptyName, StatxLinks, raw.Addr(p), 0)
        if IsErr(r) || (Get32(p, 0) & u32(StatxLinks)) == 0 {
            return -1
        }
        return i64(Get32(p, 16))
    }
}
