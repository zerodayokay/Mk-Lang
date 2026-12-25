// Why: std.sys for os "nutshell" is a placeholder that must export exactly
// what std/sys/linux exports, so std checks and builds for the target until
// the Nutshell backend replaces this directory.
//
// What: SyncDir.
//
// How: it answers Unsupported.

/// SyncDir has std/sys/linux's contract; this placeholder answers
/// Unsupported. O(1); allocates nothing.
export SyncDir(p: []u8): OsResult {
    return NotHere()
}
