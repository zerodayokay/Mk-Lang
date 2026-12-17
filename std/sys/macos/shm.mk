// Why: std.vm.SharedRegion provides cross-process shared memory on macOS via
// POSIX shm_open, immediate shm_unlink (clean global namespace), ftruncate and
// MAP_SHARED.
//
// What: VmShm, VmShmCreate, VmShmAdopt, VmShmDupFd and VmShmClose.
//
// How: formats a short <=30-byte "/mks-<pid>-<seq>" name, opens with
// O_RDWR | O_CREAT | O_EXCL, unlinks immediately so no entry persists on exit,
// sets FD_CLOEXEC via fcntl, sizes with ftruncate, and maps MAP_SHARED.

import std.core
import std.raw
import std.sys.lc

/// VmShm is one mapped shared-memory region: base view address, byte size,
/// the underlying OS descriptor, and errno (0 on ok).
export struct VmShm {
    export base: *u8
    export size: int
    export handle: uint
    export err: i64
}

const ShmMapShared: i32 = 1
const ShmEexist: i64 = 17
var ShmSeq: raw.Atomic[u64] = raw.Atomic[u64].New(0)

// ShmAppendDec appends unsigned v in base 10 into buf at start; returns next offset.
ShmAppendDec(buf: mut [32]u8, start: int, v: u64): int {
    var d: [20]u8 = [0; 20]
    var n := 0
    var x := v
    for {
        d[n] = Trunc[u8](48 + (x % 10))
        n += 1
        x = x / 10
        if x == 0 {
            break
        }
    }
    var idx := start
    for i in 0..n {
        buf[idx] = d[n - 1 - i]
        idx += 1
    }
    return idx
}

// ShmFormatName formats "/mks-<pid>-<seq>\0" strictly within Darwin's 31-char limit.
ShmFormatName(buf: mut [32]u8, pid: u64, seq: u64) {
    buf[0] = 47  // '/'
    buf[1] = 109 // 'm'
    buf[2] = 107 // 'k'
    buf[3] = 115 // 's'
    buf[4] = 45  // '-'
    var idx := ShmAppendDec(buf, 5, pid % 1000000)
    buf[idx] = 45 // '-'
    idx += 1
    idx = ShmAppendDec(buf, idx, seq % 1000000000)
    buf[idx] = 0
}

/// VmShmCreate creates a POSIX shm object of size bytes, unlinks its name right
/// away, truncates to size, and maps it MAP_SHARED.
export VmShmCreate(size: int): VmShm {
    if size <= 0 {
        return VmShm(base: raw.Null[u8](), size: 0, handle: 0, err: 22)
    }
    var name: [32]u8 = [0; 32]
    unsafe "libSystem shm_open + shm_unlink + ftruncate + mmap(MAP_SHARED)" {
        pid := Trunc[u64](getpid())
        var fd: i32 = -1
        for _ in 0..16 {
            seq := ShmSeq.Add(1)
            ShmFormatName(mut name, pid, seq)
            fd = shm_open(raw.Data(&name), ORdWr | OCreat | OExcl, i32(0o600))
            if fd >= 0 {
                break
            }
            e := Errno()
            if e != ShmEexist {
                return VmShm(base: raw.Null[u8](), size: 0, handle: 0, err: e)
            }
        }
        if fd < 0 {
            return VmShm(base: raw.Null[u8](), size: 0, handle: 0, err: ShmEexist)
        }
        _ = shm_unlink(raw.Data(&name))
        _ = fcntl(fd, UxFSetFd, UxFdCloExec)
        if ftruncate(fd, i64(size)) != 0 {
            e := Errno()
            _ = lc.CloseFd(fd)
            return VmShm(base: raw.Null[u8](), size: 0, handle: 0, err: e)
        }
        p := mmap(raw.Null[u8](), Trunc[uint](size), ProtRW, ShmMapShared, fd, 0)
        if raw.Addr(p) == 0xFFFF_FFFF_FFFF_FFFF || raw.IsNull(p) {
            e := Errno()
            _ = lc.CloseFd(fd)
            return VmShm(base: raw.Null[u8](), size: 0, handle: 0, err: if e != 0 { e } else { 12 })
        }
        return VmShm(base: p, size, handle: Trunc[uint](fd), err: 0)
    }
}

