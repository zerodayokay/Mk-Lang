// Why: two file layers do not see each other's locks. Connections of both to one
// file both believe that they alone write it, and accepted writes are lost.
//
// What: the list of the files open through layers other than Open's: LayerEnter
// and LayerLeave for OpenVfs, LayerTaken for Open's own layer (VOpen).
//
// How: each side first enters its file in its table, this list or the Inode
// table (vfs.mk), and then looks in the other's. So of two opens at once at
// least one sees the other and is refused. No test pins that order: the gap
// between the two is too short to hit. The check comes before the file is
// opened, since on Linux closing it would drop the other layer's locks. Paths are
// compared as the other layer's xFullPathname gives them: absolute, and on Linux
// with links resolved. That reads the disk, so both sides run on a blocking pool
// thread. One lock, State.inodes_lock, guards both tables. No layer is called
// under it.

import c.sqlite3
import std.core
import std.raw
import std.rt
import std.runtime

// LayerFile is one file open through the layer vfs.
struct LayerFile {
    next: *LayerFile
    vfs: *sqlite3.Sqlite3Vfs
    // vfs's full name of the file (LayerName).
    name: *u8
}

// LayerFiles is the first LayerFile's address, 0 for none.
var LayerFiles: raw.Atomic[uint] = raw.Atomic[uint].New(0)

struct LayerJobArgs {
    // NUL-terminated names: the layer's and the file's.
    vfs_addr: uint
    path_addr: uint
    // The entry made, 0 for none.
    layer: uint
    rc: i32
}

// LayerEnter lists the file named at path_addr as open through the layer named at
// vfs_addr. Fails with Misuse when Open's layer has it open. Returns null for a
// path that the layer refuses, which its open then reports.
LayerEnter(io: Io, vfs_addr: uint, path_addr: uint): Error!*LayerFile {
    args := LayerJobArgs(vfs_addr, path_addr, layer: 0, rc: 0)
    var res := args
    if SingleThreadMode() {
        g := try LockMutex(&Big, io)
        res = runtime.Blocking(io, args, LayerJob) else e {
            g.Unlock()
            fail e
        }
        g.Unlock()
    } else {
        res = try runtime.Blocking(io, args, LayerJob)
    }
    if res.rc != sqlite3.SqliteOk {
        fail Fail(res.rc)
    }
    unsafe "LayerJob made the entry, which stays until LayerLeave" {
        return raw.FromAddr[LayerFile](res.layer)
    }
}

LayerJob(var args: LayerJobArgs): LayerJobArgs {
    unsafe "vfs_addr names a registered layer; f is this call's own until it is listed" {
        vfs := sqlite3.sqlite3_vfs_find(raw.FromAddr[u8](args.vfs_addr))
        (name: name, rc: rc) := LayerName(vfs, raw.FromAddr[u8](args.path_addr))
        if raw.IsNull(name) {
            args.rc = if rc == CodeNoMem { rc } else { sqlite3.SqliteOk }
            return args
        }
        b := rt.HeapAlloc(SizeOf[LayerFile](), PtrAlign)
        if raw.IsNull(b) {
            FreeLayerName(vfs, name)
            args.rc = CodeNoMem
            return args
        }
        f := raw.PtrCast[u8, LayerFile](b)
        rt.Lock(&State.inodes_lock)
        raw.Write(f, LayerFile(next: raw.FromAddr[LayerFile](LayerFiles.Load()), vfs, name))
        LayerFiles.Store(raw.Addr(f))
        rt.Unlock(&State.inodes_lock)
        var n := NextInode(raw.Null[Inode]())
        for !raw.IsNull(n) {
            if InodeIs(n, f) {
                DropInode(n)
                LayerLeave(f)
                args.rc = CodeMisuse
                return args
            }
            n = NextInode(n)
        }
        args.layer = raw.Addr(f)
        return args
    }
}

// LayerLeave takes f off the list and frees it. Null does nothing.
LayerLeave(f: *LayerFile) {
    if raw.IsNull(f) {
        return
    }
    unsafe "f is on the list, and only its connection's open or close takes it off" {
        rt.Lock(&State.inodes_lock)
        if LayerFiles.Load() == raw.Addr(f) {
            LayerFiles.Store(raw.Addr((*f).next))
        } else {
            var p := raw.FromAddr[LayerFile](LayerFiles.Load())
            for raw.Addr((*p).next) != raw.Addr(f) {
                p = (*p).next
            }
            (*p).next = (*f).next
        }
        rt.Unlock(&State.inodes_lock)
        FreeLayerName((*f).vfs, (*f).name)
        rt.HeapFree(raw.PtrCast[LayerFile, u8](f), SizeOf[LayerFile](), PtrAlign)
    }
}

