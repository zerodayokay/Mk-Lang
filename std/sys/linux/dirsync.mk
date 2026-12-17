// Why: a file created, renamed or removed survives a power cut only once
// its directory's entry is on the device, which syncing the file alone does
// not promise on Linux (fsync(2), "the containing directory").
//
// What: SyncDir.
//
// How: openat with O_RDONLY | O_DIRECTORY, fsync of that descriptor, and
// close, run on the pool (rt.DirSync).

import std.core
import std.raw

/// SyncDir makes the entries of the directory p durable: openat(O_RDONLY |
/// O_DIRECTORY | O_CLOEXEC), fsync and close. A file is NotDirectory
/// (ENOTDIR), a missing path NotFound; a failed fsync is the OS's. EINTR is
/// Canceled for the pool to repeat (MapError).
/// O(1) system calls besides the device's flush; allocates nothing (the
/// path is copied into a stack buffer).
export SyncDir(p: []u8): OsResult {
    var c: [4096]u8 = [0; 4096]
    if !CBytes(p, mut c) {
        return FailWith(core.SysErr.InvalidPath)
    }
    unsafe "system calls; c is NUL-terminated, fd the descriptor openat returned" {
        fd := Syscall(
            Nrs().openat,
            AtFdcwd,
            raw.Addr(raw.Data(&c)),
            ORdOnly | ODirectory() | OCloExec,
            0,
            0,
            0,
        )
        if IsErr(fd) {
            return Result(fd)
        }
        r := Syscall(Nrs().fsync, Trunc[uint](fd), 0, 0, 0, 0, 0)
        _ = Syscall(Nrs().close, Trunc[uint](fd), 0, 0, 0, 0, 0)
        if IsErr(r) {
            return Result(r)
        }
    }
    return Ok(0)
}
