// Why: fs.Watch needs non-blocking directory and file change notifications on
// macOS that integrate with the kqueue poller, survive atomic rename
// replacement, support recursive trees, and respect Scope cancellation.
//
// What: WatchOpen, WatchTryNext, WatchWaitSync and WatchClose over a private
// kqueue EVFILT_VNODE watcher with multi-directory + regular-file vnode watches
// and inode-aware directory snapshot diffing.
//
// How: opens each watched directory (or the parent directory + filename filter
// when watching a single file, surviving atomic rename replacement) with
// O_EVTONLY | O_CLOEXEC, attaches EVFILT_VNODE filters on one dedicated kqueue
// descriptor (polled non-blockingly via rt.ReadyFd), and attaches bounded
// O_EVTONLY vnode descriptors to regular files so in-place writes wake kqueue
// immediately. On any vnode event, diffs the directory snapshot using
// (name, ino, size, mtime, kind) to distinguish Create, Modify, Rename (matched
// inode across old/new names) and Remove, registers newly created subdirs when
// recursive, and emits IoWatchOverflow on capacity/path overflow.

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

const MacWatchPathMax: int = 1024
const MacNameMax: int = 256
const MacSnapInitCap: int = 128
const MacSnapHardMax: int = 4096
const MacMaxDirs: int = 128
const MacMaxFileFds: int = 128
const MacEvMax: int = 256
const MacStatWords: int = 18
const MacKeventWords: int = 4
const MacDirentArm64NameOff: int = 21
const MacDirentArm64LenOff: int = 18
const MacDirentX64NameOff: int = 8
const MacDirentX64LenOff: int = 7
const MacWatchNeedBuf: i64 = 1
const MacWatchWouldBlock: i64 = 2

struct MacSnapEnt {
    name_len: int
    name: [MacNameMax]u8
    ino: u64
    size: i64
    mtime: i64
    kind: u32
    vnode_fd: i32
}

struct MacDirEntry {
    dir_fd: i32
    path_len: int
    path: [MacWatchPathMax]u8
    prefix_len: int
    prefix: [MacWatchPathMax]u8
    snap_len: int
    snap_cap: int
    snap_bytes: int
    snap: *MacSnapEnt
}

struct MacWatchEv {
    kind: u32
    name_len: int
    name: [MacWatchPathMax]u8
}

struct MacWatch {
    kq: i32
    recursive: bool
    is_file: bool
    filter_len: int
    filter: [MacNameMax]u8
    dirs_len: int
    dirs_bytes: int
    dirs: *MacDirEntry
    file_fds: int
    // root_gone: the watched directory itself was removed. Once the queued
    // events are taken every wait is NotFound, as on Linux.
    root_gone: bool
    ev_head: int
    ev_tail: int
    evs_bytes: int
    evs: *MacWatchEv
}

MacPageRound(bytes: int): int {
    ps := PageSize()
    return (bytes + ps - 1) / ps * ps
}

MacRegisterVnode(kq: i32, fd: i32): bool {
    unsafe "libSystem kevent on live kq and fd" {
        var ch: [MacKeventWords]u64 = [0; MacKeventWords]
        chp := raw.PtrCast[u64, u8](raw.DataMut(mut ch))
        Put64(chp, 0, Trunc[u64](i64(fd)))
        Put16(chp, 8, MacFiltVnode)
        Put16(chp, 10, EvAdd | EvClear)
        Put32(chp, 12, MacVnodeNotes)
        return kevent(kq, chp, 1, raw.Null[u8](), 0, raw.Null[i64]()) >= 0
    }
}

