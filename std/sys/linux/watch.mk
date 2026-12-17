// Why: fs.Watch needs non-blocking directory and file change notifications on
// Linux without holding blocking-pool threads, so tasks can watch paths and
// cancel cleanly on Scope cancellation.
//
// What: WatchOpen, WatchTryNext, WatchWaitSync and WatchClose over Linux
// inotify (inotify_init1, inotify_add_watch, inotify_rm_watch).
//
// How: opens a non-blocking close-on-exec inotify descriptor and registers a
// watch on the directory (or parent directory when watching a single file,
// filtering events by basename so atomic rename replacement is observed).
// Recursive watches maintain a dynamic watch-descriptor table mapping each
// wd to its relative path prefix and automatically watch newly created
// subdirectories. WatchTryNext drains buffered inotify_event records or makes
// one non-blocking read, returning w.b == 2 when EAGAIN so std.rt waits on
// the descriptor through the task poller (rt.ReadyFd).

import std.core
import std.raw

const InNonBlock: uint = 0x800
const InCloExec: uint = 0x80000
const InModify: u32 = 0x2
const InMovedFrom: u32 = 0x40
const InMovedTo: u32 = 0x80
const InCreate: u32 = 0x100
const InDelete: u32 = 0x200
const InDeleteSelf: u32 = 0x400
const InMoveSelf: u32 = 0x800
const InQOverflow: u32 = 0x4000
const InIgnored: u32 = 0x8000
const InIsDir: u32 = 0x4000_0000

const InWatchMask: uint = uint(InModify | InMovedFrom | InMovedTo | InCreate | InDelete | InDeleteSelf | InMoveSelf)

// WatchDirEntry maps one Linux inotify watch descriptor to its relative prefix
// under the watched root directory.
struct WatchDirEntry {
    wd: i32
    prefix_len: int
    prefix: *u8
    prefix_bytes: int
}

// LinuxWatch holds the pinned state of one open inotify watcher.
struct LinuxWatch {
    fd: uint
    recursive: bool
    is_file: bool
    root_len: int
    root: [4096]u8
    filter_len: int
    filter: [512]u8
    dirs: *WatchDirEntry
    dirs_len: int
    dirs_cap: int
    dirs_bytes: int
    buf_pos: int
    buf_len: int
    buf: [8192]u8
}

WatchStateBytes(): int {
    return PageRound(SizeOf[LinuxWatch]())
}

// WatchAllocPage reserves and commits page-aligned zeroed memory.
WatchAllocPage(bytes: int): *u8 {
    sz := PageRound(bytes)
    p := Reserve(sz, PageSize())
    if raw.IsNull(p) {
        return raw.Null[u8]()
    }
    if !Commit(p, sz) {
        Release(p, sz)
        return raw.Null[u8]()
    }
    return p
}

// WatchAddEntry records (wd, rel) in st.dirs, growing the table as needed.
WatchAddEntry(st: *LinuxWatch, wd: i32, rel: []u8): bool {
    unsafe "st is a live LinuxWatch owned by this call" {
        if (*st).dirs_len == (*st).dirs_cap {
            new_cap := if (*st).dirs_cap == 0 { 16 } else { (*st).dirs_cap * 2 }
            new_bytes := PageRound(new_cap * SizeOf[WatchDirEntry]())
            mem := WatchAllocPage(new_bytes)
            if raw.IsNull(mem) {
                return false
            }
            nd := raw.PtrCast[u8, WatchDirEntry](mem)
            if (*st).dirs_len > 0 {
                raw.Copy(
                    mem,
                    raw.PtrCast[WatchDirEntry, u8]((*st).dirs),
                    (*st).dirs_len * SizeOf[WatchDirEntry](),
                )
            }
            if !raw.IsNull((*st).dirs) {
                Release(raw.PtrCast[WatchDirEntry, u8]((*st).dirs), (*st).dirs_bytes)
            }
            (*st).dirs = nd
            (*st).dirs_cap = new_bytes / SizeOf[WatchDirEntry]()
            (*st).dirs_bytes = new_bytes
        }
        var pmem := raw.Null[u8]()
        var pbytes := 0
        if rel.Len() > 0 {
            pbytes = PageRound(rel.Len())
            pmem = WatchAllocPage(pbytes)
            if raw.IsNull(pmem) {
                return false
            }
            raw.Copy(pmem, raw.Data(rel), rel.Len())
        }
        slot := raw.Offset((*st).dirs, (*st).dirs_len)
        raw.Write(
            slot,
            WatchDirEntry(wd, prefix_len: rel.Len(), prefix: pmem, prefix_bytes: pbytes),
        )
        (*st).dirs_len += 1
        return true
    }
}

