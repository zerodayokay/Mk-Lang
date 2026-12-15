// Why: std.sys must expose identical shared-memory symbols across all hosted
// targets; the placeholder Nutshell target answers Unsupported (errno 38).
//
// What: VmShm, VmShmCreate, VmShmAdopt, VmShmDupFd and VmShmClose.
//
// How: returns Unsupported on Nutshell.

import std.core
import std.raw

/// VmShm matches std/sys/linux's contract; Nutshell returns errno 38.
export struct VmShm {
    export base: *u8
    export size: int
    export handle: uint
    export err: i64
}

/// VmShmCreate returns errno 38 (ENOSYS) on Nutshell.
export VmShmCreate(size: int): VmShm {
    return VmShm(base: raw.Null[u8](), size: 0, handle: 0, err: 38)
}

/// VmShmAdopt returns errno 38 (ENOSYS) on Nutshell.
export VmShmAdopt(handle: uint): VmShm {
    return VmShm(base: raw.Null[u8](), size: 0, handle: 0, err: 38)
}

/// VmShmDupFd returns Unsupported on Nutshell.
export VmShmDupFd(handle: uint): OsResult {
    return OsResult(value: 0, err: core.SysErr.Unsupported, os: 0)
}

/// VmShmClose is a no-op on Nutshell.
export VmShmClose(base: *u8, size: int, handle: uint) {
}

/// VmShmCreateFile returns errno 38 (ENOSYS) on Nutshell.
export VmShmCreateFile(path: str, size: int): VmShm {
    _ = path
    _ = size
    return VmShm(base: raw.Null[u8](), size: 0, handle: 0, err: 38)
}
