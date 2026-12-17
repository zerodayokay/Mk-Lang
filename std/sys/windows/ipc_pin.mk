// Why: a handle-passing peer known only by its PID can exit and its PID
// be reused by an unrelated process, and a handle number a peer writes
// names a handle in the peer's table, never one in ours; std.net's WinPipe
// therefore holds the peer process open from connect and moves handles
// only through DuplicateHandle on that held process handle. A broker also
// needs to choose who may open its pipe.
//
// What: WinFileTimeNow, WinPinProcess, WinPushHandle, WinPullHandle,
// WinDropRemoteHandle, WinStageHandle, WinPipeSecurity and WinFreeSecurity.
//
// How: kernel32 OpenProcess, GetProcessTimes (found at run time), the
// process wait state and DuplicateHandle; advapi32's
// ConvertStringSecurityDescriptorToSecurityDescriptorW binds lazily
// (advapi32.lazy.def), and the descriptor it allocates is released with
// kernel32's LocalFree (found at run time).

import std.core
import std.raw

// PROCESS_DUP_HANDLE | PROCESS_QUERY_LIMITED_INFORMATION | SYNCHRONIZE, and
// the same without PROCESS_DUP_HANDLE.
const PinDupAccess: u32 = 0x0010_1040
const PinQueryAccess: u32 = 0x0010_1000
// WAIT_OBJECT_0: a process handle is signaled once the process has exited.
const PinExited: u32 = 0
// ERROR_ACCESS_DENIED and ERROR_INVALID_HANDLE; ERROR_INVALID_PARAMETER is
// OpenProcess's answer for a PID no process holds.
const PinDenied: u32 = 5
const PinBadHandle: u32 = 6
const PinNoProcess: u32 = 87
// SDDL_REVISION_1.
const SddlRevision: u32 = 1
extern ConvertStringSecurityDescriptorToSecurityDescriptorW(
    sddl: *u16,
    revision: u32,
    sd: *uint,
    size: *u32,
): i32

// PinKernel32 is kernel32's entry named by name (NUL-terminated), found at
// run time; null when it is missing.
PinKernel32(name: str): *u8 {
    var k32: [16]u16 = [0; 16]
    _ = Wide("kernel32.dll", mut k32)
    unsafe "kernel32; name is a NUL-terminated constant" {
        m := GetModuleHandleW(raw.Data(&k32))
        if m == 0 {
            return raw.Null[u8]()
        }
        return GetProcAddress(m, raw.StrData(name))
    }
}

// PinForeign reports whether v can name a handle in another process's
// table: not 0 and not a pseudo handle (those have the top bit set and
// name the current process or thread of whoever resolves them).
PinForeign(v: uint): bool {
    return v != 0 && (v >> 63) == 0
}

/// WinFileTimeNow is the system time as a FILETIME: 100 ns units since
/// 1601-01-01 UTC. O(1); allocates nothing.
export WinFileTimeNow(): u64 {
    var t: u64 = 0
    unsafe "kernel32; t is a word in this frame" {
        GetSystemTimePreciseAsFileTime(raw.OfMut(mut t))
    }
    return t
}

/// WinPinProcess opens process pid and keeps it only when it is the
/// process that held pid at not_after (a WinFileTimeNow reading): it was
/// created at or before not_after and has not exited. A PID is reused only
/// after its process is gone, so a live process created by not_after is the
/// one that owned the PID then, and the handle keeps naming it however long
/// it is held. value is the process handle, os 1 when it carries
/// PROCESS_DUP_HANDLE and 0 when only the query and wait rights could be
/// had (a less privileged caller). Fails with Reset when the process exited
/// (no process holds pid, or its process has ended) or was created after
/// not_after, Denied when it cannot be opened at all,
/// and the system's code otherwise. The caller closes the handle with
/// WinCloseHandle. O(1) system calls; allocates nothing.
export WinPinProcess(pid: u32, not_after: u64): OsResult {
    if pid == 0 {
        return Fail(87)
    }
    f := PinKernel32("GetProcessTimes\u{0}")
    if raw.IsNull(f) {
        return FailWith(core.SysErr.Unsupported)
    }
    unsafe "kernel32; the four FILETIMEs are words in this frame" {
        var dup: i64 = 1
        var p := OpenProcess(PinDupAccess, 0, pid)
        if p == 0 {
            e := GetLastError()
            if e == PinNoProcess {
                return FailWith(core.SysErr.Reset)
            }
            if e != PinDenied {
                return Fail(e)
            }
            dup = 0
            p = OpenProcess(PinQueryAccess, 0, pid)
            if p == 0 {
                return LastError()
            }
        }
        var a := u64(raw.Addr(f))
        times := raw.Read(raw.PtrCast[u64, fn(uint, *u64, *u64, *u64, *u64): i32](raw.Of(&a)))
        var created: u64 = 0
        var exited: u64 = 0
        var kernel: u64 = 0
        var user: u64 = 0
        if times(
            p,
            raw.OfMut(mut created),
            raw.OfMut(mut exited),
            raw.OfMut(mut kernel),
            raw.OfMut(mut user),
        ) == 0 {
            r := LastError()
            _ = CloseHandle(p)
            return r
        }
        if created > not_after || WaitForSingleObject(p, 0) == PinExited {
            _ = CloseHandle(p)
            return FailWith(core.SysErr.Reset)
        }
        return OsResult(value: Trunc[i64](p), err: core.SysErr.None, os: dup)
    }
}

