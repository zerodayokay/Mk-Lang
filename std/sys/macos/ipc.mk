// Why: std.sys must expose identical IPC symbols across all OS layers; on
// macOS, handle passing uses Unix-domain SCM_RIGHTS so Windows-specific named
// pipe and DuplicateHandle entries answer Unsupported.
//
// What: stub implementations of WinCurrentPid, WinDuplicateHandle,
// WinCloseRemoteHandle, WinPipeListen, WinPipeNewInstance, WinPipeConnectBegin,
// WinPipeConnectEnd, WinPipeDialOnce, WinPipePeerPid and WinCloseHandle.
//
// How: returns Unsupported on non-Windows targets.

/// WinCurrentPid returns Unsupported outside Windows.
export WinCurrentPid(): OsResult {
    return FailWith(.Unsupported)
}

/// WinDuplicateHandle returns Unsupported outside Windows.
export WinDuplicateHandle(handle: uint, target_pid: u32): OsResult {
    return FailWith(.Unsupported)
}

/// WinCloseRemoteHandle is a no-op outside Windows.
export WinCloseRemoteHandle(target_pid: u32, remote_handle: uint) {
}

/// WinPipeListen returns Unsupported outside Windows.
export WinPipeListen(name: str): OsResult {
    return FailWith(.Unsupported)
}

/// WinPipeNewInstance returns Unsupported outside Windows.
export WinPipeNewInstance(name: str): OsResult {
    return FailWith(.Unsupported)
}

/// WinPipeConnectBegin returns Unsupported outside Windows.
export WinPipeConnectBegin(pipe_h: uint, ov: mut [4]u64): OsResult {
    return FailWith(.Unsupported)
}

/// WinPipeConnectEnd returns Unsupported outside Windows.
export WinPipeConnectEnd(pipe_h: uint, ov: mut [4]u64, cancel: bool): OsResult {
    return FailWith(.Unsupported)
}

/// WinPipeDialOnce returns Unsupported outside Windows.
export WinPipeDialOnce(name: str): OsResult {
    return FailWith(.Unsupported)
}

/// WinPipePeerPid returns Unsupported outside Windows.
export WinPipePeerPid(h: uint, server: bool): OsResult {
    return FailWith(.Unsupported)
}

/// WinCloseHandle is a no-op outside Windows.
export WinCloseHandle(h: uint) {
}
