// Why: std.x509 reads macOS's Keychain through std.sys, and std.sys
// exports the same names on every target.
//
// What: KeychainRoots, which has no meaning here.
//
// How: it answers Unsupported; std.x509 asks only on macOS.

/// KeychainRoots has std/sys/macos' contract; Nutshell has no Keychain and
/// answers Unsupported. O(1); allocates nothing.
export KeychainRoots(out: mut []u8): OsResult {
    return OsResult(value: 0, err: .Unsupported, os: 0)
}