/// WinPushHandle duplicates handle of this process into the process proc
/// (a WinPinProcess handle with PROCESS_DUP_HANDLE) with the same access,
/// not inheritable. value is the handle's number in proc's table. O(1)
/// system calls; allocates nothing.
export WinPushHandle(proc: uint, handle: uint): OsResult {
    if proc == 0 {
        return Fail(PinDenied)
    }
    if handle == 0 || handle == InvalidHandle {
        return Fail(PinBadHandle)
    }
    var dup: uint = 0
    unsafe "kernel32; dup is a word in this frame" {
        if DuplicateHandle(
            GetCurrentProcess(),
            handle,
            proc,
            raw.OfMut(mut dup),
            0,
            0,
            IpcDupSameAccess,
        ) == 0 {
            return LastError()
        }
    }
    return Ok(Trunc[i64](dup))
}

/// WinPullHandle moves the handle numbered remote in proc's table (proc a
/// WinPinProcess handle with PROCESS_DUP_HANDLE) into this process: a new
/// handle of this process with the same access, and remote closed in proc
/// whether or not the move succeeds. remote is resolved in proc's table
/// only, so whatever number a peer writes, the result is a handle the
/// peer itself held, never one of ours. Fails with ERROR_INVALID_HANDLE
/// for 0 and for pseudo handles. O(1) system calls; allocates nothing.
export WinPullHandle(proc: uint, remote: uint): OsResult {
    if proc == 0 {
        return Fail(PinDenied)
    }
    if !PinForeign(remote) {
        return Fail(PinBadHandle)
    }
    var out: uint = 0
    unsafe "kernel32; out is a word in this frame" {
        if DuplicateHandle(
            proc,
            remote,
            GetCurrentProcess(),
            raw.OfMut(mut out),
            0,
            0,
            IpcDupSameAccess | IpcDupCloseSource,
        ) == 0 {
            return LastError()
        }
    }
    return Ok(Trunc[i64](out))
}

/// WinDropRemoteHandle closes the handle numbered remote in proc's table
/// (proc a WinPinProcess handle with PROCESS_DUP_HANDLE); nothing for 0,
/// a pseudo handle or a proc of 0. O(1) system calls; allocates nothing.
export WinDropRemoteHandle(proc: uint, remote: uint) {
    if proc == 0 || !PinForeign(remote) {
        return
    }
    unsafe "kernel32; DUPLICATE_CLOSE_SOURCE with no target" {
        _ = DuplicateHandle(proc, remote, 0, raw.Null[uint](), 0, 0, IpcDupCloseSource)
    }
}

/// WinStageHandle duplicates handle within this process with the same
/// access, not inheritable: a copy the peer takes with WinPullHandle,
/// which closes it here, so the caller may close handle at once. O(1)
/// system calls; allocates nothing.
export WinStageHandle(handle: uint): OsResult {
    if handle == 0 || handle == InvalidHandle {
        return Fail(PinBadHandle)
    }
    var out: uint = 0
    unsafe "kernel32; out is a word in this frame" {
        self_h := GetCurrentProcess()
        if DuplicateHandle(
            self_h,
            handle,
            self_h,
            raw.OfMut(mut out),
            0,
            0,
            IpcDupSameAccess,
        ) == 0 {
            return LastError()
        }
    }
    return Ok(Trunc[i64](out))
}

/// WinPipeSecurity converts the SDDL string sddl (as "D:P(A;;GA;;;OW)")
/// to a self-relative security descriptor for WinPipeCreate. value is the
/// descriptor's address; the caller releases it with WinFreeSecurity.
/// Fails with InvalidAddress for an empty string, a NUL byte or more than
/// 4095 UTF-16 units, Unsupported when advapi32 cannot be loaded, and the
/// system's code for a malformed string. O(sddl.Len()); the descriptor is
/// allocated by the system.
export WinPipeSecurity(sddl: str): OsResult {
    if sddl.Len() == 0 {
        return FailWith(core.SysErr.InvalidAddress)
    }
    var w: [4096]u16 = [0; 4096]
    if Wide(sddl, mut w) < 0 {
        return FailWith(core.SysErr.InvalidAddress)
    }
    if !LazyPresent(ConvertStringSecurityDescriptorToSecurityDescriptorW) {
        return FailWith(core.SysErr.Unsupported)
    }
    var sd: uint = 0
    unsafe "advapi32; w is NUL-terminated in this frame, sd a word in it" {
        if ConvertStringSecurityDescriptorToSecurityDescriptorW(
            raw.Data(&w),
            SddlRevision,
            raw.OfMut(mut sd),
            raw.Null[u32](),
        ) == 0 {
            return LastError()
        }
    }
    return Ok(Trunc[i64](sd))
}

/// WinFreeSecurity releases a WinPipeSecurity descriptor; nothing for 0.
/// O(1); frees the system's allocation.
export WinFreeSecurity(sd: uint) {
    if sd == 0 {
        return
    }
    f := PinKernel32("LocalFree\u{0}")
    if raw.IsNull(f) {
        return
    }
    unsafe "kernel32 LocalFree on the descriptor WinPipeSecurity returned" {
        var a := u64(raw.Addr(f))
        free := raw.Read(raw.PtrCast[u64, fn(uint): uint](raw.Of(&a)))
        _ = free(sd)
    }
}
