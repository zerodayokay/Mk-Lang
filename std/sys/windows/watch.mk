// Why: fs.Watch needs non-blocking directory and file change notifications on
// Windows without stalling scheduler carriers or leaking overlapped buffers
// when a waiting task is cancelled.
//
// What: WatchOpen, WatchTryNext, WatchWaitSync and WatchClose over
// ReadDirectoryChangesW with asynchronous OVERLAPPED I/O and a manual-reset
// kernel event.
//
// How: opens the directory (or parent directory when watching a single file,
// filtering events case-insensitively by basename) with FILE_LIST_DIRECTORY
// and FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OVERLAPPED, creates a manual-
// reset event, and arms the first ReadDirectoryChangesW immediately in
// WatchOpen so changes right after Watch returns are never missed.
// WatchTryNext parses FILE_NOTIFY_INFORMATION records from the pinned
// page-backed state buffer and returns w.b == 2 when ERROR_IO_INCOMPLETE so
// std.rt suspends on the event via rt.ObjectWait (RegisterWaitForSingleObject
// on the Windows poller). WatchClose cancels any pending I/O with CancelIoEx
// and drains GetOverlappedResult before freeing the buffer.

import std.core
import std.raw

const WatchNotifyFilter: u32 = 0x01 | 0x02 | 0x08 | 0x10
const WatchErrIoIncomplete: u32 = 996
const WatchErrIoPending: u32 = 997
const WatchErrNotifyEnumDir: u32 = 1022
const WatchBufSize: int = 16384
const WinWatchFilterCap: int = 1024
const WinWatchNarrowCap: int = 4096
const WinWatchSmallUnits: int = 1024
const WinWatchNotifyHdrBytes: int = 12
const WinWatchActionAdded: u32 = 1
const WinWatchActionRemoved: u32 = 2
const WinWatchActionRenamedOld: u32 = 4
const WinWatchActionRenamedNew: u32 = 5
const WinWatchNeedBuf: i64 = 1
const WinWatchWouldBlock: i64 = 2
const WinWatchFullTries: int = 4
const WinWatchPageAlign: int = 4096
const WinUtf16Slash: u16 = 0x002F
const WinUtf16Backslash: u16 = 0x005C
const WinUtf16Colon: u16 = 0x003A

// WinWatch holds the pinned state of one open ReadDirectoryChangesW watcher.
struct WinWatch {
    dir_h: uint
    ev: uint
    ov: [4]u64
    pending: bool
    recursive: bool
    is_file: bool
    filter_len: int
    filter: [WinWatchFilterCap]u8
    buf_off: int
    buf_len: int
    buf: [WatchBufSize]u8
}

WinWatchBytes(): int {
    return PageRound(SizeOf[WinWatch]())
}

// WinWatchArm starts one asynchronous ReadDirectoryChangesW on st.
WinWatchArm(st: *WinWatch): OsResult {
    unsafe "st is a pinned WinWatch whose buf and ov stay alive until CancelIoEx + GetOverlappedResult" {
        if ResetEvent((*st).ev) == 0 {
            return LastCall()
        }
        (*st).ov[0] = 0
        (*st).ov[1] = 0
        (*st).ov[2] = 0
        (*st).ov[3] = u64((*st).ev)
        ovp := raw.PtrCast[u64, u8](raw.DataMut(mut (*st).ov))
        sub: i32 = if (*st).recursive { 1 } else { 0 }
        if ReadDirectoryChangesW((*st).dir_h, raw.DataMut(mut (*st).buf), Trunc[u32](WatchBufSize), sub,
            WatchNotifyFilter, raw.Null[u32](), ovp, raw.Null[u8]()) == 0 {
            return LastCall()
        }
        (*st).pending = true
        return Ok(0)
    }
}

WinAsciiLower(c: u8): u8 {
    return if c >= b'A' && c <= b'Z' { c + 32 } else { c }
}

WinNameMatch(a: []u8, b: []u8): bool {
    if a.Len() != b.Len() {
        return false
    }
    for i in 0..a.Len() {
        if WinAsciiLower(a[i]) != WinAsciiLower(b[i]) {
            return false
        }
    }
    return true
}

WinWatchMapAction(action: u32): u32 {
    if action == WinWatchActionAdded {
        return core.IoWatchCreate
    }
    if action == WinWatchActionRemoved {
        return core.IoWatchRemove
    }
    if action == WinWatchActionRenamedOld || action == WinWatchActionRenamedNew {
        return core.IoWatchRename
    }
    return core.IoWatchModify
}

