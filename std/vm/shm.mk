// Why: untrusted shared memory pages may be modified concurrently by peer
// processes at any time, so exposing `&[u8]` or `mut []u8` slices over them
// would cause aliasing undefined behaviour; callers need tear-safe bulk atomic
// transfers and shrink-sealed mappings across Linux, Windows and macOS.
//
// What: VolatileSlice (with Len, Slice, CopyIn and CopyOut over raw.AtomicCopy)
// and SharedRegion (with New, FromHandle, FromFile, AsFile, Handle, Size,
// View and Release).
//
// How: Linux backs SharedRegion with memfd_create + F_ADD_SEALS(F_SEAL_SHRINK)
// + MAP_SHARED; Windows uses CreateFileMappingW + MapViewOfFile (+ VirtualQuery
// on adoption); macOS uses shm_open + immediate shm_unlink + ftruncate +
// MAP_SHARED. VolatileSlice transfers copy via relaxed atomic 8-byte and
// 1-byte raw.AtomicCopy loops, never constructing Mk slice views of peer pages.

import std.atomic
import std.core
import std.fs
import std.raw
import std.rt
import std.sys

// ShmMapErr turns an OS shm error code into vm.Error cleanly across targets.
ShmMapErr(err: i64): Error {
    if err == 38 {
        return Unsupported
    }
    if Target.os == core.Os.Windows {
        if err == 8 || err == 14 || err == 1455 {
            return OutOfMemory
        }
        if err == 50 {
            return Unsupported
        }
        return Os(code: err)
    }
    if err == 12 {
        return OutOfMemory
    }
    return Os(code: err)
}

// VolatileCopyBytes copies n bytes from src_addr to dst_addr via relaxed atomic
// loads and stores, preferring 8-byte words when aligned identically and using
// 1-byte atomics for unaligned edges or tails.
VolatileCopyBytes(dst_addr: uint, src_addr: uint, n: int) {
    if n <= 0 {
        return
    }
    unsafe "caller validated non-aliasing byte bounds [dst_addr, dst_addr+n) and [src_addr, src_addr+n)" {
        var off := 0
        if (dst_addr & 7) == (src_addr & 7) && n >= 8 {
            head := Trunc[int]((8 - (dst_addr & 7)) & 7)
            if head > 0 {
                raw.AtomicCopy[u8](raw.FromAddr[u8](dst_addr), raw.FromAddr[u8](src_addr), head)
                off = head
            }
            words := (n - off) / 8
            if words > 0 {
                raw.AtomicCopy[u64](raw.FromAddr[u64](dst_addr + Trunc[uint](off)),
                    raw.FromAddr[u64](src_addr + Trunc[uint](off)), words)
                off += words * 8
            }
        }
        if off < n {
            raw.AtomicCopy[u8](raw.FromAddr[u8](dst_addr + Trunc[uint](off)),
                raw.FromAddr[u8](src_addr + Trunc[uint](off)), n - off)
        }
    }
}

/// A bounded, tear-safe view over untrusted shared memory pages.
///
/// Peer memory is never exposed as a normal `&[u8]` or `mut []u8` slice;
/// transfers go only through `CopyIn` and `CopyOut` over `raw.AtomicCopy`.
export plain view struct VolatileSlice {
    base: uint
    n: int
}

/// Returns the byte length of this volatile view. O(1); allocates nothing.
export nosuspend noalloc VolatileSlice.Len(&self): int {
    return self.n
}

/// Returns a bounded subview covering `[offset, offset + len)`, borrowing
/// from `self`. Panics with bounds code 2 if the range falls outside `self`.
/// Callable only in `unsafe` (E1101).
export VolatileSlice.Slice(&self, offset: int, len: int): VolatileSlice from self {
    if offset < 0 || len < 0 || offset > self.n || len > self.n - offset {
        BadRange("VolatileSlice.Slice: range out of bounds")
    }
    return VolatileSlice(base: self.base + Trunc[uint](offset), n: len)
}

