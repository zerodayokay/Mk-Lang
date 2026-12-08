// Why: std.vm.SharedRegion provides cross-process shared memory on Windows
// without aliasing peer-mutable memory into normal slices.
//
// What: VmShm, VmShmCreate, VmShmAdopt, VmShmDupFd and VmShmClose.
//
// How: CreateFileMappingW over the pagefile (PAGE_READWRITE), MapViewOfFile
// (FILE_MAP_READ | FILE_MAP_WRITE), and VirtualQuery (RegionSize at offset
// 24 of MEMORY_BASIC_INFORMATION) when adopting a duplicated section handle.

import std.core
import std.raw

/// VmShm is one mapped shared-memory region: base view address, byte size,
/// the underlying OS handle or descriptor, and the OS error code (0 on ok).
export struct VmShm {
    export base: *u8
    export size: int
    export handle: uint
    export err: i64
}

const ShmMapAccess: u32 = 0x0006
const ShmHandleFlagInherit: u32 = 1

/// VmShmCreate allocates a pagefile-backed section of size bytes and maps it
/// read-write. Fails with GetLastError code in err (87 when size <= 0).
export VmShmCreate(size: int): VmShm {
    if size <= 0 {
        return VmShm(base: raw.Null[u8](), size: 0, handle: 0, err: 87)
    }
    usize := Trunc[uint](size)
    hi := Trunc[u32](u64(usize) >> 32)
    lo := Trunc[u32](u64(usize) & 0xFFFF_FFFF)
    unsafe "kernel32; anonymous pagefile section with non-inheritable handle" {
        h := CreateFileMappingW(VmPagefile, raw.Null[u8](), PageReadWrite, hi, lo, raw.Null[u16]())
        if h == 0 {
            e := i64(GetLastError())
            return VmShm(base: raw.Null[u8](), size: 0, handle: 0, err: if e != 0 { e } else { 8 })
        }
        p := MapViewOfFile(h, ShmMapAccess, 0, 0, usize)
        if raw.IsNull(p) {
            e := i64(GetLastError())
            _ = CloseHandle(h)
            return VmShm(base: raw.Null[u8](), size: 0, handle: 0, err: if e != 0 { e } else { 8 })
        }
        return VmShm(base: p, size: size, handle: h, err: 0)
    }
}

/// VmShmAdopt maps an adopted Windows section handle whole and discovers its
/// byte size via VirtualQuery. Takes ownership of handle on success.
export VmShmAdopt(handle: uint): VmShm {
    if handle == 0 || handle == InvalidHandle {
        return VmShm(base: raw.Null[u8](), size: 0, handle: 0, err: 6)
    }
    var mbi: [6]u64 = [0; 6]
    unsafe "kernel32; MapViewOfFile(0) maps entire section, mbi is local 48-byte MEMORY_BASIC_INFORMATION" {
        p := MapViewOfFile(handle, ShmMapAccess, 0, 0, 0)
        if raw.IsNull(p) {
            e := i64(GetLastError())
            return VmShm(base: raw.Null[u8](), size: 0, handle: 0, err: if e != 0 { e } else { 6 })
        }
        n := VirtualQuery(p, raw.PtrCast[u64, u8](raw.DataMut(mut mbi)), 48)
        if n == 0 {
            e := i64(GetLastError())
            _ = UnmapViewOfFile(p)
            return VmShm(base: raw.Null[u8](), size: 0, handle: 0, err: if e != 0 { e } else { 87 })
        }
        sz := Trunc[int](mbi[3])
        if sz <= 0 {
            _ = UnmapViewOfFile(p)
            return VmShm(base: raw.Null[u8](), size: 0, handle: 0, err: 87)
        }
        _ = SetHandleInformation(handle, ShmHandleFlagInherit, 0)
        return VmShm(base: p, size: sz, handle: handle, err: 0)
    }
}

/// VmShmDupFd duplicates a POSIX descriptor as a cloexec handle; unsupported
/// on Windows (section handles are not file handles).
export VmShmDupFd(handle: uint): OsResult {
    return FailWith(core.SysErr.Unsupported)
}

/// VmShmClose unmaps the shared view and closes the underlying section handle.
export VmShmClose(base: *u8, size: int, handle: uint) {
    unsafe "base and handle belong exclusively to the linear SharedRegion being released" {
        if !raw.IsNull(base) {
            _ = UnmapViewOfFile(base)
        }
        if handle != 0 && handle != InvalidHandle {
            _ = CloseHandle(handle)
        }
    }
}
