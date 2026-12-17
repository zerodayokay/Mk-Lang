// Why: a handle staged for a peer to take must be closed exactly once,
// either by the peer's take or by the sender when the peer never takes
// it; a number closed by the peer may be reused at once, so the two sides
// first decide atomically who owns the staged copies.
//
// What: WinClaimNew, WinClaim, WinClaimTaken, WinCopyRemoteHandle and
// WinPipePeerGone.
//
// How: the claim token is a semaphore with count 0 and maximum 1, and
// ReleaseSemaphore's 0-to-1 step is the claim, which succeeds for one side
// only; DuplicateHandle without DUPLICATE_CLOSE_SOURCE copies a handle
// out of a held process; the process wait state, ntdll's
// NtQueryInformationFile pipe state and kernel32's PeekNamedPipe (both
// found at run time) tell whether the peer can still read a frame.

import std.raw

// WAIT_OBJECT_0.
const ClaimSignaled: u32 = 0
// ERROR_BROKEN_PIPE, ERROR_NO_DATA and ERROR_PIPE_NOT_CONNECTED: the pipe's
// other end is closed.
const ClaimBrokenPipe: u32 = 109
const ClaimNoData: u32 = 232
const ClaimNotConnected: u32 = 233
// FilePipeLocalInformation, and the NamedPipeState values of a pipe end
// whose other end is gone: FILE_PIPE_DISCONNECTED_STATE and
// FILE_PIPE_CLOSING_STATE.
const ClaimPipeLocalInfo: u32 = 24
const ClaimPipeDisconnected: u32 = 1
const ClaimPipeClosing: u32 = 4

// ClaimPipeState is the NamedPipeState of pipe from NtQueryInformationFile,
// or 0 when ntdll's entry is missing or the query fails.
ClaimPipeState(pipe: uint): u32 {
    unsafe "ntdll; the name is a NUL-terminated constant; iosb and info are this frame's" {
        var name: [16]u16 = [0; 16]
        _ = Wide("ntdll.dll", mut name)
        m := GetModuleHandleW(raw.Data(&name))
        p := if m != 0 { GetProcAddress(
            m,
            raw.StrData("NtQueryInformationFile\u{0}"),
        ) } else { raw.Null[u8]() }
        if raw.IsNull(p) {
            return 0
        }
        var a := u64(raw.Addr(p))
        f := raw.Read(raw.PtrCast[u64, fn(uint, *u64, *u8, u32, u32): i32](raw.Of(&a)))
        // IO_STATUS_BLOCK is two words; FILE_PIPE_LOCAL_INFORMATION ten
        // ULONGs, NamedPipeState the ninth.
        var iosb: [2]u64 = [0; 2]
        var info: [10]u32 = [0; 10]
        if f(
            pipe,
            raw.DataMut(mut iosb),
            raw.PtrCast[u32, u8](raw.DataMut(mut info)),
            40,
            ClaimPipeLocalInfo,
        ) != 0 {
            return 0
        }
        return info[8]
    }
}

/// WinClaimNew creates a claim token: a semaphore with count 0 and maximum
/// 1, not inheritable. value is its handle, which the caller closes with
/// WinCloseHandle. O(1) system calls; allocates nothing.
export WinClaimNew(): OsResult {
    unsafe "kernel32; no name and no security attributes" {
        h := CreateSemaphoreW(raw.Null[u8](), 0, 1, raw.Null[u16]())
        if h == 0 {
            return LastError()
        }
        return Ok(Trunc[i64](h))
    }
}

/// WinClaim claims the token token (a handle to a WinClaimNew semaphore,
/// or to anything else): it succeeds for the first caller only, across
/// every handle to the same token in every process, and fails with the
/// system's code (ERROR_TOO_MANY_POSTS once claimed; another code when
/// token is no semaphore) otherwise. O(1) system calls; allocates nothing.
export WinClaim(token: uint): OsResult {
    if token == 0 || token == InvalidHandle {
        return Fail(6)
    }
    unsafe "kernel32; no previous-count word" {
        if ReleaseSemaphore(token, 1, raw.Null[i32]()) == 0 {
            return LastError()
        }
    }
    return Ok(0)
}

/// WinClaimTaken reports whether the token token was claimed by WinClaim
/// since it was made or last seen taken, and returns it to unclaimed: the
/// caller that made the token uses it to learn that the other side claimed
/// it, then never claims it itself. O(1) system calls; allocates nothing.
export WinClaimTaken(token: uint): bool {
    if token == 0 || token == InvalidHandle {
        return false
    }
    unsafe "kernel32; a zero timeout never blocks" {
        return WaitForSingleObject(token, 0) == ClaimSignaled
    }
}

/// WinCopyRemoteHandle copies the handle numbered remote in proc's table
/// (proc a WinPinProcess handle with PROCESS_DUP_HANDLE) into this process
/// with the same access, not inheritable, leaving remote open in proc.
/// remote is resolved in proc's table only. Fails with
/// ERROR_INVALID_HANDLE for 0 and for pseudo handles and ERROR_ACCESS_DENIED
/// for a proc of 0. O(1) system calls; allocates nothing.
export WinCopyRemoteHandle(proc: uint, remote: uint): OsResult {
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
            IpcDupSameAccess,
        ) == 0 {
            return LastError()
        }
    }
    return Ok(Trunc[i64](out))
}

/// WinPipePeerGone reports whether the peer of the connected pipe end pipe
/// can no longer read from it: its process proc (0 when none is held) has
/// exited, or the pipe reports its other end closed, through its pipe state
/// (disconnected or closing, unread bytes or not) or, when that cannot be
/// read, PeekNamedPipe's ERROR_BROKEN_PIPE, ERROR_NO_DATA or
/// ERROR_PIPE_NOT_CONNECTED. Any other answer is false. O(1) system calls;
/// allocates nothing.
export WinPipePeerGone(pipe: uint, proc: uint): bool {
    if pipe == 0 || pipe == InvalidHandle {
        return false
    }
    unsafe "kernel32; avail is a word in this frame" {
        if proc != 0 && WaitForSingleObject(proc, 0) == ClaimSignaled {
            return true
        }
    }
    st := ClaimPipeState(pipe)
    if st != 0 {
        return st == ClaimPipeDisconnected || st == ClaimPipeClosing
    }
    unsafe "kernel32; avail is a word in this frame" {
        f := PinKernel32("PeekNamedPipe\u{0}")
        if raw.IsNull(f) {
            return false
        }
        var a := u64(raw.Addr(f))
        peek := raw.Read(raw.PtrCast[u64, fn(uint, *u8, u32, *u32, *u32, *u32): i32](raw.Of(&a)))
        var avail: u32 = 0
        if peek(
            pipe,
            raw.Null[u8](),
            0,
            raw.Null[u32](),
            raw.OfMut(mut avail),
            raw.Null[u32](),
        ) != 0 {
            return false
        }
        e := GetLastError()
        return e == ClaimBrokenPipe || e == ClaimNoData || e == ClaimNotConnected
    }
}
