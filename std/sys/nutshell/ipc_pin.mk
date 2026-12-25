// Why: std.sys must expose identical IPC symbols across all OS layers; on
// Nutshell, the Windows entries std.net's WinPipe uses to hold its peer process
// and move handles through it answer Unsupported.
//
// What: WinFileTimeNow, WinPinProcess, WinPushHandle, WinPullHandle,
// WinDropRemoteHandle, WinStageHandle, WinPipeSecurity, WinFreeSecurity and
// WinPipeCreate.
//
// How: returns Unsupported (WinFileTimeNow 0; the closers do nothing).

/// WinFileTimeNow is 0 on Nutshell.
export WinFileTimeNow(): u64 {
    return 0
}

/// WinPinProcess returns Unsupported on Nutshell.
export WinPinProcess(pid: u32, not_after: u64): OsResult {
    return OsResult(value: 0, err: .Unsupported, os: 0)
}

/// WinPushHandle returns Unsupported on Nutshell.
export WinPushHandle(proc: uint, handle: uint): OsResult {
    return OsResult(value: 0, err: .Unsupported, os: 0)
}

/// WinPullHandle returns Unsupported on Nutshell.
export WinPullHandle(proc: uint, remote: uint): OsResult {
    return OsResult(value: 0, err: .Unsupported, os: 0)
}

/// WinDropRemoteHandle does nothing on Nutshell.
export WinDropRemoteHandle(proc: uint, remote: uint) {
}

/// WinStageHandle returns Unsupported on Nutshell.
export WinStageHandle(handle: uint): OsResult {
    return OsResult(value: 0, err: .Unsupported, os: 0)
}

/// WinPipeSecurity returns Unsupported on Nutshell.
export WinPipeSecurity(sddl: str): OsResult {
    return OsResult(value: 0, err: .Unsupported, os: 0)
}

/// WinFreeSecurity does nothing on Nutshell.
export WinFreeSecurity(sd: uint) {
}

/// WinPipeCreate returns Unsupported on Nutshell.
export WinPipeCreate(name: str, first: bool, sd: uint): OsResult {
    return OsResult(value: 0, err: .Unsupported, os: 0)
}
