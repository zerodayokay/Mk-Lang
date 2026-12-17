// Why: std.vm.SharedRegion provides cross-process shared memory on Linux backed
// by memfd_create and F_SEAL_SHRINK so peers cannot truncate mapped memory and
// trigger SIGBUS.
//
// What: VmShm, VmShmCreate, VmShmAdopt, VmShmDupFd and VmShmClose.
//
// How: memfd_create(MFD_CLOEXEC | MFD_ALLOW_SEALS), ftruncate, fcntl(F_ADD_SEALS,
// F_SEAL_SHRINK), and mmap(MAP_SHARED); VmShmAdopt checks F_GET_SEALS for
// F_SEAL_SHRINK (applying it if missing, or failing before mapping) and reads
// size via fstat.

import std.raw

/// VmShm is one mapped shared-memory region: base view address, byte size,
/// the underlying OS handle or descriptor, and errno (0 on ok).
export struct VmShm {
    export base: *u8
    export size: int
    export handle: uint
    export err: i64
}

const ShmMfdAllowSeals: uint = 2
const ShmFAddSeals: uint = 1033
const ShmFGetSeals: uint = 1034
const ShmFSetFd: uint = 2
const ShmFdCloexec: uint = 1
const ShmFDupFdCloexec: uint = 1030
const ShmFSealShrink: uint = 2
const ShmName: str = "mk-shm\0"

/// VmShmCreate allocates a sealed memfd of size bytes and maps it MAP_SHARED.
export VmShmCreate(size: int): VmShm {
    if size <= 0 {
        return VmShm(base: raw.Null[u8](), size: 0, handle: 0, err: 22)
    }
    unsafe "Linux memfd_create + ftruncate + F_ADD_SEALS(F_SEAL_SHRINK) + mmap(MAP_SHARED)" {
        fd := Syscall(
            Nrs().memfd_create,
            raw.Addr(raw.StrData(ShmName)),
            MfdCloexec | ShmMfdAllowSeals,
            0,
            0,
            0,
            0,
        )
        if IsErr(fd) {
            return VmShm(base: raw.Null[u8](), size: 0, handle: 0, err: VmErrno(fd))
        }
        ufd := Trunc[uint](fd)
        tr := Syscall(Nrs().ftruncate, ufd, Trunc[uint](size), 0, 0, 0, 0)
        if IsErr(tr) {
            _ = Syscall(Nrs().close, ufd, 0, 0, 0, 0, 0)
            return VmShm(base: raw.Null[u8](), size: 0, handle: 0, err: VmErrno(tr))
        }
        sl := Syscall(Nrs().fcntl, ufd, ShmFAddSeals, ShmFSealShrink, 0, 0, 0)
        if IsErr(sl) {
            _ = Syscall(Nrs().close, ufd, 0, 0, 0, 0, 0)
            return VmShm(base: raw.Null[u8](), size: 0, handle: 0, err: VmErrno(sl))
        }
        p := Syscall(Nrs().mmap, 0, Trunc[uint](size), ProtRW, VmMapShared, ufd, 0)
        if IsErr(p) || p == 0 {
            _ = Syscall(Nrs().close, ufd, 0, 0, 0, 0, 0)
            e := if IsErr(p) { VmErrno(p) } else { 12 }
            return VmShm(base: raw.Null[u8](), size: 0, handle: 0, err: e)
        }
        return VmShm(base: raw.FromAddr[u8](Trunc[uint](p)), size, handle: ufd, err: 0)
    }
}

