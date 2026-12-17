// Why: Windows IPC passes handles across processes by duplicating handles into
// a known peer PID over a kernel-authenticated named pipe or explicit target PID.
//
// What: WinCurrentPid, WinDuplicateHandle, WinCloseRemoteHandle, WinPipeListen,
// WinPipeNewInstance, WinPipeCreate, WinPipeConnectBegin, WinPipeConnectEnd,
// WinPipeDialOnce, WinPipePeerPid and WinCloseHandle.
//
// How: kernel32 CreateNamedPipeW, ConnectNamedPipe, CreateFileW, OpenProcess,
// DuplicateHandle, GetNamedPipeClientProcessId and GetNamedPipeServerProcessId,
// wired to the runtime IOCP port via PollAttach once connected.

import std.core
import std.raw

const IpcProcessDupHandle: u32 = 0x0040
const IpcDupCloseSource: u32 = 0x0001
const IpcDupSameAccess: u32 = 0x0002
const IpcPipeAccessDuplex: u32 = 0x0003
const IpcFlagFirstPipeInstance: u32 = 0x0008_0000
const IpcPipeModeRejectRemote: u32 = 0x0008
const IpcPipeMaxInstances: u32 = 255
const IpcPipeBufBytes: u32 = 65536
const IpcGenericRW: u32 = 0xC000_0000
const IpcOpenExisting: u32 = 3
const IpcErrFileNotFound: u32 = 2
const IpcErrAccessDenied: u32 = 5
const IpcErrPipeBusy: u32 = 231
const IpcErrPipeConnected: u32 = 535
const IpcErrIoPending: u32 = 997

// PipeWide validates a `\\.\pipe\<name>` path and converts it to UTF-16.
PipeWide(name: str, w: mut [260]u16): bool {
    if name.Len() <= 9 || !name.StartsWith("\\\\.\\pipe\\") {
        return false
    }
    return Wide(name, w) >= 0
}

/// WinCurrentPid returns the calling process's Windows PID.
export WinCurrentPid(): OsResult {
    unsafe "kernel32 GetCurrentProcessId takes no arguments" {
        return Ok(i64(GetCurrentProcessId()))
    }
}

/// WinDuplicateHandle duplicates handle into target_pid with DUPLICATE_SAME_ACCESS.
/// It opens target_pid anew, so a PID reused since the caller learned it
/// names another process: a connected peer's handles move through
/// WinPinProcess's handle instead (WinPushHandle, WinPullHandle).
export WinDuplicateHandle(handle: uint, target_pid: u32): OsResult {
    if handle == 0 || handle == InvalidHandle {
        return Fail(6)
    }
    var dup: uint = 0
    unsafe "kernel32 OpenProcess + DuplicateHandle; dup is local" {
        dst := OpenProcess(IpcProcessDupHandle, 0, target_pid)
        if dst == 0 {
            return LastError()
        }
        ok := DuplicateHandle(
            GetCurrentProcess(),
            handle,
            dst,
            raw.OfMut(mut dup),
            0,
            0,
            IpcDupSameAccess,
        )
        e := if ok == 0 { GetLastError() } else { 0 }
        _ = CloseHandle(dst)
        if ok == 0 {
            return Fail(e)
        }
        return Ok(Trunc[i64](dup))
    }
}

/// WinCloseRemoteHandle closes remote_handle inside target_pid on rollback paths.
export WinCloseRemoteHandle(target_pid: u32, remote_handle: uint) {
    if remote_handle == 0 || remote_handle == InvalidHandle {
        return
    }
    unsafe "kernel32 OpenProcess + DuplicateHandle(DUPLICATE_CLOSE_SOURCE)" {
        dst := OpenProcess(IpcProcessDupHandle, 0, target_pid)
        if dst == 0 {
            return
        }
        _ = DuplicateHandle(dst, remote_handle, 0, raw.Null[uint](), 0, 0, IpcDupCloseSource)
        _ = CloseHandle(dst)
    }
}

// PipeCreateRaw creates one instance of pipe name; sd is a security
// descriptor's address (WinPipeSecurity) or 0 for the default one.
PipeCreateRaw(name: str, first: bool, sd: uint): OsResult {
    var w: [260]u16 = [0; 260]
    if !PipeWide(name, mut w) {
        return FailWith(core.SysErr.InvalidAddress)
    }
    flags := IpcPipeAccessDuplex | FlagOverlapped | (if first { IpcFlagFirstPipeInstance } else { 0 })
    // SECURITY_ATTRIBUTES: nLength (24) in the first word, the descriptor in
    // the second, bInheritHandle 0 in the third.
    var sa: [3]u64 = [24, u64(sd), 0]
    unsafe "w is a valid NUL-terminated UTF-16 pipe name on the stack; sa lives in this frame" {
        sap := if sd == 0 { raw.Null[u8]() } else { raw.PtrCast[u64, u8](raw.DataMut(mut sa)) }
        h := CreateNamedPipeW(raw.Data(&w), flags, IpcPipeModeRejectRemote, IpcPipeMaxInstances,
            IpcPipeBufBytes, IpcPipeBufBytes, 0, sap)
        if h == InvalidHandle {
            e := GetLastError()
            if first && e == IpcErrAccessDenied {
                return FailWith(core.SysErr.AddrInUse)
            }
            return Fail(e)
        }
        return Ok(Trunc[i64](h))
    }
}