WatchFindWd(st: *LinuxWatch, wd: i32): int {
    unsafe "st is a live LinuxWatch" {
        for i in 0..(*st).dirs_len {
            e := raw.Read(raw.Offset((*st).dirs, i))
            if e.wd == wd {
                return i
            }
        }
        return -1
    }
}

WatchDropWd(st: *LinuxWatch, wd: i32) {
    unsafe "st is a live LinuxWatch" {
        idx := WatchFindWd(st, wd)
        if idx < 0 {
            return
        }
        e := raw.Read(raw.Offset((*st).dirs, idx))
        if !raw.IsNull(e.prefix) {
            Release(e.prefix, e.prefix_bytes)
        }
        last := (*st).dirs_len - 1
        if idx != last {
            raw.Write(raw.Offset((*st).dirs, idx), raw.Read(raw.Offset((*st).dirs, last)))
        }
        (*st).dirs_len = last
    }
}

// WatchAddDir registers one directory path (relative prefix rel) with inotify.
WatchAddDir(st: *LinuxWatch, full_c: *u8, rel: []u8): OsResult {
    unsafe "st is a live LinuxWatch; full_c is NUL-terminated" {
        wd := Syscall(Nrs().inotify_add_watch, (*st).fd, raw.Addr(full_c), InWatchMask, 0, 0, 0)
        if IsErr(wd) {
            return ResultCall(wd)
        }
        wdi := Trunc[i32](wd)
        if WatchFindWd(st, wdi) >= 0 {
            return Ok(0)
        }
        if !WatchAddEntry(st, wdi, rel) {
            _ = Syscall(Nrs().inotify_rm_watch, (*st).fd, Trunc[uint](wd), 0, 0, 0, 0)
            return FailWith(core.SysErr.NoSpace)
        }
        return Ok(0)
    }
}

// WatchJoinPath writes base + "/" + rel (NUL-terminated) into out, returning
// the byte length without NUL, or -1 if it does not fit.
WatchJoinPath(base: []u8, rel: []u8, out: mut []u8): int {
    need_sep := base.Len() > 0 && base[base.Len() - 1] != b'/' && rel.Len() > 0
    total := base.Len() + (if need_sep { 1 } else { 0 }) + rel.Len()
    if total + 1 > out.Len() {
        return -1
    }
    var o := 0
    for i in 0..base.Len() {
        out[o] = base[i]
        o += 1
    }
    if need_sep {
        out[o] = b'/'
        o += 1
    }
    for i in 0..rel.Len() {
        out[o] = rel[i]
        o += 1
    }
    out[o] = 0
    return o
}

// WatchScanSubdirs breadth-first registers inotify watches for existing
// subdirectories starting from st.dirs[start_idx].
WatchScanSubdirs(st: *LinuxWatch, start_idx: int) {
    unsafe "st is a live LinuxWatch" {
        var idx := start_idx
        var full: [4096]u8 = [0; 4096]
        var subrel: [4096]u8 = [0; 4096]
        var dent: [4096]u8 = [0; 4096]
        root := raw.Slice(raw.Data(&(*st).root), (*st).root_len)
        for idx < (*st).dirs_len {
            ent := raw.Read(raw.Offset((*st).dirs, idx))
            rel := if ent.prefix_len > 0 { raw.Slice(
                ent.prefix,
                ent.prefix_len,
            ) } else { root[0..0] }
            fl := WatchJoinPath(root, rel, mut full)
            idx += 1
            if fl < 0 {
                continue
            }
            dfd := Syscall(Nrs().openat, AtFdcwd, raw.Addr(raw.Data(&full)),
                ORdOnly | ODirectory() | OCloExec, 0, 0, 0)
            if IsErr(dfd) {
                continue
            }
            for {
                n := Syscall(Nrs().getdents64, Trunc[uint](dfd), raw.Addr(raw.DataMut(mut dent)),
                    Trunc[uint](dent.Len()), 0, 0, 0)
                if n <= 0 {
                    break
                }
                var pos := 0
                for pos < n {
                    rec := raw.Offset(raw.Data(&dent), pos)
                    reclen := int(Get16(rec, 16))
                    if reclen < 24 || pos + reclen > n {
                        break
                    }
                    dtype := raw.Read(raw.Offset(rec, 18))
                    nm := raw.Offset(rec, 19)
                    nlen := CNameLen(nm, reclen - 19)
                    if !IsDots(nm, nlen) {
                        var is_dir := dtype == 4
                        if dtype == 0 {
                            var child_st := Zero[core.IoStat]()
                            if StatInto(
                                Trunc[uint](dfd),
                                nm,
                                AtSymlinkNoFollow | AtNoAutomount,
                                mut child_st,
                            ) == 0 {
                                is_dir = child_st.kind == core.IoKindDir
                            }
                        }
                        if is_dir {
                            name_s := raw.Slice(nm, nlen)
                            srl := WatchJoinPath(rel, name_s, mut subrel)
                            if srl > 0 {
                                var subfull: [4096]u8 = [0; 4096]
                                if WatchJoinPath(root, subrel[0..srl], mut subfull) > 0 {
                                    _ = WatchAddDir(st, raw.Data(&subfull), subrel[0..srl])
                                }
                            }
                        }
                    }
                    pos += reclen
                }
            }
            _ = Syscall(Nrs().close, Trunc[uint](dfd), 0, 0, 0, 0, 0)
        }
    }
}

