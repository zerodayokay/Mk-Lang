// Why: programs need to resolve symbolic links, junctions and relative segments
// to one canonical absolute Windows path without the \\?\ prefix on standard
// drive and UNC paths, as long as Windows reads that text as the same path.
//
// What: RealPath, and HandlePath for what is open already.
//
// How: opens the target with CreateFileW and FILE_FLAG_BACKUP_SEMANTICS
// (without FILE_FLAG_OPEN_REPARSE_POINT so Windows resolves reparse points).
// HandlePath queries GetFinalPathNameByHandleW with FILE_NAME_NORMALIZED | VOLUME_NAME_DOS,
// strips \\?\ on drive paths and converts \\?\UNC\ to \\, and encodes the
// UTF-16 result into out as UTF-8/WTF-8 via Narrowed. Without the prefix Windows
// drops a dot or a space at the end of a name and takes some names for devices,
// so x.\y leads into x beside it. A path with such a name (SameWhenPlain) keeps
// the prefix, and so leads to what was opened.

import std.core
import std.raw

const WinSmallPathUnits: int = 1024
const WinRealPathMaxTries: int = 4
const WinPageAlign: int = 4096
const WinExtPrefixUnits: int = 4
const WinUncPrefixUnits: int = 8
const WinDriveMinUnits: int = 7
const WinUncOutPrefixBytes: int = 2
const Utf16Backslash: u16 = 0x005C
const Utf16Question: u16 = 0x003F
const Utf16Colon: u16 = 0x003A
const Utf16UpperU: u16 = 0x0055
const Utf16UpperN: u16 = 0x004E
const Utf16UpperC: u16 = 0x0043
const Utf16UpperA: u16 = 0x0041
const Utf16UpperZ: u16 = 0x005A
const Utf16LowerA: u16 = 0x0061
const Utf16LowerZ: u16 = 0x007A
const FinalPathNormalizedDos: u32 = 0

// SameWhenPlain reports whether Windows reads every name between backslashes in
// the units at p, from the unit at on, as it is written. Each is asked about as
// the last one of a path, where the most is dropped, so the answer holds for
// the directories above too.
SameWhenPlain(p: *u16, units: int, at: int): bool {
    var name: [264]u16 = [0; 264]
    var read: [264]u16 = [0; 264]
    name[0] = Utf16UpperC
    name[1] = Utf16Colon
    name[2] = Utf16Backslash
    var from := at
    unsafe "p has units units; name is NUL-terminated and read has the room that is passed" {
        for from < units {
            var n := 0
            for from + n < units && raw.Read(raw.Offset(p, from + n)) != Utf16Backslash {
                // No file system has names of more than 255 units.
                if n == 255 {
                    return false
                }
                name[3 + n] = raw.Read(raw.Offset(p, from + n))
                n += 1
            }
            name[3 + n] = 0
            got := GetFullPathNameW(raw.Data(&name), 264, raw.DataMut(mut read), raw.Null[u8]())
            if int(got) != 3 + n {
                return false
            }
            for i in 0..3 + n {
                if name[i] != read[i] {
                    return false
                }
            }
            from += n + 1
        }
    }
    return true
}

// StripFinalPrefix converts GetFinalPathNameByHandleW's UTF-16 output into out,
// turning \\?\UNC\host\share into \\host\share and \\?\C:\... into C:\... where
// that is the same path (SameWhenPlain), while preserving device/volume GUID
// paths (\\?\Volume{...}) intact.
StripFinalPrefix(p: *u16, units: int, out: mut []u8): int {
    unsafe "p holds at least units UTF-16 code units" {
        if units >= WinExtPrefixUnits && raw.Read(p) == Utf16Backslash && raw.Read(raw.Offset(
            p,
            1,
        )) == Utf16Backslash &&
            raw.Read(raw.Offset(
                p,
                2,
            )) == Utf16Question && raw.Read(raw.Offset(p, 3)) == Utf16Backslash {
            if units >= WinUncPrefixUnits && raw.Read(raw.Offset(
                p,
                4,
            )) == Utf16UpperU && raw.Read(raw.Offset(p, 5)) == Utf16UpperN &&
                raw.Read(raw.Offset(
                    p,
                    6,
                )) == Utf16UpperC && raw.Read(raw.Offset(p, 7)) == Utf16Backslash {
                if !SameWhenPlain(p, units, WinUncPrefixUnits) {
                    return Narrowed(p, units, out)
                }
                if out.Len() <= WinUncOutPrefixBytes {
                    return out.Len()
                }
                out[0] = b'\\'
                out[1] = b'\\'
                rest := Narrowed(
                    raw.Offset(p, WinUncPrefixUnits),
                    units - WinUncPrefixUnits,
                    mut out[WinUncOutPrefixBytes..],
                )
                return if WinUncOutPrefixBytes + rest >= out.Len() { out.Len() } else { WinUncOutPrefixBytes + rest }
            }
            if units >= WinDriveMinUnits {
                drv := raw.Read(raw.Offset(p, WinExtPrefixUnits))
                is_alpha := (drv >= Utf16UpperA && drv <= Utf16UpperZ) || (drv >= Utf16LowerA && drv <= Utf16LowerZ)
                if is_alpha && raw.Read(raw.Offset(
                    p,
                    WinExtPrefixUnits + 1,
                )) == Utf16Colon && raw.Read(raw.Offset(
                    p,
                    WinExtPrefixUnits + 2,
                )) == Utf16Backslash && SameWhenPlain(p, units, WinDriveMinUnits) {
                    return Narrowed(
                        raw.Offset(p, WinExtPrefixUnits),
                        units - WinExtPrefixUnits,
                        out,
                    )
                }
            }
        }
        return Narrowed(p, units, out)
    }
}