// WinWatchOpenParent splits the resolved wide path full_w[0..flen] into its
// parent directory handle and UTF-8 basename in filter_buf.
WinWatchOpenParent(full_w: *u16, flen: int, filter_buf: mut []u8, filter_len: mut int): OsResult {
    unsafe "full_w holds flen + 1 mutable UTF-16 code units" {
        var cut := -1
        for i in 0..flen {
            u := raw.Read(raw.Offset(full_w, i))
            if u == WinUtf16Backslash || u == WinUtf16Slash {
                cut = i
            }
        }
        if cut < 0 || cut + 1 >= flen {
            return FailWith(core.SysErr.InvalidPath)
        }
        n := Narrowed(raw.Offset(full_w, cut + 1), flen - (cut + 1), filter_buf)
        if n == 0 || n >= filter_buf.Len() {
            return FailWith(core.SysErr.InvalidPath)
        }
        *filter_len = n
        var dir_end := cut
        if cut == 0 || (cut == 2 && raw.Read(raw.Offset(full_w, 1)) == WinUtf16Colon) {
            dir_end = cut + 1
        }
        raw.Write(raw.Offset(full_w, dir_end), 0)
        h := CreateFileW(full_w, FileListDirectory, ShareAll, raw.Null[u8](), OpenExisting,
            FlagBackupSemantics | FlagOverlapped, 0)
        if h == InvalidHandle {
            return LastCall()
        }
        return Ok(Trunc[i64](h))
    }
}

WinWatchFree(st: *WinWatch) {
    unsafe "st is a pinned WinWatch allocated by WatchOpen" {
        if (*st).pending {
            ovp := raw.PtrCast[u64, u8](raw.DataMut(mut (*st).ov))
            _ = CancelIoEx((*st).dir_h, ovp)
            var done: u32 = 0
            _ = GetOverlappedResult((*st).dir_h, ovp, raw.OfMut(mut done), 1)
            (*st).pending = false
        }
        if (*st).ev != 0 {
            _ = CloseHandle((*st).ev)
        }
        if (*st).dir_h != 0 && (*st).dir_h != InvalidHandle {
            _ = CloseHandle((*st).dir_h)
        }
        Release(raw.PtrCast[WinWatch, u8](st), WinWatchBytes())
    }
}

