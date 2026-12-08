// Why: fs.Watch needs non-blocking directory and file change notifications on
// macOS that integrate with the kqueue poller and respect Scope cancellation.
//
// What: WatchOpen, WatchTryNext, WatchWaitSync and WatchClose over a private
// kqueue EVFILT_VNODE watcher with directory snapshot diffing.
//
// How: opens the watched target with O_EVTONLY | O_CLOEXEC, attaches an
// EVFILT_VNODE watch on a dedicated kqueue descriptor (readable whenever a
// vnode note fires, so std.rt waits non-blockingly via rt.ReadyFd), and diffs
// directory entries (or single-file stat metadata) against the last snapshot
// to report Create, Modify, Remove and Rename events cleanly.

import std.core
import std.raw
import std.sys.lc

const MacOEvtonly: i32 = 0x8000
const MacFiltVnode: u16 = 0xFFFC
const MacNoteDelete: u32 = 0x01
const MacNoteWrite: u32 = 0x02
const MacNoteExtend: u32 = 0x04
const MacNoteAttrib: u32 = 0x08
const MacNoteRename: u32 = 0x20
const MacNoteRevoke: u32 = 0x40
const MacVnodeNotes: u32 = MacNoteDelete | MacNoteWrite | MacNoteExtend | MacNoteAttrib | MacNoteRename | MacNoteRevoke

const MacSnapMax: int = 256
const MacEvMax: int = 256

struct MacSnapEnt {
    name_len: int
    name: [128]u8
    size: i64
    mtime: i64
    kind: u32
}

struct MacWatchEv {
    kind: u32
    name_len: int
    name: [128]u8
}

struct MacWatch {
    kq: i32
    fd: i32
    recursive: bool
    is_file: bool
    root_len: int
    root: [1024]u8
    snap_len: int
    snap: [256]MacSnapEnt
    file_size: i64
    file_mtime: i64
    ev_head: int
    ev_tail: int
    evs: [256]MacWatchEv
}

MacWatchBytes(): int {
    ps := PageSize()
    sz := SizeOf[MacWatch]()
    return (sz + ps - 1) / ps * ps
}

MacPushEv(st: *MacWatch, kind: u32, name: []u8) {
    unsafe "st is a live MacWatch" {
        if (*st).ev_tail >= MacEvMax {
            if (*st).ev_tail > (*st).ev_head {
                (*st).evs[(*st).ev_tail - 1].kind = core.IoWatchOverflow
                (*st).evs[(*st).ev_tail - 1].name_len = 0
            }
            return
        }
        i := (*st).ev_tail
        (*st).evs[i].kind = kind
        n := if name.Len() > 128 { 128 } else { name.Len() }
        (*st).evs[i].name_len = n
        for k in 0..n {
            (*st).evs[i].name[k] = name[k]
        }
        (*st).ev_tail += 1
    }
}