MacPushEv(st: *MacWatch, kind: u32, name: []u8) {
    unsafe "st is a live MacWatch with mapped evs" {
        if (*st).ev_tail >= MacEvMax {
            if (*st).ev_tail > (*st).ev_head {
                last := raw.Offset((*st).evs, (*st).ev_tail - 1)
                (*last).kind = core.IoWatchOverflow
                (*last).name_len = 0
            }
            return
        }
        dst := raw.Offset((*st).evs, (*st).ev_tail)
        if name.Len() > MacWatchPathMax {
            (*dst).kind = core.IoWatchOverflow
            (*dst).name_len = 0
            (*st).ev_tail += 1
            return
        }
        (*dst).kind = kind
        (*dst).name_len = name.Len()
        for k in 0..name.Len() {
            (*dst).name[k] = name[k]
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

MacJoinPath(dir: []u8, name: []u8, out: mut []u8): int {
    need_sep := dir.Len() > 0 && dir[dir.Len() - 1] != b'/'
    total := dir.Len() + (if need_sep { 1 } else { 0 }) + name.Len()
    if total + 1 > out.Len() {
        return -1
    }
    var at := 0
    for i in 0..dir.Len() {
        out[at] = dir[i]
        at += 1
    }
    if need_sep {
        out[at] = b'/'
        at += 1
    }
    for i in 0..name.Len() {
        out[at] = name[i]
        at += 1
    }
    out[at] = 0
    return at
}

MacEmitDirEv(st: *MacWatch, d: *MacDirEntry, kind: u32, name: []u8) {
    unsafe "st and d are live" {
        if (*st).is_file {
            flt := raw.Slice(raw.Data(&(*st).filter), (*st).filter_len)
            if !MacBytesEq(name, flt) {
                return
            }
            MacPushEv(st, kind, name)
            return
        }
        if (*d).prefix_len == 0 {
            MacPushEv(st, kind, name)
            return
        }
        var rel: [MacWatchPathMax]u8 = [0; MacWatchPathMax]
        pref := raw.Slice(raw.Data(&(*d).prefix), (*d).prefix_len)
        n := MacJoinPath(pref, name, mut rel)
        if n < 0 {
            var empty: [0]u8 = [0; 0]
            MacPushEv(st, core.IoWatchOverflow, &empty)
            return
        }
        MacPushEv(st, kind, rel[0..n])
    }
}

MacAttachFileFd(st: *MacWatch, d: *MacDirEntry, ent: *MacSnapEnt) {
    unsafe "st, d, ent are live" {
        if (*ent).vnode_fd >= 0 || (*ent).kind != core.IoKindFile || (*st).file_fds >= MacMaxFileFds {
            return
        }
        nm := raw.Slice(raw.Data(&(*ent).name), (*ent).name_len)
        if (*st).is_file {
            flt := raw.Slice(raw.Data(&(*st).filter), (*st).filter_len)
            if !MacBytesEq(nm, flt) {
                return
            }
        }
        var full: [MacWatchPathMax]u8 = [0; MacWatchPathMax]
        dp := raw.Slice(raw.Data(&(*d).path), (*d).path_len)
        if MacJoinPath(dp, nm, mut full) < 0 {
            return
        }
        fd := open(raw.Data(&full), MacOEvtonly | OCloExec, 0)
        if fd < 0 {
            return
        }
        if !MacRegisterVnode((*st).kq, fd) {
            _ = lc.CloseFd(fd)
            return
        }
        (*ent).vnode_fd = fd
        (*st).file_fds += 1
    }
}

MacCloseFileFd(st: *MacWatch, ent: *MacSnapEnt) {
    unsafe "st and ent are live" {
        if (*ent).vnode_fd >= 0 {
            _ = lc.CloseFd((*ent).vnode_fd)
            (*ent).vnode_fd = -1
            if (*st).file_fds > 0 {
                (*st).file_fds -= 1
            }
        }
    }
}

// MacScanDir snapshots all entries of path_c into a freshly mapped MacSnapEnt
// array (growing up to MacSnapHardMax); sets overflow on cap/name overflow, or
// returns none if the initial mapping fails.
MacScanDir(path_c: *u8): ?(ptr: *MacSnapEnt, count: int, cap: int, bytes: int, overflow: bool) {
    unsafe "path_c is NUL-terminated" {
        var cap := MacSnapInitCap
        var bytes := MacPageRound(cap * SizeOf[MacSnapEnt]())
        var mem := Map(raw.Null[u8](), bytes, ProtRW, 0)
        if raw.IsNull(mem) {
            return none
        }
        dfd := open(path_c, ORdOnly | ODirectory | OCloExec, 0)
        if dfd < 0 {
            return some((
                ptr: raw.PtrCast[u8, MacSnapEnt](mem),
                count: 0,
                cap,
                bytes,
                overflow: false,
            ))
        }
        dir := fdopendir(dfd)
        if raw.IsNull(dir) {
            _ = lc.CloseFd(dfd)
            return some((
                ptr: raw.PtrCast[u8, MacSnapEnt](mem),
                count: 0,
                cap,
                bytes,
                overflow: false,
            ))
        }
        var count := 0
        var overflow := false
        for {
            ent := readdir(dir)
            if raw.IsNull(ent) {
                break
            }
            nm := if Target.arch == Arch.Arm64 {
                raw.Offset(ent, MacDirentArm64NameOff)
            } else {
                raw.Offset(ent, MacDirentX64NameOff)
            }
            nlen := if Target.arch == Arch.Arm64 {
                int(Get16(ent, MacDirentArm64LenOff))
            } else {
                int(raw.Read(raw.Offset(ent, MacDirentX64LenOff)))
            }
            if nlen <= 0 {
                continue
            }
            if nlen > MacNameMax {
                overflow = true
                continue
            }
            if (nlen == 1 && raw.Read(nm) == b'.') ||
                (nlen == 2 && raw.Read(nm) == b'.' && raw.Read(raw.Offset(nm, 1)) == b'.') {
                continue
            }
            if count >= cap {
                if cap >= MacSnapHardMax {
                    overflow = true
                    break
                }
                new_cap := if cap * 2 > MacSnapHardMax { MacSnapHardMax } else { cap * 2 }
                new_bytes := MacPageRound(new_cap * SizeOf[MacSnapEnt]())
                new_mem := Map(raw.Null[u8](), new_bytes, ProtRW, 0)
                if raw.IsNull(new_mem) {
                    overflow = true
                    break
                }
                old_arr := raw.PtrCast[u8, MacSnapEnt](mem)
                new_arr := raw.PtrCast[u8, MacSnapEnt](new_mem)
                for k in 0..count {
                    raw.Write(raw.Offset(new_arr, k), raw.Read(raw.Offset(old_arr, k)))
                }
                Unmap(mem, bytes)
                mem = new_mem
                cap = new_cap
                bytes = new_bytes
            }
            var cst: [MacStatWords]u64 = [0; MacStatWords]
            var io_st := Zero[core.IoStat]()
            var ino: u64 = 0
            if FsStatAt(dfd, nm, FsAtSymlinkNoFollow, mut cst) == 0 {
                FsStatInto(&cst, mut io_st)
                ino = cst[StIno / 8]
            }
            dst := raw.Offset(raw.PtrCast[u8, MacSnapEnt](mem), count)
            (*dst).name_len = nlen
            for k in 0..nlen {
                (*dst).name[k] = raw.Read(raw.Offset(nm, k))
            }
            (*dst).ino = ino
            (*dst).size = io_st.size
            (*dst).mtime = io_st.modified
            (*dst).kind = io_st.kind
            (*dst).vnode_fd = -1
            count += 1
        }
        _ = closedir(dir)
        return some((ptr: raw.PtrCast[u8, MacSnapEnt](mem), count, cap, bytes, overflow))
    }
}

MacAddDir(st: *MacWatch, full_path: []u8, prefix: []u8): OsResult {
    unsafe "st is a live MacWatch" {
        if (*st).dirs_len >= MacMaxDirs {
            var empty: [0]u8 = [0; 0]
            MacPushEv(st, core.IoWatchOverflow, &empty)
            return Ok(0)
        }
        if full_path.Len() + 1 > MacWatchPathMax || prefix.Len() + 1 > MacWatchPathMax {
            var empty: [0]u8 = [0; 0]
            MacPushEv(st, core.IoWatchOverflow, &empty)
            return Ok(0)
        }
        var c: [MacWatchPathMax]u8 = [0; MacWatchPathMax]
        for i in 0..full_path.Len() {
            c[i] = full_path[i]
        }
        c[full_path.Len()] = 0
        dfd := open(raw.Data(&c), MacOEvtonly | OCloExec, 0)
        if dfd < 0 {
            return FsFailCall(Errno())
        }
        if !MacRegisterVnode((*st).kq, dfd) {
            err := FsFailCall(Errno())
            _ = lc.CloseFd(dfd)
            return err
        }
        scan := MacScanDir(raw.Data(&c)) else {
            _ = lc.CloseFd(dfd)
            return FailWith(core.SysErr.NoSpace)
        }
        idx := (*st).dirs_len
        d := raw.Offset((*st).dirs, idx)
        (*d).dir_fd = dfd
        (*d).path_len = full_path.Len()
        for i in 0..full_path.Len() {
            (*d).path[i] = full_path[i]
        }
        (*d).path[full_path.Len()] = 0
        (*d).prefix_len = prefix.Len()
        for i in 0..prefix.Len() {
            (*d).prefix[i] = prefix[i]
        }
        (*d).prefix[prefix.Len()] = 0
        (*d).snap_len = scan.count
        (*d).snap_cap = scan.cap
        (*d).snap_bytes = scan.bytes
        (*d).snap = scan.ptr
        (*st).dirs_len += 1
        for i in 0..scan.count {
            MacAttachFileFd(st, d, raw.Offset(scan.ptr, i))
        }
        if scan.overflow {
            var empty: [0]u8 = [0; 0]
            MacPushEv(st, core.IoWatchOverflow, &empty)
        }
        return Ok(0)
    }
}

MacScanSubdirs(st: *MacWatch, start_idx: int) {
    unsafe "st is a live MacWatch" {
        var idx := start_idx
        for idx < (*st).dirs_len {
            d := raw.Offset((*st).dirs, idx)
            dp := raw.Slice(raw.Data(&(*d).path), (*d).path_len)
            pref := raw.Slice(raw.Data(&(*d).prefix), (*d).prefix_len)
            for i in 0..(*d).snap_len {
                ent := raw.Offset((*d).snap, i)
                if (*ent).kind != core.IoKindDir {
                    continue
                }
                nm := raw.Slice(raw.Data(&(*ent).name), (*ent).name_len)
                var sub_full: [MacWatchPathMax]u8 = [0; MacWatchPathMax]
                fn_len := MacJoinPath(dp, nm, mut sub_full)
                if fn_len < 0 {
                    var empty: [0]u8 = [0; 0]
                    MacPushEv(st, core.IoWatchOverflow, &empty)
                    continue
                }
                var sub_pref: [MacWatchPathMax]u8 = [0; MacWatchPathMax]
                var pn_len := 0
                if (*d).prefix_len == 0 {
                    if nm.Len() + 1 > MacWatchPathMax {
                        var empty: [0]u8 = [0; 0]
                        MacPushEv(st, core.IoWatchOverflow, &empty)
                        continue
                    }
                    for k in 0..nm.Len() {
                        sub_pref[k] = nm[k]
                    }
                    pn_len = nm.Len()
                } else {
                    pn_len = MacJoinPath(pref, nm, mut sub_pref)
                    if pn_len < 0 {
                        var empty: [0]u8 = [0; 0]
                        MacPushEv(st, core.IoWatchOverflow, &empty)
                        continue
                    }
                }
                _ = MacAddDir(st, sub_full[0..fn_len], sub_pref[0..pn_len])
            }
            idx += 1
        }
    }
}

MacDiffOneDir(st: *MacWatch, d: *MacDirEntry) {
    unsafe "st and d are live" {
        scan := MacScanDir(raw.Data(&(*d).path)) else {
            var empty: [0]u8 = [0; 0]
            MacPushEv(st, core.IoWatchOverflow, &empty)
            return
        }
        if scan.overflow {
            var empty: [0]u8 = [0; 0]
            MacPushEv(st, core.IoWatchOverflow, &empty)
        }
        cur := scan.ptr
        cur_n := scan.count
        old := (*d).snap
        old_n := (*d).snap_len
        var old_used: [MacSnapHardMax]u8 = [0; MacSnapHardMax]
        var new_used: [MacSnapHardMax]u8 = [0; MacSnapHardMax]
        // Pass 1: exact name matches (modifications and atomic inode replacements).
        for i in 0..cur_n {
            ce := raw.Offset(cur, i)
            cname := raw.Slice(raw.Data(&(*ce).name), (*ce).name_len)
            for j in 0..old_n {
                if old_used[j] != 0 {
                    continue
                }
                oe := raw.Offset(old, j)
                oname := raw.Slice(raw.Data(&(*oe).name), (*oe).name_len)
                if MacBytesEq(cname, oname) {
                    old_used[j] = 1
                    new_used[i] = 1
                    if (*ce).ino == (*oe).ino && (*ce).kind == (*oe).kind {
                        (*ce).vnode_fd = (*oe).vnode_fd
                        (*oe).vnode_fd = -1
                        if (*ce).size != (*oe).size || (*ce).mtime != (*oe).mtime {
                            MacEmitDirEv(st, d, core.IoWatchModify, cname)
                        }
                    } else {
                        // Same name with a new inode (e.g., atomic rename replacement).
                        MacCloseFileFd(st, oe)
                        MacAttachFileFd(st, d, ce)
                        MacEmitDirEv(st, d, core.IoWatchModify, cname)
                    }
                    break
                }
            }
        }
        // Pass 2: unmatched new entries -> Rename (same inode) or Create.
        for i in 0..cur_n {
            if new_used[i] != 0 {
                continue
            }
            ce := raw.Offset(cur, i)
            cname := raw.Slice(raw.Data(&(*ce).name), (*ce).name_len)
            var renamed_from := -1
            if (*ce).ino != 0 {
                for j in 0..old_n {
                    if old_used[j] != 0 {
                        continue
                    }
                    oe := raw.Offset(old, j)
                    if (*oe).ino == (*ce).ino {
                        renamed_from = j
                        break
                    }
                }
            }
            if renamed_from >= 0 {
                old_used[renamed_from] = 1
                oe := raw.Offset(old, renamed_from)
                oname := raw.Slice(raw.Data(&(*oe).name), (*oe).name_len)
                (*ce).vnode_fd = (*oe).vnode_fd
                (*oe).vnode_fd = -1
                if (*st).is_file {
                    flt := raw.Slice(raw.Data(&(*st).filter), (*st).filter_len)
                    if MacBytesEq(cname, flt) {
                        MacPushEv(st, core.IoWatchRename, cname)
                    } else if MacBytesEq(oname, flt) {
                        MacCloseFileFd(st, ce)
                        MacPushEv(st, core.IoWatchRename, oname)
                    }
                } else {
                    MacEmitDirEv(st, d, core.IoWatchRename, cname)
                }
            } else {
                MacAttachFileFd(st, d, ce)
                MacEmitDirEv(st, d, core.IoWatchCreate, cname)
                if (*st).recursive && (*ce).kind == core.IoKindDir {
                    dp := raw.Slice(raw.Data(&(*d).path), (*d).path_len)
                    pref := raw.Slice(raw.Data(&(*d).prefix), (*d).prefix_len)
                    var sub_full: [MacWatchPathMax]u8 = [0; MacWatchPathMax]
                    fn_len := MacJoinPath(dp, cname, mut sub_full)
                    var sub_pref: [MacWatchPathMax]u8 = [0; MacWatchPathMax]
                    pn_len := if (*d).prefix_len == 0 {
                        if cname.Len() + 1 <= MacWatchPathMax {
                            for k in 0..cname.Len() {
                                sub_pref[k] = cname[k]
                            }
                            cname.Len()
                        } else {
                            -1
                        }
                    } else {
                        MacJoinPath(pref, cname, mut sub_pref)
                    }
                    if fn_len > 0 && pn_len > 0 {
                        before := (*st).dirs_len
                        if MacAddDir(
                            st,
                            sub_full[0..fn_len],
                            sub_pref[0..pn_len],
                        ).err == core.SysErr.None &&
                            (*st).dirs_len > before {
                            MacScanSubdirs(st, before)
                        }
                    }
                }
            }
        }
        // Pass 3: remaining unmatched old entries -> Remove.
        for j in 0..old_n {
            oe := raw.Offset(old, j)
            if old_used[j] == 0 {
                oname := raw.Slice(raw.Data(&(*oe).name), (*oe).name_len)
                MacEmitDirEv(st, d, core.IoWatchRemove, oname)
            }
            MacCloseFileFd(st, oe)
        }
        if !raw.IsNull(old) && (*d).snap_bytes > 0 {
            Unmap(raw.PtrCast[MacSnapEnt, u8](old), (*d).snap_bytes)
        }
        (*d).snap = cur
        (*d).snap_len = cur_n
        (*d).snap_cap = scan.cap
        (*d).snap_bytes = scan.bytes
    }
}

MacHandleKevent(st: *MacWatch, ident: i32, fflags: u32) {
    unsafe "st is a live MacWatch" {
        before_tail := (*st).ev_tail
        var target_idx := -1
        for di in 0..(*st).dirs_len {
            d := raw.Offset((*st).dirs, di)
            if (*d).dir_fd == ident {
                target_idx = di
                break
            }
            for j in 0..(*d).snap_len {
                if (*raw.Offset((*d).snap, j)).vnode_fd == ident {
                    target_idx = di
                    break
                }
            }
            if target_idx >= 0 {
                break
            }
        }
        if target_idx < 0 {
            target_idx = 0
        }
        if target_idx < (*st).dirs_len {
            d := raw.Offset((*st).dirs, target_idx)
            MacDiffOneDir(st, d)
            if target_idx == 0 && ident == (*d).dir_fd && (fflags & MacNoteDelete) != 0 {
                (*st).root_gone = true
                return
            }
            if target_idx == 0 && !(*st).is_file && (*st).ev_tail == before_tail {
                var empty: [0]u8 = [0; 0]
                if (fflags & MacNoteRename) != 0 {
                    MacPushEv(st, core.IoWatchRename, &empty)
                } else {
                    MacPushEv(st, core.IoWatchModify, &empty)
                }
            }
        }
    }
}

MacFreeState(st: *MacWatch) {
    unsafe "st is a live MacWatch" {
        if !raw.IsNull((*st).dirs) {
            for di in 0..(*st).dirs_len {
                d := raw.Offset((*st).dirs, di)
                if !raw.IsNull((*d).snap) {
                    for j in 0..(*d).snap_len {
                        MacCloseFileFd(st, raw.Offset((*d).snap, j))
                    }
                    if (*d).snap_bytes > 0 {
                        Unmap(raw.PtrCast[MacSnapEnt, u8]((*d).snap), (*d).snap_bytes)
                    }
                }
                if (*d).dir_fd >= 0 {
                    _ = lc.CloseFd((*d).dir_fd)
                }
            }
            if (*st).dirs_bytes > 0 {
                Unmap(raw.PtrCast[MacDirEntry, u8]((*st).dirs), (*st).dirs_bytes)
            }
        }
        if !raw.IsNull((*st).evs) && (*st).evs_bytes > 0 {
            Unmap(raw.PtrCast[MacWatchEv, u8]((*st).evs), (*st).evs_bytes)
        }
        if (*st).kq >= 0 {
            _ = lc.CloseFd((*st).kq)
        }
        Unmap(raw.PtrCast[MacWatch, u8](st), MacPageRound(SizeOf[MacWatch]()))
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
    var c: [MacWatchPathMax]u8 = [0; MacWatchPathMax]
    if !FsCBytes(p, mut c) {
        return FailWith(core.SysErr.InvalidPath)
    }
    var st_raw: [MacStatWords]u64 = [0; MacStatWords]
    var io_st := Zero[core.IoStat]()
    unsafe "c is NUL-terminated" {
        if FsStatAt(FsAtFdcwd, raw.Data(&c), 0, mut st_raw) != 0 {
            return FsFailCall(Errno())
        }
    }
    FsStatInto(&st_raw, mut io_st)
    is_file := io_st.kind != core.IoKindDir
    var watch_dir: [MacWatchPathMax]u8 = [0; MacWatchPathMax]
    var watch_dir_len := 0
    var filter_buf: [MacNameMax]u8 = [0; MacNameMax]
    var filter_len := 0
    if !is_file {
        watch_dir_len = p.Len()
        for i in 0..p.Len() {
            watch_dir[i] = p[i]
        }
    } else {
        var cut := -1
        for i in 0..p.Len() {
            if p[i] == b'/' {
                cut = i
            }
        }
        base_start := cut + 1
        base_len := p.Len() - base_start
        if base_len <= 0 || base_len > MacNameMax {
            return FailWith(core.SysErr.InvalidPath)
        }
        filter_len = base_len
        for i in 0..base_len {
            filter_buf[i] = p[base_start + i]
        }
        if cut < 0 {
            watch_dir[0] = b'.'
            watch_dir_len = 1
        } else if cut == 0 {
            watch_dir[0] = b'/'
            watch_dir_len = 1
        } else {
            watch_dir_len = cut
            for i in 0..cut {
                watch_dir[i] = p[i]
            }
        }
    }
    var kq: i32 = -1
    unsafe "libSystem kqueue" {
        kq = kqueue()
        if kq < 0 {
            return FsFailCall(Errno())
        }
        _ = fcntl(kq, FSetFd, FdCloExec)
    }
    st_bytes := MacPageRound(SizeOf[MacWatch]())
    dirs_bytes := MacPageRound(MacMaxDirs * SizeOf[MacDirEntry]())
    evs_bytes := MacPageRound(MacEvMax * SizeOf[MacWatchEv]())
    st_mem := Map(raw.Null[u8](), st_bytes, ProtRW, 0)
    dirs_mem := Map(raw.Null[u8](), dirs_bytes, ProtRW, 0)
    evs_mem := Map(raw.Null[u8](), evs_bytes, ProtRW, 0)
    if raw.IsNull(st_mem) || raw.IsNull(dirs_mem) || raw.IsNull(evs_mem) {
        if !raw.IsNull(st_mem) {
            Unmap(st_mem, st_bytes)
        }
        if !raw.IsNull(dirs_mem) {
            Unmap(dirs_mem, dirs_bytes)
        }
        if !raw.IsNull(evs_mem) {
            Unmap(evs_mem, evs_bytes)
        }
        unsafe "cleanup kq" {
            _ = lc.CloseFd(kq)
        }
        return FailWith(core.SysErr.NoSpace)
    }
    unsafe "st_mem, dirs_mem, evs_mem are freshly mapped zeroed pages" {
        st := raw.PtrCast[u8, MacWatch](st_mem)
        (*st).kq = kq
        (*st).recursive = recursive && !is_file
        (*st).is_file = is_file
        (*st).filter_len = filter_len
        for i in 0..filter_len {
            (*st).filter[i] = filter_buf[i]
        }
        (*st).dirs = raw.PtrCast[u8, MacDirEntry](dirs_mem)
        (*st).dirs_bytes = dirs_bytes
        (*st).evs = raw.PtrCast[u8, MacWatchEv](evs_mem)
        (*st).evs_bytes = evs_bytes
        var empty_pref: [0]u8 = [0; 0]
        add := MacAddDir(st, watch_dir[0..watch_dir_len], &empty_pref)
        if add.err != core.SysErr.None {
            MacFreeState(st)
            return add
        }
        if (*st).recursive {
            MacScanSubdirs(st, 0)
        }
        return OsResult(value: Trunc[i64](raw.Addr(st_mem)), err: core.SysErr.None, os: i64(kq))
    }
}

/// WatchTryNext pops the next queued macOS watch event or polls the kqueue
/// descriptor non-blockingly and diffs the affected directory snapshot.
/// NotFound once the watched directory was removed and its events are taken.
/// O(entries) when a vnode event fires; allocates transient diff pages.
export WatchTryNext(state: uint, out: mut []u8, w: mut core.IoWords): OsResult {
    if state == 0 {
        return FailWith(core.SysErr.Closed)
    }
    unsafe "state is a live MacWatch from WatchOpen" {
        st := raw.FromAddr[MacWatch](state)
        for {
            if (*st).ev_head < (*st).ev_tail {
                ev := raw.Offset((*st).evs, (*st).ev_head)
                if (*ev).name_len > out.Len() {
                    w.b = MacWatchNeedBuf
                    return Ok(i64((*ev).name_len))
                }
                for i in 0..(*ev).name_len {
                    out[i] = (*ev).name[i]
                }
                kind := (*ev).kind
                nlen := (*ev).name_len
                (*st).ev_head += 1
                if (*st).ev_head == (*st).ev_tail {
                    (*st).ev_head = 0
                    (*st).ev_tail = 0
                }
                w.a = i64(kind)
                w.b = 0
                return Ok(i64(nlen))
            }
            if (*st).root_gone {
                return FailWith(core.SysErr.NotFound)
            }
            var evs: [MacKeventWords]u64 = [0; MacKeventWords]
            var ts: [2]i64 = [0, 0]
            evp := raw.PtrCast[u64, u8](raw.DataMut(mut evs))
            n := kevent((*st).kq, raw.Null[u8](), 0, evp, 1, raw.DataMut(mut ts))
            if n < 0 {
                e := Errno()
                if e == Eintr {
                    continue
                }
                return FsFailCall(e)
            }
            if n == 0 {
                w.b = MacWatchWouldBlock
                return Ok(0)
            }
            ident := Trunc[i32](Trunc[i64](Get64(evp, 0)))
            fflags := Get32(evp, 12)
            MacHandleKevent(st, ident, fflags)
        }
    }
}

/// WatchWaitSync blocks until the macOS kqueue watch descriptor has an event.
/// O(1) system calls plus directory snapshot diff.
export WatchWaitSync(state: uint): OsResult {
    if state == 0 {
        return FailWith(core.SysErr.Closed)
    }
    unsafe "state is a live MacWatch" {
        st := raw.FromAddr[MacWatch](state)
        if (*st).ev_head < (*st).ev_tail || (*st).root_gone {
            return Ok(0)
        }
        var evs: [MacKeventWords]u64 = [0; MacKeventWords]
        evp := raw.PtrCast[u64, u8](raw.DataMut(mut evs))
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
                ident := Trunc[i32](Trunc[i64](Get64(evp, 0)))
                fflags := Get32(evp, 12)
                MacHandleKevent(st, ident, fflags)
            }
            return Ok(0)
        }
    }
}

/// WatchClose closes the kqueue and all watched vnode descriptors and frees
/// all page-backed state. Safe to call with 0. O(watched fds).
export WatchClose(state: uint) {
    if state == 0 {
        return
    }
    unsafe "state is a live MacWatch from WatchOpen" {
        MacFreeState(raw.FromAddr[MacWatch](state))
    }
}