/// VmShmAdopt queries the shm descriptor's size via fstat, sets FD_CLOEXEC,
/// and maps it MAP_SHARED.
export VmShmAdopt(handle: uint): VmShm {
    if handle > 0x7FFF_FFFF {
        return VmShm(base: raw.Null[u8](), size: 0, handle: 0, err: 22)
    }
    var st: [18]u64 = [0; 18]
    unsafe "libSystem fstat + mmap(MAP_SHARED) on caller shm fd" {
        if StatFd(handle, mut st) != 0 {
            return VmShm(base: raw.Null[u8](), size: 0, handle: 0, err: Errno())
        }
        sz := Cast[i64](st[12]) // StSize = 96 in Darwin struct stat
        if sz <= 0 {
            return VmShm(base: raw.Null[u8](), size: 0, handle: 0, err: 22)
        }
        fd := Trunc[i32](handle)
        p := mmap(raw.Null[u8](), Trunc[uint](sz), ProtRW, ShmMapShared, fd, 0)
        if raw.Addr(p) == 0xFFFF_FFFF_FFFF_FFFF || raw.IsNull(p) {
            e := Errno()
            return VmShm(base: raw.Null[u8](), size: 0, handle: 0, err: if e != 0 { e } else { 12 })
        }
        _ = fcntl(fd, UxFSetFd, UxFdCloExec)
        return VmShm(base: p, size: int(sz), handle, err: 0)
    }
}

/// VmShmDupFd duplicates fd with F_DUPFD_CLOEXEC for handle passing.
export VmShmDupFd(handle: uint): OsResult {
    if handle > 0x7FFF_FFFF {
        return Fail(22)
    }
    unsafe "libSystem fcntl F_DUPFD_CLOEXEC on valid caller fd" {
        d := fcntl(Trunc[i32](handle), PxFDupFdCloExec, 3)
        if d < 0 {
            return Fail(Errno())
        }
        return Ok(i64(d))
    }
}

/// VmShmClose unmaps the view and closes the shm descriptor.
export VmShmClose(base: *u8, size: int, handle: uint) {
    unsafe "base and handle belong exclusively to the linear SharedRegion being released" {
        if !raw.IsNull(base) && size > 0 {
            _ = munmap(base, Trunc[uint](size))
        }
        if handle <= 0x7FFF_FFFF {
            _ = lc.CloseFd(Trunc[i32](handle))
        }
    }
}

/// VmShmCreateFile creates or truncates the file at `path` to `size` bytes and
/// maps it MAP_SHARED read-write.
export VmShmCreateFile(path: str, size: int): VmShm {
    if size <= 0 || path.Len() == 0 {
        return VmShm(base: raw.Null[u8](), size: 0, handle: 0, err: 22)
    }
    var c: [1024]u8 = [0; 1024]
    if !CPath(path, mut c) {
        return VmShm(base: raw.Null[u8](), size: 0, handle: 0, err: 63)
    }
    r := OpenPath(&c, ORdWr | OCreat | OTrunc | OCloExec, i32(0o600))
    if r.err != core.SysErr.None {
        return VmShm(
            base: raw.Null[u8](),
            size: 0,
            handle: 0,
            err: if r.os != 0 { r.os } else { 22 },
        )
    }
    fd := Trunc[i32](r.value)
    unsafe "libSystem ftruncate + mmap(MAP_SHARED) on open file descriptor" {
        if ftruncate(fd, i64(size)) != 0 {
            e := Errno()
            _ = lc.CloseFd(fd)
            return VmShm(base: raw.Null[u8](), size: 0, handle: 0, err: e)
        }
        p := mmap(raw.Null[u8](), Trunc[uint](size), ProtRW, ShmMapShared, fd, 0)
        if raw.Addr(p) == 0xFFFF_FFFF_FFFF_FFFF || raw.IsNull(p) {
            e := Errno()
            _ = lc.CloseFd(fd)
            return VmShm(base: raw.Null[u8](), size: 0, handle: 0, err: if e != 0 { e } else { 12 })
        }
        return VmShm(base: p, size, handle: Trunc[uint](fd), err: 0)
    }
}