MacBytesEq(a: []u8, b: []u8): bool {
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

MacScanDir(path_c: *u8, out: *MacSnapEnt): int {
    unsafe "path_c is NUL-terminated; out holds MacSnapMax entries" {
        dfd := open(path_c, ORdOnly | ODirectory | OCloExec, 0)
        if dfd < 0 {
            return 0
        }
        dir := fdopendir(dfd)
        if raw.IsNull(dir) {
            _ = lc.CloseFd(dfd)
            return 0
        }
        var count := 0
        for count < MacSnapMax {
            ent := readdir(dir)
            if raw.IsNull(ent) {
                break
            }
            nm := if Target.arch == Arch.Arm64 { raw.Offset(ent, 21) } else { raw.Offset(ent, 8) }
            nlen := if Target.arch == Arch.Arm64 { int(Get16(ent, 18)) } else { int(raw.Read(raw.Offset(ent, 7))) }
            if nlen <= 0 || nlen > 128 {
                continue
            }
            if (nlen == 1 && raw.Read(nm) == b'.') ||
                (nlen == 2 && raw.Read(nm) == b'.' && raw.Read(raw.Offset(nm, 1)) == b'.') {
                continue
            }
            var cst: [18]u64 = [0; 18]
            var io_st := core.IoStat(kind: 0, size: 0, modified: 0)
            if FsStatAt(dfd, nm, FsAtSymlinkNoFollow, mut cst) == 0 {
                FsStatInto(&cst, mut io_st)
            }
            dst := raw.Offset(out, count)
            (*dst).name_len = nlen
            for k in 0..nlen {
                (*dst).name[k] = raw.Read(raw.Offset(nm, k))
            }
            (*dst).size = io_st.size
            (*dst).mtime = io_st.modified
            (*dst).kind = io_st.kind
            count += 1
        }
        _ = closedir(dir)
        return count
    }
}

MacDiffDir(st: *MacWatch) {
    unsafe "st is a live MacWatch" {
        ps := PageSize()
        snap_bytes := ((MacSnapMax * SizeOf[MacSnapEnt]() + ps - 1) / ps) * ps
        mem := Map(raw.Null[u8](), snap_bytes, ProtRW, 0)
        if raw.IsNull(mem) {
            var empty: [0]u8 = [0; 0]
            MacPushEv(st, core.IoWatchOverflow, empty[..])
            return
        }
        cur := raw.PtrCast[u8, MacSnapEnt](mem)
        cur_n := MacScanDir(raw.Data((*st).root[..]), cur)
        // Created or modified entries.
        for i in 0..cur_n {
            ce := raw.Offset(cur, i)
            cname := raw.Slice(raw.Data((*ce).name[..]), (*ce).name_len)
            var found := -1
            for j in 0..(*st).snap_len {
                oname := raw.Slice(raw.Data((*st).snap[j].name[..]), (*st).snap[j].name_len)
                if MacBytesEq(cname, oname) {
                    found = j
                    break
                }
            }
            if found < 0 {
                MacPushEv(st, core.IoWatchCreate, cname)
            } else if (*ce).size != (*st).snap[found].size || (*ce).mtime != (*st).snap[found].mtime {
                MacPushEv(st, core.IoWatchModify, cname)
            }
        }
        // Removed entries.
        for j in 0..(*st).snap_len {
            oname := raw.Slice(raw.Data((*st).snap[j].name[..]), (*st).snap[j].name_len)
            var found := false
            for i in 0..cur_n {
                ce := raw.Offset(cur, i)
                cname := raw.Slice(raw.Data((*ce).name[..]), (*ce).name_len)
                if MacBytesEq(oname, cname) {
                    found = true
                    break
                }
            }
            if !found {
                MacPushEv(st, core.IoWatchRemove, oname)
            }
        }
        (*st).snap_len = cur_n
        for i in 0..cur_n {
            (*st).snap[i] = raw.Read(raw.Offset(cur, i))
        }
        Unmap(mem, snap_bytes)
    }
}

/// WatchOpen starts a kqueue EVFILT_VNODE watcher for path p on macOS. On
/// success value is the MacWatch pointer and os is the kqueue descriptor for
/// poller readiness waits.
/// O(entries) for initial snapshot; allocates page-backed MacWatch.
export WatchOpen(p: []u8, recursive: bool): OsResult {
    if p.Len() == 0 {
        return FailWith(core.SysErr.NotFound)
    }
    var c: [1024]u8 = [0; 1024]
    if !FsCBytes(p, mut c[..]) {
        return FailWith(core.SysErr.InvalidPath)
    }
    var st_raw: [18]u64 = [0; 18]
    var io_st := core.IoStat(kind: 0, size: 0, modified: 0)
    unsafe "c is NUL-terminated" {
        if FsStatAt(FsAtFdcwd, raw.Data(c[..]), 0, mut st_raw) != 0 {
            return FsFailCall(Errno())
        }
    }
    FsStatInto(&st_raw, mut io_st)
    is_file := io_st.kind != core.IoKindDir
    var fd: i32 = -1
    var kq: i32 = -1
    unsafe "libSystem; c is NUL-terminated" {
        fd = open(raw.Data(c[..]), MacOEvtonly | OCloExec, 0)
        if fd < 0 {
            return FsFailCall(Errno())
        }
        kq = kqueue()
        if kq < 0 {
            err := FsFailCall(Errno())
            _ = lc.CloseFd(fd)
            return err
        }
        _ = fcntl(kq, FSetFd, FdCloExec)
        var ch: [4]u64 = [0; 4]
        chp := raw.PtrCast[u64, u8](raw.DataMut(mut ch[..]))
        Put64(chp, 0, Trunc[u64](i64(fd)))
        Put16(chp, 8, MacFiltVnode)
        Put16(chp, 10, EvAdd | EvClear)
        Put32(chp, 12, MacVnodeNotes)
        if kevent(kq, chp, 1, raw.Null[u8](), 0, raw.Null[i64]()) < 0 {
            err := FsFailCall(Errno())
            _ = lc.CloseFd(kq)
            _ = lc.CloseFd(fd)
            return err
        }
    }
    bytes := MacWatchBytes()
    mem := Map(raw.Null[u8](), bytes, ProtRW, 0)
    if raw.IsNull(mem) {
        unsafe "cleanup descriptors" {
            _ = lc.CloseFd(kq)
            _ = lc.CloseFd(fd)
        }
        return FailWith(core.SysErr.NoSpace)
    }
    unsafe "mem is a fresh zeroed MacWatch" {
        st := raw.PtrCast[u8, MacWatch](mem)
        (*st).kq = kq
        (*st).fd = fd
        (*st).recursive = recursive && !is_file
        (*st).is_file = is_file
        (*st).root_len = p.Len()
        for i in 0..p.Len() {
            (*st).root[i] = p[i]
        }
        (*st).root[p.Len()] = 0
        if is_file {
            (*st).file_size = io_st.size
            (*st).file_mtime = io_st.modified
        } else {
            (*st).snap_len = MacScanDir(raw.Data((*st).root[..]), raw.DataMut(mut (*st).snap[..]))
        }
        return OsResult(value: Trunc[i64](raw.Addr(mem)), err: core.SysErr.None, os: i64(kq))
    }
}

/// WatchTryNext pops the next queued macOS watch event or polls the kqueue
/// descriptor non-blockingly and diffs the directory snapshot.
/// O(entries) when a vnode event fires; allocates transient diff pages.
export WatchTryNext(state: uint, out: mut []u8, w: mut core.IoWords): OsResult {
    if state == 0 {
        return FailWith(core.SysErr.Closed)
    }
    unsafe "state is a live MacWatch from WatchOpen" {
        st := raw.FromAddr[MacWatch](state)
        for {
            if (*st).ev_head < (*st).ev_tail {
                ev := (*st).evs[(*st).ev_head]
                if ev.name_len > out.Len() {
                    w.b = 1
                    return Ok(i64(ev.name_len))
                }
                for i in 0..ev.name_len {
                    out[i] = ev.name[i]
                }
                (*st).ev_head += 1
                if (*st).ev_head == (*st).ev_tail {
                    (*st).ev_head = 0
                    (*st).ev_tail = 0
                }
                w.a = i64(ev.kind)
                w.b = 0
                return Ok(i64(ev.name_len))
            }
            var evs: [4]u64 = [0; 4]
            var ts: [2]i64 = [0, 0]
            evp := raw.PtrCast[u64, u8](raw.DataMut(mut evs[..]))
            n := kevent((*st).kq, raw.Null[u8](), 0, evp, 1, raw.DataMut(mut ts[..]))
            if n < 0 {
                e := Errno()
                if e == Eintr {
                    continue
                }
                return FsFailCall(e)
            }
            if n == 0 {
                w.b = 2
                return Ok(0)
            }
            fflags := Get32(evp, 12)
            if (*st).is_file {
                var cut := -1
                for i in 0..(*st).root_len {
                    if (*st).root[i] == b'/' {
                        cut = i
                    }
                }
                nm := raw.Slice(raw.Offset(raw.Data((*st).root[..]), cut + 1), (*st).root_len - (cut + 1))
                kind := if (fflags & MacNoteDelete) != 0 {
                    core.IoWatchRemove
                } else if (fflags & MacNoteRename) != 0 {
                    core.IoWatchRename
                } else {
                    core.IoWatchModify
                }
                MacPushEv(st, kind, nm)
            } else {
                MacDiffDir(st)
                if (*st).ev_head == (*st).ev_tail {
                    var empty: [0]u8 = [0; 0]
                    if (fflags & MacNoteDelete) != 0 {
                        MacPushEv(st, core.IoWatchRemove, empty[..])
                    } else if (fflags & MacNoteRename) != 0 {
                        MacPushEv(st, core.IoWatchRename, empty[..])
                    } else {
                        MacPushEv(st, core.IoWatchModify, empty[..])
                    }
                }
            }
        }
    }
}

/// WatchWaitSync blocks until the macOS kqueue watch descriptor has an event.
/// O(1) system calls; allocates nothing.
export WatchWaitSync(state: uint): OsResult {
    if state == 0 {
        return FailWith(core.SysErr.Closed)
    }
    unsafe "state is a live MacWatch" {
        st := raw.FromAddr[MacWatch](state)
        var evs: [4]u64 = [0; 4]
        evp := raw.PtrCast[u64, u8](raw.DataMut(mut evs[..]))
        // Peek with EV_RECEIPT? Instead call kevent with nevents=0? No: wait
        // via a short poll check using kevent(nevents=0) is immediate; wait on
        // a 1-event buffer with a temporary wait and leave the event or re-add.
        // Wait with a 10ms sleep loop would waste CPU, so wait for an event
        // and stash it in evs by processing it immediately on the next TryNext:
        // since EV_CLEAR is set, call MacDiffDir here if an event arrives.
        for {
            n := kevent((*st).kq, raw.Null[u8](), 0, evp, 1, raw.Null[i64]())
            if n < 0 {
                e := Errno()
                if e == Eintr {
                    continue
                }
                return FsFailCall(e)
            }
            if n > 0 {
                fflags := Get32(evp, 12)
                if (*st).is_file {
                    var cut := -1
                    for i in 0..(*st).root_len {
                        if (*st).root[i] == b'/' {
                            cut = i
                        }
                    }
                    nm := raw.Slice(raw.Offset(raw.Data((*st).root[..]), cut + 1), (*st).root_len - (cut + 1))
                    kind := if (fflags & MacNoteDelete) != 0 {
                        core.IoWatchRemove
                    } else if (fflags & MacNoteRename) != 0 {
                        core.IoWatchRename
                    } else {
                        core.IoWatchModify
                    }
                    MacPushEv(st, kind, nm)
                } else {
                    MacDiffDir(st)
                }
            }
            return Ok(0)
        }
    }
}

/// WatchClose closes the kqueue and watched vnode descriptors and frees state.
/// Safe to call with 0. O(1) system calls.
export WatchClose(state: uint) {
    if state == 0 {
        return
    }
    unsafe "state is a live MacWatch from WatchOpen" {
        st := raw.FromAddr[MacWatch](state)
        _ = lc.CloseFd((*st).kq)
        _ = lc.CloseFd((*st).fd)
        Unmap(raw.PtrCast[MacWatch, u8](st), MacWatchBytes())
    }
}
