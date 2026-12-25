// Why: std.sys must expose identical IPC symbols across all OS layers; on
// Nutshell, Windows-specific named pipe and DuplicateHandle entries answer
// Unsupported.
//
// What: WinCurrentPid, WinDuplicateHandle, WinCloseRemoteHandle,
// WinPipeListen, WinPipeNewInstance, WinPipeConnectBegin, WinPipeConnectEnd,
// WinPipeDialOnce, WinPipePeerPid and WinCloseHandle.
//
// How: returns Unsupported on Nutshell.

/// WinCurrentPid returns Unsupported on Nutshell.
export WinCurrentPid(): OsResult {
    return OsResult(value: 0, err: .Unsupported, os: 0)
}

/// WinDuplicateHandle returns Unsupported on Nutshell.
export WinDuplicateHandle(handle: uint, target_pid: u32): OsResult {
    return OsResult(value: 0, err: .Unsupported, os: 0)
}

/// WinCloseRemoteHandle is a no-op on Nutshell.
export WinCloseRemoteHandle(target_pid: u32, remote_handle: uint) {
}

/// WinPipeListen returns Unsupported on Nutshell.
export WinPipeListen(name: str): OsResult {
    return OsResult(value: 0, err: .Unsupported, os: 0)
}

/// WinPipeNewInstance returns Unsupported on Nutshell.
export WinPipeNewInstance(name: str): OsResult {
    return OsResult(value: 0, err: .Unsupported, os: 0)
}

/// WinPipeConnectBegin returns Unsupported on Nutshell.
export WinPipeConnectBegin(pipe_h: uint, ov: mut [4]u64): OsResult {
    return OsResult(value: 0, err: .Unsupported, os: 0)
}

/// WinPipeConnectEnd returns Unsupported on Nutshell.
export WinPipeConnectEnd(pipe_h: uint, ov: mut [4]u64, cancel: bool): OsResult {
    return OsResult(value: 0, err: .Unsupported, os: 0)
}

/// WinPipeDialOnce returns Unsupported on Nutshell.
export WinPipeDialOnce(name: str): OsResult {
    return OsResult(value: 0, err: .Unsupported, os: 0)
}

/// WinPipePeerPid returns Unsupported on Nutshell.
export WinPipePeerPid(h: uint, server: bool): OsResult {
    return OsResult(value: 0, err: .Unsupported, os: 0)
}

/// WinCloseHandle is a no-op on Nutshell.
export WinCloseHandle(h: uint) {
}
