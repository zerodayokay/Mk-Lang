// Why: sandbox policy builders and OS enforcement backends need structured error
// reporting for invalid filter rules, unsupported target OSes, and OS failures.
//
// What: Error, UnsupportedTarget, InvalidRule, and OsFailed.
//
// How: package-local error variants combined with core.OutOfMemory.

/// UnsupportedTarget indicates that the requested operation targets another OS.
export error UnsupportedTarget

/// InvalidRule reports an invalid seccomp-bpf, Landlock, or Windows policy rule,
/// or a directory that the Kit refuses to touch.
export error InvalidRule(reason: str)

/// OsFailed reports a non-zero kernel or Win32 error code from operation op.
export error OsFailed(code: i64, op: str)

/// Error covers all failures from sandbox builder validation and OS installation.
export type Error = UnsupportedTarget | InvalidRule | OsFailed | OutOfMemory
