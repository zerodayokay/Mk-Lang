// Why: std.sys must expose identical IPC symbols across all OS layers; on
// Nutshell, the Windows claim-token entries std.net's WinPipe uses to settle
// who closes a staged handle answer Unsupported.
//
// What: WinClaimNew, WinClaim, WinClaimTaken, WinCopyRemoteHandle and
// WinPipePeerGone.
//
// How: returns Unsupported (the reports false).

/// WinClaimNew returns Unsupported outside Windows.
export WinClaimNew(): OsResult {
    return OsResult(value: 0, err: .Unsupported, os: 0)
}

/// WinClaim returns Unsupported outside Windows.
export WinClaim(token: uint): OsResult {
    return OsResult(value: 0, err: .Unsupported, os: 0)
}

/// WinClaimTaken is false outside Windows.
export WinClaimTaken(token: uint): bool {
    return false
}

/// WinCopyRemoteHandle returns Unsupported outside Windows.
export WinCopyRemoteHandle(proc: uint, remote: uint): OsResult {
    return OsResult(value: 0, err: .Unsupported, os: 0)
}

/// WinPipePeerGone is false outside Windows.
export WinPipePeerGone(pipe: uint, proc: uint): bool {
    return false
}