/// RealPath writes the canonical absolute path of p (all symbolic links,
/// junctions and relative segments resolved) into out, returning the byte
/// count written; value == out.Len() means it may be truncated and the caller
/// should retry with a larger buffer. NotFound when p does not exist,
/// InvalidPath for an unrepresentable path; any other error is the OS's.
/// O(path) system calls; allocates pages only for paths over 1,024 UTF-16 units.
export RealPath(p: []u8, out: mut []u8): OsResult {
    if p.Len() == 0 {
        return FailWith(core.SysErr.NotFound)
    }
    var small: [WinSmallPathUnits]u16 = [0; WinSmallPathUnits]
    wp := WidePath(PathOf(p), mut small)
    if wp.err != core.SysErr.None {
        return FailWith(wp.err)
    }
    var h: uint = InvalidHandle
    unsafe "kernel32; wp.p is NUL-terminated" {
        h = CreateFileW(
            wp.p,
            FileReadAttributes,
            ShareAll,
            raw.Null[u8](),
            OpenExisting,
            FlagBackupSemantics,
            0,
        )
        if h == InvalidHandle {
            h = CreateFileW(wp.p, 0, ShareAll, raw.Null[u8](), OpenExisting, FlagBackupSemantics, 0)
        }
        if h == InvalidHandle {
            err := LastCall()
            FreePath(wp)
            return err
        }
    }
    FreePath(wp)
    r := HandlePath(h, out)
    unsafe "h is closed once" {
        _ = CloseHandle(h)
    }
    return r
}

/// HandlePath is RealPath for what h has open, wherever it is now.
/// O(path) system calls; allocates pages only for paths over 1,024 UTF-16 units.
export HandlePath(h: uint, out: mut []u8): OsResult {
    var wbuf: [WinSmallPathUnits]u16 = [0; WinSmallPathUnits]
    unsafe "kernel32; each buffer has the units that are passed, and the pages are given back on every path" {
        n := GetFinalPathNameByHandleW(
            h,
            raw.DataMut(mut wbuf),
            Trunc[u32](WinSmallPathUnits),
            FinalPathNormalizedDos,
        )
        if n == 0 {
            return LastCall()
        }
        if int(n) < WinSmallPathUnits {
            return Ok(i64(StripFinalPrefix(raw.Data(&wbuf), int(n), out)))
        }
        var cap := int(n) + 1
        for _ in 0..WinRealPathMaxTries {
            if cap > MaxPathUnits {
                return FailWith(core.SysErr.InvalidPath)
            }
            bytes := PageRound(cap * SizeOf[u16]())
            m := Reserve(bytes, WinPageAlign)
            if raw.IsNull(m) || !Commit(m, bytes) {
                FreeMap(m, bytes)
                return FailWith(core.SysErr.Other)
            }
            mp := raw.PtrCast[u8, u16](m)
            n2 := GetFinalPathNameByHandleW(h, mp, Trunc[u32](cap), FinalPathNormalizedDos)
            if n2 == 0 {
                err := LastCall()
                FreeMap(m, bytes)
                return err
            }
            if int(n2) < cap {
                wrote := StripFinalPrefix(mp, int(n2), out)
                FreeMap(m, bytes)
                return Ok(i64(wrote))
            }
            FreeMap(m, bytes)
            cap = int(n2) + 1
        }
        return FailWith(core.SysErr.InvalidPath)
    }
}