/// WatchOpen opens a ReadDirectoryChangesW watcher on path p (directory or
/// single file) and arms the first asynchronous notification request. On
/// success value is the WinWatch pointer and os is the manual-reset event
/// handle for rt.ObjectWait.
/// O(1) system calls; allocates page-backed WinWatch.
export WatchOpen(p: []u8, recursive: bool): OsResult {
    if p.Len() == 0 {
        return FailWith(core.SysErr.NotFound)
    }
    var small: [1024]u16 = [0; 1024]
    wp := WidePath(PathOf(p), mut small)
    if wp.err != core.SysErr.None {
        return FailWith(wp.err)
    }
    var attr: u32 = InvalidAttributes
    unsafe "kernel32; wp.p is NUL-terminated" {
        attr = GetFileAttributesW(wp.p)
        if attr == InvalidAttributes {
            err := LastCall()
            FreePath(wp)
            return err
        }
    }
    is_file := (attr & AttributeDirectory) == 0
    var dir_h: uint = InvalidHandle
    var filter_buf: [WinWatchFilterCap]u8 = [0; WinWatchFilterCap]
    var filter_len := 0
    if !is_file {
        unsafe "kernel32; wp.p is NUL-terminated" {
            dir_h = CreateFileW(wp.p, FileListDirectory, ShareAll, raw.Null[u8](), OpenExisting,
                FlagBackupSemantics | FlagOverlapped, 0)
            if dir_h == InvalidHandle {
                err := LastCall()
                FreePath(wp)
                return err
            }
        }
        FreePath(wp)
    } else {
        FreePath(wp)
        var raw_small: [WinWatchSmallUnits]u16 = [0; WinWatchSmallUnits]
        wg := WideGrown(PathOf(p), mut raw_small)
        if wg.err != core.SysErr.None {
            return FailWith(wg.err)
        }
        var full_w: [WinWatchSmallUnits]u16 = [0; WinWatchSmallUnits]
        var flen: u32 = 0
        unsafe "kernel32; wg.p is NUL-terminated" {
            flen = GetFullPathNameW(
                wg.p,
                Trunc[u32](WinWatchSmallUnits),
                raw.DataMut(mut full_w),
                raw.Null[u8](),
            )
        }
        if flen == 0 {
            FreePath(wg)
            return LastCall()
        }
        if int(flen) < WinWatchSmallUnits {
            FreePath(wg)
            pr := WinWatchOpenParent(
                raw.DataMut(mut full_w),
                int(flen),
                mut filter_buf,
                mut filter_len,
            )
            if pr.err != core.SysErr.None {
                return pr
            }
            dir_h = Trunc[uint](pr.value)
        } else {
            var cap := int(flen) + 1
            var opened := false
            for _ in 0..WinWatchFullTries {
                if cap > MaxPathUnits {
                    FreePath(wg)
                    return FailWith(core.SysErr.InvalidPath)
                }
                mbytes := PageRound(cap * SizeOf[u16]())
                mp_raw := Reserve(mbytes, WinWatchPageAlign)
                if raw.IsNull(mp_raw) || !Commit(mp_raw, mbytes) {
                    FreeMap(mp_raw, mbytes)
                    FreePath(wg)
                    return FailWith(core.SysErr.Other)
                }
                unsafe "mp_raw holds cap committed UTF-16 code units" {
                    mp := raw.PtrCast[u8, u16](mp_raw)
                    n2 := GetFullPathNameW(wg.p, Trunc[u32](cap), mp, raw.Null[u8]())
                    if n2 == 0 {
                        err := LastCall()
                        FreeMap(mp_raw, mbytes)
                        FreePath(wg)
                        return err
                    }
                    if int(n2) < cap {
                        pr := WinWatchOpenParent(mp, int(n2), mut filter_buf, mut filter_len)
                        FreeMap(mp_raw, mbytes)
                        FreePath(wg)
                        if pr.err != core.SysErr.None {
                            return pr
                        }
                        dir_h = Trunc[uint](pr.value)
                        opened = true
                        break
                    }
                    FreeMap(mp_raw, mbytes)
                    cap = int(n2) + 1
                }
            }
            if !opened {
                FreePath(wg)
                return FailWith(core.SysErr.InvalidPath)
            }
        }
    }
    var ev: uint = 0
    unsafe "kernel32" {
        ev = CreateEventW(raw.Null[u8](), 1, 0, raw.Null[u16]())
        if ev == 0 {
            err := LastCall()
            _ = CloseHandle(dir_h)
            return err
        }
    }
    sz := WinWatchBytes()
    mem := Reserve(sz, WinWatchPageAlign)
    if raw.IsNull(mem) || !Commit(mem, sz) {
        FreeMap(mem, sz)
        unsafe "cleanup handles" {
            _ = CloseHandle(ev)
            _ = CloseHandle(dir_h)
        }
        return FailWith(core.SysErr.NoSpace)
    }
    unsafe "mem is a freshly committed zeroed WinWatch" {
        st := raw.PtrCast[u8, WinWatch](mem)
        (*st).dir_h = dir_h
        (*st).ev = ev
        (*st).recursive = recursive && !is_file
        (*st).is_file = is_file
        (*st).filter_len = filter_len
        for i in 0..filter_len {
            (*st).filter[i] = filter_buf[i]
        }
        arm := WinWatchArm(st)
        if arm.err != core.SysErr.None {
            WinWatchFree(st)
            return arm
        }
        return OsResult(value: Trunc[i64](raw.Addr(mem)), err: core.SysErr.None, os: Trunc[i64](ev))
    }
}