/// VmShmAdopt verifies F_SEAL_SHRINK on memfd handle, queries its size via
/// fstat, sets FD_CLOEXEC, and maps it MAP_SHARED.
export VmShmAdopt(handle: uint): VmShm {
    if handle > 0x7FFF_FFFF {
        return VmShm(base: raw.Null[u8](), size: 0, handle: 0, err: 22)
    }
    var st: [18]u64 = [0; 18]
    unsafe "Linux fcntl(F_GET_SEALS/F_ADD_SEALS) + fstat + mmap(MAP_SHARED); st is local 144 bytes" {
        seals := Syscall(Nrs().fcntl, handle, ShmFGetSeals, 0, 0, 0, 0)
        if IsErr(seals) {
            return VmShm(base: raw.Null[u8](), size: 0, handle: 0, err: VmErrno(seals))
        }
        if (Trunc[uint](seals) & ShmFSealShrink) == 0 {
            add := Syscall(Nrs().fcntl, handle, ShmFAddSeals, ShmFSealShrink, 0, 0, 0)
            if IsErr(add) {
                return VmShm(base: raw.Null[u8](), size: 0, handle: 0, err: VmErrno(add))
            }
        }
        fr := Syscall(Nrs().fstat, handle, raw.Addr(raw.DataMut(mut st)), 0, 0, 0, 0)
        if IsErr(fr) {
            return VmShm(base: raw.Null[u8](), size: 0, handle: 0, err: VmErrno(fr))
        }
        // st_size sits at offset 48 (u64 index 6) on both x86_64 and aarch64.
        sz := Cast[i64](st[6])
        if sz <= 0 {
            return VmShm(base: raw.Null[u8](), size: 0, handle: 0, err: 22)
        }
        p := Syscall(Nrs().mmap, 0, Trunc[uint](sz), ProtRW, VmMapShared, handle, 0)
        if IsErr(p) || p == 0 {
            e := if IsErr(p) { VmErrno(p) } else { 12 }
            return VmShm(base: raw.Null[u8](), size: 0, handle: 0, err: e)
        }
        _ = Syscall(Nrs().fcntl, handle, ShmFSetFd, ShmFdCloexec, 0, 0, 0)
        return VmShm(base: raw.FromAddr[u8](Trunc[uint](p)), size: int(sz), handle, err: 0)
    }
}

/// VmShmDupFd duplicates fd with FD_CLOEXEC so SharedRegion.AsFile can pass it
/// through Stream.SendHandles or Command.handles.
export VmShmDupFd(handle: uint): OsResult {
    if handle > 0x7FFF_FFFF {
        return Fail(22)
    }
    unsafe "Linux fcntl F_DUPFD_CLOEXEC on valid caller fd" {
        r := Syscall(Nrs().fcntl, handle, ShmFDupFdCloexec, 3, 0, 0, 0)
        if IsErr(r) {
            return Fail(VmErrno(r))
        }
        return Ok(i64(r))
    }
}

/// VmShmClose unmaps the view and closes the memfd descriptor.
export VmShmClose(base: *u8, size: int, handle: uint) {
    unsafe "base and handle belong exclusively to the linear SharedRegion being released" {
        if !raw.IsNull(base) && size > 0 {
            _ = Syscall(Nrs().munmap, raw.Addr(base), Trunc[uint](size), 0, 0, 0, 0)
        }
        if handle <= 0x7FFF_FFFF {
            _ = Syscall(Nrs().close, handle, 0, 0, 0, 0, 0)
        }
    }
}

/// VmShmCreateFile creates or truncates the file at `path` to `size` bytes and
/// maps it MAP_SHARED read-write.
export VmShmCreateFile(path: str, size: int): VmShm {
    if size <= 0 || path.Len() == 0 {
        return VmShm(base: raw.Null[u8](), size: 0, handle: 0, err: 22)
    }
    var c: [4096]u8 = [0; 4096]
    if !CPath(path, mut c) {
        return VmShm(base: raw.Null[u8](), size: 0, handle: 0, err: 36)
    }
    unsafe "Linux openat + ftruncate + mmap(MAP_SHARED) on local NUL-terminated path c" {
        fd := Syscall(
            Nrs().openat,
            AtFdcwd,
            raw.Addr(raw.Data(&c)),
            ORdWrCreateTrunc | OCloExec,
            0o600,
            0,
            0,
        )
        if IsErr(fd) {
            return VmShm(base: raw.Null[u8](), size: 0, handle: 0, err: VmErrno(fd))
        }
        ufd := Trunc[uint](fd)
        tr := Syscall(Nrs().ftruncate, ufd, Trunc[uint](size), 0, 0, 0, 0)
        if IsErr(tr) {
            _ = Syscall(Nrs().close, ufd, 0, 0, 0, 0, 0)
            return VmShm(base: raw.Null[u8](), size: 0, handle: 0, err: VmErrno(tr))
        }
        p := Syscall(Nrs().mmap, 0, Trunc[uint](size), ProtRW, VmMapShared, ufd, 0)
        if IsErr(p) || p == 0 {
            _ = Syscall(Nrs().close, ufd, 0, 0, 0, 0, 0)
            e := if IsErr(p) { VmErrno(p) } else { 12 }
            return VmShm(base: raw.Null[u8](), size: 0, handle: 0, err: e)
        }
        return VmShm(base: raw.FromAddr[u8](Trunc[uint](p)), size, handle: ufd, err: 0)
    }
}