/// Copies `dst.Len()` bytes from `self` starting at `offset` into `dst` using
/// tear-safe relaxed atomic accesses (`raw.AtomicCopy`). Panics with bounds code
/// 2 if `[offset, offset + dst.Len())` falls outside `self`. Callable only in
/// `unsafe` (E1101).
export VolatileSlice.CopyIn(&self, offset: int, dst: mut []u8) {
    len := dst.Len()
    if offset < 0 || offset > self.n || len > self.n - offset {
        BadRange("VolatileSlice.CopyIn: range out of bounds")
    }
    if len == 0 {
        return
    }
    VolatileCopyBytes(raw.Addr(raw.DataMut(dst)), self.base + Trunc[uint](offset), len)
}

/// Copies `src.Len()` bytes from `src` into `self` starting at `offset` using
/// tear-safe relaxed atomic accesses (`raw.AtomicCopy`). Panics with bounds code
/// 2 if `[offset, offset + src.Len())` falls outside `self`. Callable only in
/// `unsafe` (E1101).
export VolatileSlice.CopyOut(&self, offset: int, src: []u8) {
    len := src.Len()
    if offset < 0 || offset > self.n || len > self.n - offset {
        BadRange("VolatileSlice.CopyOut: range out of bounds")
    }
    if len == 0 {
        return
    }
    VolatileCopyBytes(self.base + Trunc[uint](offset), raw.Addr(raw.Data(src)), len)
}

/// A cross-process shared-memory mapping whose backing object stays open until
/// `Release`. Linear: every path must end in `Release`. Peer memory is exposed
/// exclusively through `View()` as a tear-safe `VolatileSlice`.
export linear struct SharedRegion {
    base: uint
    n: int
    h: uint
}

unsafe impl Send for SharedRegion {}
unsafe impl Share for SharedRegion {}

/// Creates a new shared-memory region of `size` bytes (a positive multiple of
/// `PageSize()`): sealed against shrinking (`F_SEAL_SHRINK`) via `memfd_create`
/// on Linux, a pagefile section via `CreateFileMappingW` on Windows, or an
/// immediately unlinked POSIX `shm_open` region on macOS.
/// Fails with `Misaligned`, `OutOfMemory`, `Unsupported`, or `Os`. Callable only
/// in `unsafe` (E1101).
export SharedRegion.New(size: int): Error!SharedRegion {
    if size <= 0 || !Pages(size) {
        fail Misaligned
    }
    s := sys.VmShmCreate(size)
    if s.err != 0 {
        fail ShmMapErr(s.err)
    }
    return SharedRegion(base: raw.Addr(s.base), n: s.size, h: s.handle)
}

/// Creates or truncates the file at `path` to `size` bytes (a positive byte
/// length) and maps it read-write shared (`MAP_SHARED` on Unix,
/// `CreateFileMappingW` + `MapViewOfFile` on Windows). Useful for crash
/// records and persistent shared mappings. Requires an `Io` capability for
/// filesystem mutation and is callable only in `unsafe` (E1101) because
/// external truncation of the backing file can raise SIGBUS on mapped loads.
/// Linear: end with `Release`.
export SharedRegion.CreateFile(io: Io, path: str, size: int): Error!SharedRegion {
    _ = io
    if size <= 0 || path.Len() == 0 {
        fail Misaligned
    }
    s := sys.VmShmCreateFile(path, size)
    if s.err != 0 {
        fail ShmMapErr(s.err)
    }
    return SharedRegion(base: raw.Addr(s.base), n: s.size, h: s.handle)
}

/// Adopts an OS shared-memory handle (`memfd` or `shm` descriptor on Unix,
/// section `HANDLE` on Windows) into a `SharedRegion`, verifying shrink seals on
/// Linux before mapping. On success `SharedRegion` owns `handle` and closes it
/// on `Release`; on failure `handle` remains with the caller. Callable only in
/// `unsafe` (E1101).
export SharedRegion.FromHandle(handle: uint): Error!SharedRegion {
    s := sys.VmShmAdopt(handle)
    if s.err != 0 {
        fail ShmMapErr(s.err)
    }
    return SharedRegion(base: raw.Addr(s.base), n: s.size, h: s.handle)
}