/// WatchTryNext pops the next buffered FILE_NOTIFY_INFORMATION event or checks
/// the pending overlapped ReadDirectoryChangesW without blocking. On success:
/// w.b == 0 means an event was written to out (value = path length, w.a =
/// IoWatch*); w.b == 1 means out is too short (value = needed length, event
/// remains queued); w.b == 2 means ERROR_IO_INCOMPLETE (caller waits on the
/// event handle via rt.ObjectWait).
/// O(1) system calls; allocates nothing.
export WatchTryNext(state: uint, out: mut []u8, w: mut core.IoWords): OsResult {
    if state == 0 {
        return FailWith(core.SysErr.Closed)
    }
    unsafe "state is a live WinWatch from WatchOpen" {
        st := raw.FromAddr[WinWatch](state)
        for {
            for (*st).buf_off + WinWatchNotifyHdrBytes <= (*st).buf_len {
                base := raw.Offset(raw.Data(&(*st).buf), (*st).buf_off)
                next_off := int(Get32(base, 0))
                action := Get32(base, 4)
                name_bytes := int(Get32(base, 8))
                if name_bytes < 0 || (*st).buf_off + WinWatchNotifyHdrBytes + name_bytes > (*st).buf_len {
                    (*st).buf_off = (*st).buf_len
                    break
                }
                units := name_bytes / SizeOf[u16]()
                var tmp: [WinWatchNarrowCap]u8 = [0; WinWatchNarrowCap]
                n := Narrowed(
                    raw.PtrCast[u8, u16](raw.Offset(base, WinWatchNotifyHdrBytes)),
                    units,
                    mut tmp,
                )
                // Narrowed returns tmp.Len() when the UTF-8 path does not fit;
                // emit Overflow rather than truncated or NUL-filled bytes.
                if n >= tmp.Len() {
                    if next_off == 0 || (*st).buf_off + next_off <= (*st).buf_off {
                        (*st).buf_off = (*st).buf_len
                    } else {
                        (*st).buf_off += next_off
                    }
                    w.a = i64(core.IoWatchOverflow)
                    w.b = 0
                    return Ok(0)
                }
                if (*st).is_file {
                    flt := raw.Slice(raw.Data(&(*st).filter), (*st).filter_len)
                    if !WinNameMatch(tmp[0..n], flt) {
                        if next_off == 0 || (*st).buf_off + next_off <= (*st).buf_off {
                            (*st).buf_off = (*st).buf_len
                        } else {
                            (*st).buf_off += next_off
                        }
                        continue
                    }
                }
                if n > out.Len() {
                    w.b = WinWatchNeedBuf
                    return Ok(i64(n))
                }
                for i in 0..n {
                    out[i] = tmp[i]
                }
                if next_off == 0 || (*st).buf_off + next_off <= (*st).buf_off {
                    (*st).buf_off = (*st).buf_len
                } else {
                    (*st).buf_off += next_off
                }
                w.a = i64(WinWatchMapAction(action))
                w.b = 0
                return Ok(i64(n))
            }
            (*st).buf_off = 0
            (*st).buf_len = 0
            if !(*st).pending {
                arm := WinWatchArm(st)
                if arm.err != core.SysErr.None {
                    return arm
                }
            }
            var bytes: u32 = 0
            ovp := raw.PtrCast[u64, u8](raw.DataMut(mut (*st).ov))
            if GetOverlappedResult((*st).dir_h, ovp, raw.OfMut(mut bytes), 0) == 0 {
                e := GetLastError()
                if e == WatchErrIoIncomplete || e == WatchErrIoPending {
                    w.b = WinWatchWouldBlock
                    return Ok(0)
                }
                (*st).pending = false
                if e == WatchErrNotifyEnumDir {
                    _ = WinWatchArm(st)
                    w.a = i64(core.IoWatchOverflow)
                    w.b = 0
                    return Ok(0)
                }
                return FailCall(e)
            }
            (*st).pending = false
            if bytes == 0 {
                _ = WinWatchArm(st)
                w.a = i64(core.IoWatchOverflow)
                w.b = 0
                return Ok(0)
            }
            (*st).buf_len = int(bytes)
            (*st).buf_off = 0
        }
    }
}

/// WatchWaitSync blocks until the overlapped ReadDirectoryChangesW event
/// signals (used only off a task stack where rt.ObjectWait is unavailable).
/// O(1) system calls; allocates nothing.
export WatchWaitSync(state: uint): OsResult {
    if state == 0 {
        return FailWith(core.SysErr.Closed)
    }
    unsafe "state is a live WinWatch" {
        st := raw.FromAddr[WinWatch](state)
        r := WaitForSingleObject((*st).ev, Infinite)
        if r == WaitFailed {
            return LastCall()
        }
        return Ok(0)
    }
}

/// WatchClose cancels any pending ReadDirectoryChangesW, waits for the kernel
/// to release its overlapped buffer, closes both handles and frees state.
/// Safe to call with 0. O(1) system calls.
export WatchClose(state: uint) {
    if state == 0 {
        return
    }
    unsafe "state is a live WinWatch from WatchOpen" {
        WinWatchFree(raw.FromAddr[WinWatch](state))
    }
}
