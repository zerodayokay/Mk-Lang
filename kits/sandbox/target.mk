// Why: callers preparing a policy for another machine need to distinguish
// a portable serializer from the backends built for that target.
// What: Platform, Facility, Current and the availability checks.
// How: match Mk's hosted target pairs. This table performs no system
// calls. A matching backend can still fail at run time.

/// An operating system and CPU to plan for. Construct with os and arch
/// or use Current for the target of this program.
export struct Platform {
    export os: Os
    export arch: Arch
}

/// The operations with a platform backend. Builders remain portable.
/// AppContainer covers the identities, their directories and the supervised
/// runs of confinement.mk, which use Job and Token as well.
export enum Facility {
    Seccomp
    Landlock
    Job
    Token
    Mitigation
    Seatbelt
    AppContainer
}

/// The compiled target. Cross builds keep the target's OS and CPU.
export const Current = Platform(os: Target.os, arch: Target.arch)

/// Whether this Kit provides that backend on the selected target.
/// O(1), no allocation, no probing of kernel versions or permissions.
export Platform.Supports(self, what: Facility): bool {
    if self.arch != Arch.X64 && self.arch != Arch.Arm64 {
        return false
    }
    return match what {
        .Seccomp | .Landlock { self.os == Os.Linux }
        .Job | .Token | .Mitigation | .AppContainer { self.os == Os.Windows && self.arch == Arch.X64 }
        .Seatbelt { self.os == Os.Macos }
    }
}

/// Fail with UnsupportedTarget when the backend is absent. O(1).
export Platform.Require(self, what: Facility): UnsupportedTarget!void {
    if !self.Supports(what) { fail UnsupportedTarget }
}

/// Compile the filter for a known process on this Linux target, without
/// reading a process ID or installing anything. Caller owns the arena.
/// Time and space are linear in rules and emitted instructions. A failed
/// build can leave scratch in a. Discard a subarena to recover it.
export Platform.PreviewSeccomp(
    self, a: &Arena, filter: &SeccompFilter, pid: u32,
): Error![]u8 from a {
    try self.Require(Facility.Seccomp)
    arch := if self.arch == Arch.Arm64 { AuditArchAarch64 } else { AuditArchX8664 }
    if filter.audit_arch != arch {
        fail InvalidRule(reason: "filter architecture differs from the selected CPU")
    }
    if pid == 0 || pid > 0x7fffffff {
        fail InvalidRule(reason: "preview requires a positive process id in range")
    }
    insns := try filter.BuildFor(a, pid)
    return try SerializeBpf(a, insns)
}
