// Why: std.sys must expose identical IPC symbols across all OS layers; on
// macOS, the Windows entries std.net's WinPipe uses to hold its peer process
// and move handles through it answer Unsupported.
//
// What: WinFileTimeNow, WinPinProcess, WinPushHandle, WinPullHandle,
// WinDropRemoteHandle, WinStageHandle, WinPipeSecurity, WinFreeSecurity and
// WinPipeCreate.
//
// How: returns Unsupported (WinFileTimeNow 0; the closers do nothing).

/// WinFileTimeNow is 0 outside Windows.
export WinFileTimeNow(): u64 {
    return 0
}

/// WinPinProcess returns Unsupported outside Windows.
export WinPinProcess(pid: u32, not_after: u64): OsResult {
    return OsResult(value: 0, err: .Unsupported, os: 0)
}

/// WinPushHandle returns Unsupported outside Windows.
export WinPushHandle(proc: uint, handle: uint): OsResult {
    return OsResult(value: 0, err: .Unsupported, os: 0)
}

/// WinPullHandle returns Unsupported outside Windows.
export WinPullHandle(proc: uint, remote: uint): OsResult {
    return OsResult(value: 0, err: .Unsupported, os: 0)
}

/// WinDropRemoteHandle does nothing outside Windows.
export WinDropRemoteHandle(proc: uint, remote: uint) {
}

/// WinStageHandle returns Unsupported outside Windows.
export WinStageHandle(handle: uint): OsResult {
    return OsResult(value: 0, err: .Unsupported, os: 0)
}

/// WinPipeSecurity returns Unsupported outside Windows.
export WinPipeSecurity(sddl: str): OsResult {
    return OsResult(value: 0, err: .Unsupported, os: 0)
}

/// WinFreeSecurity does nothing outside Windows.
export WinFreeSecurity(sd: uint) {
}

/// WinPipeCreate returns Unsupported outside Windows.
export WinPipeCreate(name: str, first: bool, sd: uint): OsResult {
    return OsResult(value: 0, err: .Unsupported, os: 0)
}