/// Maps the shared-memory descriptor behind a borrowed `fs.File` (such as one
/// received from `Stream.RecvHandles` or `proc.Inherited` on Linux or macOS),
/// duplicating the descriptor cleanly so the caller still owns and closes `f`.
/// Fails with `Unsupported` on Windows and Nutshell. Callable only in `unsafe`
/// (E1101).
export SharedRegion.FromFile(f: &fs.File): Error!SharedRegion {
    rh := f.IoHandle()
    if !rt.PassNative(rh) {
        fail Unsupported
    }
    var os_fd: uint = 0
    unsafe "rh is a verified native rt.HandleRec owned by borrowed f" {
        os_fd = (*rt.Rec(rh)).os
    }
    d := sys.VmShmDupFd(os_fd)
    if d.err != core.SysErr.None {
        if d.err == core.SysErr.Unsupported {
            fail Unsupported
        }
        fail ShmMapErr(d.os)
    }
    dup_fd := Trunc[uint](d.value)
    r := SharedRegion.FromHandle(dup_fd) else e {
        sys.VmShmClose(raw.Null[u8](), 0, dup_fd)
        fail e
    }
    return r
}

/// Duplicates this region's descriptor into an `fs.File` suitable for
/// `net.Stream.SendHandles` or `proc.Command.handles` on Linux and macOS.
/// Fails with `Unsupported` on Windows and Nutshell. Callable only in `unsafe`
/// (E1101).
export SharedRegion.AsFile(&self): Error!fs.File {
    d := sys.VmShmDupFd(self.h)
    if d.err != core.SysErr.None {
        if d.err == core.SysErr.Unsupported {
            fail Unsupported
        }
        fail ShmMapErr(d.os)
    }
    dup_fd := Trunc[uint](d.value)
    rh := rt.NewHandle(dup_fd, false)
    if rh == 0 {
        sys.VmShmClose(raw.Null[u8](), 0, dup_fd)
        fail OutOfMemory
    }
    return fs.File.Adopt(rt.Passed(h: rh, kind: rt.PassFile, family: 0, port: 0))
}

/// Returns the underlying OS handle (`memfd` / `shm` descriptor on Unix, section
/// `HANDLE` on Windows) while `SharedRegion` retains ownership until `Release`.
/// Callable only in `unsafe` (E1101).
export SharedRegion.Handle(&self): uint {
    return self.h
}

/// Returns the mapped byte size of the region. Callable only in `unsafe` (E1101).
export SharedRegion.Size(&self): int {
    return self.n
}

/// Returns a `VolatileSlice` borrowing `self` over the entire shared region.
/// Peer memory is never materialized as an Mk slice.
export SharedRegion.View(&self): VolatileSlice from self {
    return VolatileSlice(base: self.base, n: self.n)
}

/// Returns an atomic `SharedBytes` view borrowing `self` over the entire
/// shared region for tear-free mixed-width atomic reads and writes.
export SharedRegion.AsSharedBytes(&self): atomic.SharedBytes from self {
    unsafe "self.base..self.base+self.n is mapped for the lifetime of linear SharedRegion kept alive by from self" {
        bytes := raw.Slice[atomic.Atomic[u8]](raw.FromAddr[atomic.Atomic[u8]](self.base), self.n)
        return atomic.SharedBytes.FromAtomic(bytes)
    }
}

/// Unmaps the shared memory view and closes its OS handle. O(1) system calls;
/// allocates nothing. Callable only in `unsafe` (E1101).
export SharedRegion.Release(self) {
    SharedRegion(base, n, h) := self
    unsafe "base and h were created or adopted for this linear SharedRegion alone" {
        sys.VmShmClose(raw.FromAddr[u8](base), n, h)
    }
}
