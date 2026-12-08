// Why: a file created, renamed or removed survives a power cut only once
// its directory's entry is on the device, and on Darwin only F_FULLFSYNC
// makes the drive write its cache.
//
// What: SyncDir.
//
// How: open with O_RDONLY | O_DIRECTORY, DataSync of that descriptor
// (F_FULLFSYNC, fsync where the file system refuses it), and close, run on
// the pool (rt.DirSync).

import std.core

/// SyncDir makes the entries of the directory p durable: open(O_RDONLY |
/// O_DIRECTORY | O_CLOEXEC), DataSync (F_FULLFSYNC, falling back to fsync)
/// and close. A file is NotDirectory (ENOTDIR), a missing path NotFound; a
/// failed flush is the OS's.
/// O(1) system calls besides the device's flush; allocates nothing (the
/// path is copied into a stack buffer).
export SyncDir(p: []u8): OsResult {
    var c: [1024]u8 = [0; 1024]
    if !FsCBytes(p, mut c) {
        return FailWith(core.SysErr.InvalidPath)
    }
    o := OpenPath(&c, ORdOnly | ODirectory | OCloExec, 0)
    if o.err != core.SysErr.None {
        return o
    }
    fd := Trunc[uint](o.value)
    r := DataSync(fd)
    _ = Close(fd)
    return r
}