WatchFreeState(st: *LinuxWatch) {
    unsafe "st is a LinuxWatch allocated by WatchOpen" {
        if !raw.IsNull((*st).dirs) {
            for i in 0..(*st).dirs_len {
                e := raw.Read(raw.Offset((*st).dirs, i))
                if !raw.IsNull(e.prefix) {
                    Release(e.prefix, e.prefix_bytes)
                }
            }
            Release(raw.PtrCast[WatchDirEntry, u8]((*st).dirs), (*st).dirs_bytes)
        }
        _ = Syscall(Nrs().close, (*st).fd, 0, 0, 0, 0, 0)
        Release(raw.PtrCast[LinuxWatch, u8](st), WatchStateBytes())
    }
}

/// WatchOpen starts an inotify watcher for path p (directory or single file).
/// On success value is the WatchState pointer and os is the non-blocking
/// inotify descriptor for poller readiness waits.
/// O(subdirs) when recursive, else O(1); allocates page-backed WatchState.
export WatchOpen(p: []u8, recursive: bool): OsResult {
    if p.Len() == 0 {
        return FailWith(core.SysErr.NotFound)
    }
    var c: [4096]u8 = [0; 4096]
    if !CBytes(p, mut c) {
        return FailWith(core.SysErr.InvalidPath)
    }
    var target_st := Zero[core.IoStat]()
    unsafe "c is NUL-terminated" {
        sr := StatInto(AtFdcwd, raw.Data(&c), 0, mut target_st)
        if IsErr(sr) {
            return ResultCall(sr)
        }
    }
    is_file := target_st.kind != core.IoKindDir
    var watch_dir: [4096]u8 = [0; 4096]
    var watch_dir_len := 0
    var filter_start := 0
    var filter_len := 0
    if is_file {
        var cut := -1
        for i in 0..p.Len() {
            if p[i] == b'/' {
                cut = i
            }
        }
        if cut < 0 {
            watch_dir[0] = b'.'
            watch_dir[1] = 0
            watch_dir_len = 1
            filter_start = 0
            filter_len = p.Len()
        } else {
            dlen := if cut == 0 { 1 } else { cut }
            for i in 0..dlen {
                watch_dir[i] = p[i]
            }
            watch_dir[dlen] = 0
            watch_dir_len = dlen
            filter_start = cut + 1
            filter_len = p.Len() - filter_start
        }
        if filter_len == 0 || filter_len > 512 {
            return FailWith(core.SysErr.InvalidPath)
        }
    } else {
        for i in 0..p.Len() {
            watch_dir[i] = p[i]
        }
        watch_dir[p.Len()] = 0
        watch_dir_len = p.Len()
    }
    var ifd: int = 0
    unsafe "system call" {
        ifd = Syscall(Nrs().inotify_init1, InNonBlock | InCloExec, 0, 0, 0, 0, 0)
        if IsErr(ifd) {
            return ResultCall(ifd)
        }
    }
    mem := WatchAllocPage(WatchStateBytes())
    if raw.IsNull(mem) {
        unsafe "close fd on allocation failure" {
            _ = Syscall(Nrs().close, Trunc[uint](ifd), 0, 0, 0, 0, 0)
        }
        return FailWith(core.SysErr.NoSpace)
    }
    unsafe "mem is a freshly committed zeroed LinuxWatch" {
        st := raw.PtrCast[u8, LinuxWatch](mem)
        (*st).fd = Trunc[uint](ifd)
        (*st).recursive = recursive && !is_file
        (*st).is_file = is_file
        (*st).root_len = watch_dir_len
        for i in 0..watch_dir_len {
            (*st).root[i] = watch_dir[i]
        }
        if is_file {
            (*st).filter_len = filter_len
            for i in 0..filter_len {
                (*st).filter[i] = p[filter_start + i]
            }
        }
        var empty: [0]u8 = [0; 0]
        ar := WatchAddDir(st, raw.Data(&watch_dir), &empty)
        if ar.err != core.SysErr.None {
            WatchFreeState(st)
            return ar
        }
        if (*st).recursive {
            WatchScanSubdirs(st, 0)
        }
        return OsResult(value: Trunc[i64](raw.Addr(mem)), err: core.SysErr.None, os: i64(ifd))
    }
}

