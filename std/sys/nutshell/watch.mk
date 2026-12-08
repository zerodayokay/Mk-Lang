// Why: std.sys for os "nutshell" must export the same surface as
// std/sys/linux so std checks and builds for the target.
//
// What: WatchOpen, WatchTryNext, WatchWaitSync and WatchClose.
//
// How: each returns Unsupported via NotHere (or no-op for WatchClose).

import std.core

/// WatchOpen has std/sys/linux's contract; this placeholder answers
/// Unsupported. O(1); allocates nothing.
export WatchOpen(p: []u8, recursive: bool): OsResult {
    _ = p
    _ = recursive
    return NotHere()
}

/// WatchTryNext has std/sys/linux's contract; this placeholder answers
/// Unsupported. O(1); allocates nothing.
export WatchTryNext(state: uint, out: mut []u8, w: mut core.IoWords): OsResult {
    _ = state
    _ = out
    _ = w
    return NotHere()
}

/// WatchWaitSync has std/sys/linux's contract; this placeholder answers
/// Unsupported. O(1); allocates nothing.
export WatchWaitSync(state: uint): OsResult {
    _ = state
    return NotHere()
}

/// WatchClose has std/sys/linux's contract; this placeholder is a no-op.
/// O(1); allocates nothing.
export WatchClose(state: uint) {
    _ = state
}