// LayerTaken reports whether path, a NUL-terminated name whose Inode is in the
// table, is open through another layer. One atomic load when none is in use.
LayerTaken(path: *u8): bool {
    // Each layer on the list in turn, in the order of their addresses.
    var last: uint = 0
    for LayerFiles.Load() != 0 {
        vfs := LayerAfter(last)
        if vfs == 0 {
            break
        }
        last = vfs
        unsafe "a layer stays registered while a file is open through it" {
            layer := raw.FromAddr[sqlite3.Sqlite3Vfs](vfs)
            name := LayerName(layer, path).name
            found := !raw.IsNull(name) && LayerHas(vfs, name)
            FreeLayerName(layer, name)
            if found {
                return true
            }
        }
    }
    return false
}

// LayerAfter is the lowest address above last of a layer on the list, 0 for none.
LayerAfter(last: uint): uint {
    var best: uint = 0
    rt.Lock(&State.inodes_lock)
    unsafe "State.inodes_lock is held, so no LayerFile is freed meanwhile" {
        var f := raw.FromAddr[LayerFile](LayerFiles.Load())
        for !raw.IsNull(f) {
            at := raw.Addr((*f).vfs)
            if at > last && (best == 0 || at < best) {
                best = at
            }
            f = (*f).next
        }
    }
    rt.Unlock(&State.inodes_lock)
    return best
}

// LayerHas reports whether the list has the file name of the layer at vfs.
LayerHas(vfs: uint, name: *u8): bool {
    var found := false
    rt.Lock(&State.inodes_lock)
    unsafe "State.inodes_lock is held, so no LayerFile is freed meanwhile" {
        var f := raw.FromAddr[LayerFile](LayerFiles.Load())
        for !raw.IsNull(f) && !found {
            found = raw.Addr((*f).vfs) == vfs && SameFile((*f).name, name)
            f = (*f).next
        }
    }
    rt.Unlock(&State.inodes_lock)
    return found
}

// LayerName is path as vfs makes it absolute, for FreeLayerName. The name is null
// without memory (rc CodeNoMem) and when vfs refuses the path (rc is its code).
LayerName(vfs: *sqlite3.Sqlite3Vfs, path: *u8): (name: *u8, rc: i32) {
    unsafe "vfs is registered, and full holds the size that it is told" {
        ask := (*vfs).x_full_pathname else return (name: raw.Null[u8](), rc: CodeError)
        full := rt.HeapAlloc(LayerNameBytes(vfs), PtrAlign)
        if raw.IsNull(full) {
            return (name: full, rc: CodeNoMem)
        }
        rc := ask(vfs, path, Trunc[i32](LayerNameBytes(vfs)), full) & PrimaryMask
        if rc != sqlite3.SqliteOk {
            FreeLayerName(vfs, full)
            return (name: raw.Null[u8](), rc)
        }
        return (name: full, rc)
    }
}

LayerNameBytes(vfs: *sqlite3.Sqlite3Vfs): int {
    unsafe "vfs is registered" {
        return int((*vfs).mx_pathname) + 1
    }
}

// FreeLayerName frees a name from LayerName(vfs, ...). Null does nothing.
FreeLayerName(vfs: *sqlite3.Sqlite3Vfs, name: *u8) {
    if raw.IsNull(name) {
        return
    }
    unsafe "name is LayerName's block for vfs, which stays registered" {
        rt.HeapFree(name, LayerNameBytes(vfs), PtrAlign)
    }
}

// NextInode is the Inode of a file on the real disk that follows prev in the
// table, or the first one for null, with a reference added. It drops prev's.
NextInode(prev: *Inode): *Inode {
    var n := raw.Null[Inode]()
    rt.Lock(&State.inodes_lock)
    unsafe "State.inodes_lock is held, and a reference keeps prev in the table" {
        n = if raw.IsNull(prev) { raw.FromAddr[Inode](State.inodes.Load()) } else { (*prev).next }
        for !raw.IsNull(n) && ((*n).world_table != 0 || (*n).world_flags != 0) {
            n = (*n).next
        }
        if !raw.IsNull(n) {
            (*n).refs += 1
        }
    }
    rt.Unlock(&State.inodes_lock)
    if !raw.IsNull(prev) {
        DropInode(prev)
    }
    return n
}

// InodeIs reports whether n, which the caller has a reference to, is the file f.
InodeIs(n: *Inode, f: *LayerFile): bool {
    unsafe "a reference keeps n, f is listed, and path holds n's name and a NUL" {
        len := (*n).len
        path := rt.HeapAlloc(len + 1, PtrAlign)
        if raw.IsNull(path) {
            return false
        }
        raw.Copy(path, InodeName(n), len)
        raw.Write(raw.Offset(path, len), 0)
        name := LayerName((*f).vfs, path).name
        rt.HeapFree(path, len + 1, PtrAlign)
        same := !raw.IsNull(name) && SameFile((*f).name, name)
        FreeLayerName((*f).vfs, name)
        return same
    }
}

// SameFile compares two NUL-terminated full names.
SameFile(a: *u8, b: *u8): bool {
    x := CStr(a) else return false
    y := CStr(b) else return false
    return SameName(x.AsBytes(), y.AsBytes(), Target.os == core.Os.Windows)
}