WatchNameEq(a: []u8, b: []u8): bool {
    if a.Len() != b.Len() {
        return false
    }
    for i in 0..a.Len() {
        if a[i] != b[i] {
            return false
        }
    }
    return true
}

const InotifyHeaderBytes: int = 16
const LinuxWatchPathMax: int = 4096
const LinuxWatchEagain: int = -11
const LinuxWatchNeedBuf: i64 = 1
const LinuxWatchWouldBlock: i64 = 2

WatchMapKind(mask: u32): u32 {
    if (mask & InQOverflow) != 0 {
        return core.IoWatchOverflow
    }
    if (mask & InCreate) != 0 {
        return core.IoWatchCreate
    }
    if (mask & (InMovedFrom | InMovedTo | InMoveSelf)) != 0 {
        return core.IoWatchRename
    }
    if (mask & (InDelete | InDeleteSelf)) != 0 {
        return core.IoWatchRemove
    }
    return core.IoWatchModify
}

/// WatchTryNext pops the next queued inotify event or performs one non-blocking
/// read on the inotify descriptor. On success: w.b == 0 means an event was
/// written to out (value = path length, w.a = IoWatch*); w.b == 1 means out is
/// too short (value = needed length, event remains queued); w.b == 2 means
/// EAGAIN (caller waits on the inotify fd).
/// O(1) system calls; allocates pages only when a recursive watch discovers a
/// new subdirectory.
export WatchTryNext(state: uint, out: mut []u8, w: mut core.IoWords): OsResult {
    if state == 0 {
        return FailWith(core.SysErr.Closed)
    }
    unsafe "state is a live LinuxWatch from WatchOpen" {
        st := raw.FromAddr[LinuxWatch](state)
        for {
            for (*st).buf_pos + InotifyHeaderBytes <= (*st).buf_len {
                rec := raw.Offset(raw.Data(&(*st).buf), (*st).buf_pos)
                wd := Trunc[i32](Get32(rec, 0))
                mask := Get32(rec, 4)
                nfield := int(Get32(rec, 12))
                step := InotifyHeaderBytes + nfield
                if step < InotifyHeaderBytes || (*st).buf_pos + step > (*st).buf_len {
                    (*st).buf_pos = (*st).buf_len
                    break
                }
                if (mask & InIgnored) != 0 {
                    WatchDropWd(st, wd)
                    (*st).buf_pos += step
                    if (*st).dirs_len == 0 {
                        return FailWith(core.SysErr.NotFound)
                    }
                    continue
                }
                if (mask & InQOverflow) != 0 {
                    (*st).buf_pos += step
                    w.a = i64(core.IoWatchOverflow)
                    w.b = 0
                    return Ok(0)
                }
                var nlen := 0
                if nfield > 0 {
                    nlen = CNameLen(raw.Offset(rec, InotifyHeaderBytes), nfield)
                }
                name := if nlen > 0 { raw.Slice(
                    raw.Offset(rec, InotifyHeaderBytes),
                    nlen,
                ) } else { out[0..0] }
                if (*st).is_file {
                    flt := raw.Slice(raw.Data(&(*st).filter), (*st).filter_len)
                    if !WatchNameEq(name, flt) {
                        (*st).buf_pos += step
                        continue
                    }
                }
                var rel_buf: [LinuxWatchPathMax]u8 = [0; LinuxWatchPathMax]
                var total := nlen
                di := WatchFindWd(st, wd)
                if di >= 0 {
                    ent := raw.Read(raw.Offset((*st).dirs, di))
                    if ent.prefix_len > 0 {
                        pref := raw.Slice(ent.prefix, ent.prefix_len)
                        if nlen > 0 {
                            total = ent.prefix_len + 1 + nlen
                            if total <= rel_buf.Len() {
                                for i in 0..ent.prefix_len {
                                    rel_buf[i] = pref[i]
                                }
                                rel_buf[ent.prefix_len] = b'/'
                                for i in 0..nlen {
                                    rel_buf[ent.prefix_len + 1 + i] = name[i]
                                }
                            }
                        } else {
                            total = ent.prefix_len
                            if total <= rel_buf.Len() {
                                for i in 0..ent.prefix_len {
                                    rel_buf[i] = pref[i]
                                }
                            }
                        }
                    } else if nlen <= rel_buf.Len() {
                        for i in 0..nlen {
                            rel_buf[i] = name[i]
                        }
                    }
                } else if nlen <= rel_buf.Len() {
                    for i in 0..nlen {
                        rel_buf[i] = name[i]
                    }
                }
                if total == 0 && (mask & InDeleteSelf) != 0 {
                    (*st).buf_pos += step
                    continue
                }
                if total > rel_buf.Len() {
                    (*st).buf_pos += step
                    w.a = i64(core.IoWatchOverflow)
                    w.b = 0
                    return Ok(0)
                }
                if total > out.Len() {
                    w.b = LinuxWatchNeedBuf
                    return Ok(i64(total))
                }
                for i in 0..total {
                    out[i] = rel_buf[i]
                }
                // Dynamically watch newly created subdirectories in recursive mode.
                if (*st).recursive && (mask & InIsDir) != 0 && (mask & (InCreate | InMovedTo)) != 0 && total > 0 {
                    root := raw.Slice(raw.Data(&(*st).root), (*st).root_len)
                    var full: [LinuxWatchPathMax]u8 = [0; LinuxWatchPathMax]
                    if WatchJoinPath(root, rel_buf[0..total], mut full) > 0 {
                        before := (*st).dirs_len
                        if WatchAddDir(
                            st,
                            raw.Data(&full),
                            rel_buf[0..total],
                        ).err == core.SysErr.None &&
                            (*st).dirs_len > before {
                            WatchScanSubdirs(st, before)
                        }
                    }
                }
                (*st).buf_pos += step
                w.a = i64(WatchMapKind(mask))
                w.b = 0
                return Ok(i64(total))
            }
            (*st).buf_pos = 0
            (*st).buf_len = 0
            if (*st).dirs_len == 0 {
                return FailWith(core.SysErr.NotFound)
            }
            r := Syscall(Nrs().read, (*st).fd, raw.Addr(raw.DataMut(mut (*st).buf)),
                Trunc[uint]((*st).buf.Len()), 0, 0, 0)
            if r == Eintr {
                continue
            }
            if r == LinuxWatchEagain {
                w.b = LinuxWatchWouldBlock
                return Ok(0)
            }
            if IsErr(r) {
                return ResultCall(r)
            }
            if r == 0 {
                w.b = 2
                return Ok(0)
            }
            (*st).buf_len = r
        }
    }
}

/// WatchWaitSync blocks until the inotify descriptor is readable (used only
/// off a task stack where the task poller is unavailable).
/// O(1) system calls; allocates nothing.
export WatchWaitSync(state: uint): OsResult {
    if state == 0 {
        return FailWith(core.SysErr.Closed)
    }
    unsafe "state is a live LinuxWatch" {
        st := raw.FromAddr[LinuxWatch](state)
        var pfd: [2]u32 = [Trunc[u32]((*st).fd), 1]
        for {
            r := Syscall(Nrs().ppoll, raw.Addr(raw.DataMut(mut pfd)), 1, 0, 0, 8, 0)
            if r == Eintr {
                continue
            }
            if IsErr(r) {
                return ResultCall(r)
            }
            return Ok(0)
        }
    }
}

/// WatchClose closes the inotify descriptor and releases all memory owned by
/// state. Safe to call with 0.
/// O(watched subdirs); frees all pages owned by the watcher.
export WatchClose(state: uint) {
    if state == 0 {
        return
    }
    unsafe "state is a live LinuxWatch from WatchOpen" {
        WatchFreeState(raw.FromAddr[LinuxWatch](state))
    }
}
