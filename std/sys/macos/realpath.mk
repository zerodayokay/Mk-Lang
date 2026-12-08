// Why: programs need to resolve symbolic links and relative segments to one
// canonical absolute macOS path.
//
// What: RealPath.
//
// How: calls libSystem's realpath into a PATH_MAX (1,024 byte) stack buffer
// and copies the NUL-terminated result into out.

import std.core
import std.raw
import std.sys.lc

const MacPathMax: int = 1024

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
    var c: [MacPathMax]u8 = [0; MacPathMax]
    if !FsCBytes(p, mut c[..]) {
        return FailWith(core.SysErr.InvalidPath)
    }
    var resolved: [MacPathMax]u8 = [0; MacPathMax]
    unsafe "libSystem; c is NUL-terminated and resolved holds PATH_MAX bytes" {
        r := lc.RealPathAt(raw.Data(c[..]), raw.DataMut(mut resolved[..]))
        if raw.IsNull(r) {
            return FsFailCall(Errno())
        }
    }
    var n := 0
    for n < MacPathMax && resolved[n] != 0 {
        n += 1
    }
    if n >= out.Len() {
        return Ok(i64(out.Len()))
    }
    for i in 0..n {
        out[i] = resolved[i]
    }
    return Ok(i64(n))
}
