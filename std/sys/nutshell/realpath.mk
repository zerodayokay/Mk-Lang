// Why: std.sys for os "nutshell" must export the same surface as
// std/sys/linux so std checks and builds for the target.
//
// What: RealPath.
//
// How: answers Unsupported via NotHere.

/// RealPath has std/sys/linux's contract; this placeholder answers
/// Unsupported. O(1); allocates nothing.
export RealPath(p: []u8, out: mut []u8): OsResult {
    _ = p
    _ = out
    return NotHere()
}