/// WinPipeListen creates the initial named-pipe instance with FILE_FLAG_FIRST_PIPE_INSTANCE.
export WinPipeListen(name: str): OsResult {
    return PipeCreateRaw(name, true, 0)
}

/// WinPipeNewInstance creates a subsequent listening named-pipe instance.
export WinPipeNewInstance(name: str): OsResult {
    return PipeCreateRaw(name, false, 0)
}

/// WinPipeCreate creates a listening instance of pipe name guarded by the
/// security descriptor sd (WinPipeSecurity; 0 for the default DACL), the
/// first instance (FILE_FLAG_FIRST_PIPE_INSTANCE: AddrInUse when the name
/// is taken) when first. O(1) system calls; allocates nothing.
export WinPipeCreate(name: str, first: bool, sd: uint): OsResult {
    return PipeCreateRaw(name, first, sd)
}

/// WinPipeConnectBegin starts an overlapped ConnectNamedPipe on pipe_h.
/// Returns Ok(1) if a client was already waiting; returns Ok(0) with os = event HANDLE if pending.
export WinPipeConnectBegin(pipe_h: uint, ov: mut [4]u64): OsResult {
    unsafe "ov is caller-pinned 32-byte OVERLAPPED storage for the duration until WinPipeConnectEnd" {
        ev := CreateEventW(raw.Null[u8](), 1, 0, raw.Null[u16]())
        if ev == 0 {
            return LastError()
        }
        ov[0] = 0
        ov[1] = 0
        ov[2] = 0
        ov[3] = u64(ev)
        ovp := raw.PtrCast[u64, u8](raw.DataMut(ov))
        if ConnectNamedPipe(pipe_h, ovp) != 0 {
            _ = CloseHandle(ev)
            ov[3] = 0
            if !PollAttach(pipe_h) {
                return LastError()
            }
            return Ok(1)
        }
        e := GetLastError()
        if e == IpcErrPipeConnected {
            _ = CloseHandle(ev)
            ov[3] = 0
            if !PollAttach(pipe_h) {
                return LastError()
            }
            return Ok(1)
        }
        if e == IpcErrIoPending {
            return OsResult(value: 0, err: core.SysErr.None, os: Trunc[i64](ev))
        }
        _ = CloseHandle(ev)
        ov[3] = 0
        return Fail(e)
    }
}

/// WinPipeConnectEnd completes or cancels an overlapped ConnectNamedPipe while ov is still live.
export WinPipeConnectEnd(pipe_h: uint, ov: mut [4]u64, cancel: bool): OsResult {
    var done: u32 = 0
    unsafe "ov stays live on caller stack until GetOverlappedResult returns" {
        ovp := raw.PtrCast[u64, u8](raw.DataMut(ov))
        if cancel {
            _ = CancelIoEx(pipe_h, ovp)
            _ = GetOverlappedResult(pipe_h, ovp, raw.OfMut(mut done), 1)
            return FailWith(core.SysErr.Canceled)
        }
        if GetOverlappedResult(pipe_h, ovp, raw.OfMut(mut done), 1) == 0 {
            return LastError()
        }
        if !PollAttach(pipe_h) {
            return LastError()
        }
        return Ok(0)
    }
}

/// WinPipeDialOnce opens a client handle to an existing named pipe and attaches it to IOCP.
export WinPipeDialOnce(name: str): OsResult {
    var w: [260]u16 = [0; 260]
    if !PipeWide(name, mut w) {
        return FailWith(core.SysErr.InvalidAddress)
    }
    unsafe "w is a valid NUL-terminated UTF-16 pipe name on the stack" {
        h := CreateFileW(
            raw.Data(&w),
            IpcGenericRW,
            0,
            raw.Null[u8](),
            IpcOpenExisting,
            FlagOverlapped,
            0,
        )
        if h == InvalidHandle {
            e := GetLastError()
            if e == IpcErrFileNotFound {
                return FailWith(core.SysErr.Refused)
            }
            if e == IpcErrPipeBusy {
                return OsResult(value: 0, err: core.SysErr.Other, os: i64(IpcErrPipeBusy))
            }
            return Fail(e)
        }
        if !PollAttach(h) {
            r := LastError()
            _ = CloseHandle(h)
            return r
        }
        return Ok(Trunc[i64](h))
    }
}

/// WinPipePeerPid queries the kernel-authenticated client or server PID of pipe handle h.
export WinPipePeerPid(h: uint, server: bool): OsResult {
    var pid: u32 = 0
    unsafe "pid is a local DWORD" {
        ok := if server {
            GetNamedPipeClientProcessId(h, raw.OfMut(mut pid))
        } else {
            GetNamedPipeServerProcessId(h, raw.OfMut(mut pid))
        }
        if ok == 0 {
            return LastError()
        }
        return Ok(i64(pid))
    }
}

/// WinCloseHandle closes a raw OS handle.
export WinCloseHandle(h: uint) {
    unsafe "caller owns raw OS handle h" {
        if h != 0 && h != InvalidHandle {
            _ = CloseHandle(h)
        }
    }
}
