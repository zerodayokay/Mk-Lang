// Why: a file created, renamed or removed should reach the device with its
// directory's entry before a caller relies on it, and Windows flushes a
// directory only through a handle opened for writing.
//
// What: SyncDir.
//
// How: a directory check (GetFileAttributesW), then CreateFileW with
// GENERIC_WRITE and FILE_FLAG_BACKUP_SEMANTICS (the only directory handle
// FlushFileBuffers accepts; a read handle is ERROR_ACCESS_DENIED),
// FlushFileBuffers and CloseHandle, run on the pool (rt.DirSync).

import std.core
import std.raw

/// SyncDir makes the entries of the directory p durable: FlushFileBuffers
/// on a GENERIC_WRITE, backup-semantics handle of the directory. A file is
/// NotDirectory, a missing path NotFound; a directory the caller may not
/// write is Denied; a failed flush is the OS's.
/// O(1) system calls besides the device's flush; allocates nothing (the
/// path converts in a stack buffer, or in pages for a long path).
export SyncDir(p: []u8): OsResult {
    var small: [1024]u16 = [0; 1024]
    wp := WidePath(PathOf(p), mut small)
    if wp.err != core.SysErr.None {
        return FailWith(wp.err)
    }
    var r := Ok(0)
    unsafe "kernel32; wp.p is NUL-terminated, h the handle CreateFileW returned" {
        a := GetFileAttributesW(wp.p)
        if a == InvalidAttributes {
            r = LastCall()
        } else if (a & AttributeDirectory) == 0 {
            r = FailWith(core.SysErr.NotDirectory)
        } else {
            h := CreateFileW(
                wp.p,
                GenericWrite,
                ShareAll,
                raw.Null[u8](),
                OpenExisting,
                FlagBackupSemantics,
                0,
            )
            if h == InvalidHandle {
                r = LastCall()
            } else {
                if FlushFileBuffers(h) == 0 {
                    r = LastCall()
                }
                _ = CloseHandle(h)
            }
        }
    }
    FreePath(wp)
    return r
}
