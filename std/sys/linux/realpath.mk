// Why: programs need to resolve symbolic links and relative segments to one
// canonical absolute OS path for containment checks, deduplication and module
// resolution.
//
// What: RealPath.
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
const ProcFdPathCap: int = 32
const U64DecimalDigitsMax: int = 20
const DecimalRadix: u64 = 10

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
    if !CBytes(p, mut c[..]) {
        return FailWith(core.SysErr.InvalidPath)
    }
    unsafe "system calls; c and pf are NUL-terminated, fd is opened and closed here" {
        fd := Syscall(Nrs().openat, AtFdcwd, raw.Addr(raw.Data(c[..])), OPath | OCloExec, 0, 0, 0)
        if IsErr(fd) {
            return ResultCall(fd)
        }
        var pf: [ProcFdPathCap]u8 = [0; ProcFdPathCap]
        prefix := "/proc/self/fd/".AsBytes()
        for i in 0..prefix.Len() {
            pf[i] = prefix[i]
        }
        var digits: [U64DecimalDigitsMax]u8 = [0; U64DecimalDigitsMax]
        var v := Trunc[u64](fd)
        var dn := 0
        if v == 0 {
            digits[0] = b'0'
            dn = 1
        } else {
            for v > 0 {
                digits[dn] = b'0' + Trunc[u8](v % DecimalRadix)
                v = v / DecimalRadix
                dn += 1
            }
        }
        var at := prefix.Len()
        for i in 0..dn {
            pf[at] = digits[dn - 1 - i]
            at += 1
        }
        pf[at] = 0
        r := Syscall(Nrs().readlinkat, AtFdcwd, raw.Addr(raw.Data(pf[..])), raw.Addr(raw.DataMut(out)),
            Trunc[uint](out.Len()), 0, 0)
        _ = Syscall(Nrs().close, Trunc[uint](fd), 0, 0, 0, 0, 0)
        if IsErr(r) {
            return ResultCall(r)
        }
        return Ok(i64(r))
    }
}
