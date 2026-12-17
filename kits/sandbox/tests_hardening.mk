// Why: a seccomp filter must hold for x32 system call numbers on x86_64, the
// compute preset must let the Mk runtime itself keep running, and a Windows
// handle owned by a WinJob or WinRestrictedToken must be closed exactly once;
// Landlock must count the process's threads before it restricts one.
//
// What: tests of the x32 guard, the runtime base allowlist (tgkill to the
// process's own threads only, clone3 ENOSYS, no other signal call), rules on
// the process's own id (AddSelfArgRule, Build, BuildFor), handle ownership,
// the Win32 error codes the plat layer reports, and ParseStatThreads.
//
// How: runs compiled programs through EvalSeccompBpf (tests_sandbox.mk) for
// both architectures, and live Job Object and token calls on Windows.

import plat

// X32Bit is the x86_64 kernel's __X32_SYSCALL_BIT.
const X32Bit: u32 = 0x40000000

NoArgs(): [6]u64 {
    var z: [6]u64 = [0; 6]
    return z
}

test "x86_64 filters kill x32 system call numbers before any rule" (sys: &System) {
    a := sys.arena
    args := NoArgs()
    // A deny list over an allowing default: x32 numbers must not slip past it.
    var deny := NewSeccompFilter(a, AuditArchX8664, SeccompRetAllow)
    deny.Kill(59).Must()         // execve
    deny.DenyErrno(41, 1).Must() // socket
    deny.AddArgRule(1, 0, ArgCmpOp.Eq, 2, 0, SeccompRetTrap).Must()
    deny_insns := deny.Build(a).Must()
    // An allowlist over a denying default.
    var allow := NewSeccompFilter(a, AuditArchX8664, RetErrno(1))
    allow.Allow(0).Must()
    allow.Allow(1).Must()
    allow_insns := allow.Build(a).Must()
    // No rules at all.
    empty := NewSeccompFilter(a, AuditArchX8664, SeccompRetAllow)
    empty_insns := empty.Build(a).Must()

    x32_nrs: [6]u32 = [
        X32Bit | 59,
        X32Bit | 41,
        X32Bit | 0,
        X32Bit | 1,
        X32Bit | 0x3FFFFFFF,
        0xFFFFFFFF,
    ]
    for nr in x32_nrs {
        Assert(EvalSeccompBpf(deny_insns, AuditArchX8664, nr, args) == SeccompRetKillProcess)
        Assert(EvalSeccompBpf(allow_insns, AuditArchX8664, nr, args) == SeccompRetKillProcess)
        Assert(EvalSeccompBpf(empty_insns, AuditArchX8664, nr, args) == SeccompRetKillProcess)
    }
    // Native numbers keep their rules.
    Assert(EvalSeccompBpf(deny_insns, AuditArchX8664, 59, args) == SeccompRetKillProcess)
    Assert(EvalSeccompBpf(deny_insns, AuditArchX8664, 41, args) == RetErrno(1))
    Assert(EvalSeccompBpf(deny_insns, AuditArchX8664, 60, args) == SeccompRetAllow)
    Assert(EvalSeccompBpf(deny_insns, AuditArchX8664, X32Bit - 1, args) == SeccompRetAllow)
    var two := NoArgs()
    two[0] = 2
    Assert(EvalSeccompBpf(deny_insns, AuditArchX8664, 1, two) == SeccompRetTrap)
    Assert(EvalSeccompBpf(allow_insns, AuditArchX8664, 0, args) == SeccompRetAllow)
    Assert(EvalSeccompBpf(allow_insns, AuditArchX8664, 2, args) == RetErrno(1))
    Assert(EvalSeccompBpf(empty_insns, AuditArchX8664, 2, args) == SeccompRetAllow)

    // The guard is the program's fourth to sixth instruction, in kernel bytes.
    bytes := SerializeBpf(a, deny_insns).Must()
    want: [24]u8 = [
        0x20, 0x00, 0, 0, 0x00, 0x00, 0x00, 0x00, // ld [nr]
        0x35, 0x00, 0, 1, 0x00, 0x00, 0x00, 0x40, // jge #0x40000000, 0, 1
        0x06, 0x00, 0, 0, 0x00, 0x00, 0x00, 0x80, // ret KILL_PROCESS
    ]
    for i in 0..24 {
        Assert(bytes[24 + i] == want[i])
    }
}

test "aarch64 filters carry no x32 guard" (sys: &System) {
    a := sys.arena
    args := NoArgs()
    var f := NewSeccompFilter(a, AuditArchAarch64, SeccompRetAllow)
    f.Kill(221).Must() // execve
    insns := f.Build(a).Must()
    // arch check (3), ld nr, jeq, ret, default ret.
    Assert(insns.Len() == 7)
    Assert(EvalSeccompBpf(insns, AuditArchAarch64, 221, args) == SeccompRetKillProcess)
    Assert(EvalSeccompBpf(insns, AuditArchAarch64, X32Bit | 63, args) == SeccompRetAllow)
    Assert(EvalSeccompBpf(insns, AuditArchX8664, 63, args) == SeccompRetKillProcess)
}

// HostNr picks the x86_64 or the aarch64 number of a system call.
HostNr(x64: u32, a64: u32): u32 {
    return ArchNr(HostAuditArch(), x64, a64)
}

ArchNr(arch: u32, x64: u32, a64: u32): u32 {
    return if arch == AuditArchAarch64 { a64 } else { x64 }
}

test "the compute preset allows what the Mk runtime calls and nothing that escapes" (sys: &System) {
    a := sys.arena
    f := MinimalComputeSeccomp(a, 1).Must()
    insns := f.Build(a).Must()
    CheckRuntimeBase(insns, HostAuditArch(), RetErrno(1), 0)
    pid_insns := f.BuildFor(a, 4242).Must()
    CheckRuntimeBase(pid_insns, HostAuditArch(), RetErrno(1), 4242)
}

test "the runtime base is exact on x86_64 and aarch64 under any default" (sys: &System) {
    a := sys.arena
    archs: [2]u32 = [AuditArchX8664, AuditArchAarch64]
    for arch in archs {
        defaults: [3]u32 = [RetErrno(38), SeccompRetKillProcess, SeccompRetTrap]
        for d in defaults {
            var f := NewSeccompFilter(a, arch, d)
            f.AllowRuntimeBase().Must()
            insns := f.Build(a).Must()
            CheckRuntimeBase(insns, arch, d, 0)
            pid_insns := f.BuildFor(a, 77).Must()
            CheckRuntimeBase(pid_insns, arch, d, 77)
            // A rule added after the base still applies.
            var g := NewSeccompFilter(a, arch, d)
            g.AllowRuntimeBase().Must()
            g.Allow(ArchNr(arch, 59, 221)).Must()
            g_insns := g.Build(a).Must()
            Assert(EvalSeccompBpf(
                g_insns,
                arch,
                ArchNr(arch, 59, 221),
                NoArgs(),
            ) == SeccompRetAllow)
            Assert(EvalSeccompBpf(g_insns, arch, ArchNr(arch, 257, 56), NoArgs()) == d)
        }
    }
    // The other architecture's numbers are killed by the arch check.
    var x := NewSeccompFilter(a, AuditArchX8664, RetErrno(1))
    x.AllowRuntimeBase().Must()
    x_insns := x.Build(a).Must()
    Assert(EvalSeccompBpf(x_insns, AuditArchAarch64, 63, NoArgs()) == SeccompRetKillProcess)
    // An architecture the kit does not know is refused.
    var bad := NewSeccompFilter(a, 0xC00000F3, RetErrno(1))
    var refused := false
    _ = bad.AllowRuntimeBase() else err {
        refused = IsInvalidRuleErr(err)
    }
    Assert(refused)
}

// CheckRuntimeBase checks a program built from AllowRuntimeBase on arch whose
// default action is deny, for the process pid (0: for none).
CheckRuntimeBase(insns: []SockFilter, arch: u32, deny: u32, pid: u32) {
    args := NoArgs()
    // The runtime's own calls: memory, threads, scheduling, time, signals, the epoll poller.
    allowed: [29]u32 = [
        ArchNr(arch, 0, 63),    // read
        ArchNr(arch, 1, 64),    // write
        ArchNr(arch, 3, 57),    // close
        ArchNr(arch, 9, 222),   // mmap
        ArchNr(arch, 10, 226),  // mprotect
        ArchNr(arch, 11, 215),  // munmap
        ArchNr(arch, 12, 214),  // brk
        ArchNr(arch, 28, 233),  // madvise
        ArchNr(arch, 13, 134),  // rt_sigaction
        ArchNr(arch, 14, 135),  // rt_sigprocmask
        ArchNr(arch, 15, 139),  // rt_sigreturn
        ArchNr(arch, 131, 132), // sigaltstack
        ArchNr(arch, 24, 124),  // sched_yield
        ArchNr(arch, 204, 123), // sched_getaffinity
        ArchNr(arch, 35, 101),  // nanosleep
        ArchNr(arch, 230, 115), // clock_nanosleep
        ArchNr(arch, 228, 113), // clock_gettime
        ArchNr(arch, 39, 172),  // getpid
        ArchNr(arch, 186, 178), // gettid
        ArchNr(arch, 202, 98),  // futex
        ArchNr(arch, 60, 93),   // exit
        ArchNr(arch, 231, 94),  // exit_group
        ArchNr(arch, 219, 128), // restart_syscall
        ArchNr(arch, 233, 21),  // epoll_ctl
        ArchNr(arch, 281, 22),  // epoll_pwait
        441,                    // epoll_pwait2
        ArchNr(arch, 271, 73),  // ppoll
        ArchNr(arch, 318, 278), // getrandom
        ArchNr(arch, 290, 19),  // eventfd2
    ]
    for nr in allowed {
        Assert(EvalSeccompBpf(insns, arch, nr, args) == SeccompRetAllow)
    }
    // A new thread (CLONE_THREAD, the runtime's carrier flags) is allowed; a new process is not.
    clone := ArchNr(arch, 56, 220)
    var thread_args := NoArgs()
    thread_args[0] = 0x100 | 0x200 | 0x400 | 0x800 | 0x10000 | 0x40000 | 0x100000 | 0x200000
    Assert(EvalSeccompBpf(insns, arch, clone, thread_args) == SeccompRetAllow)
    var fork_args := NoArgs()
    fork_args[0] = 17 // SIGCHLD
    Assert(EvalSeccompBpf(insns, arch, clone, fork_args) == deny)
    var vfork_args := NoArgs()
    vfork_args[0] = 0x100 | 0x4000 | 0x1000 | 17 // CLONE_VM | CLONE_VFORK | CLONE_PIDFD | SIGCHLD
    Assert(EvalSeccompBpf(insns, arch, clone, vfork_args) == deny)

    // tgkill reaches this process's threads only, and none without a process.
    tgkill := ArchNr(arch, 234, 131)
    own: u64 = u64(pid)
    own_result := if pid == 0 { deny } else { SeccompRetAllow }
    Assert(EvalSeccompBpf(insns, arch, tgkill, SignalArgs(own, own + 1, 23)) == own_result)
    Assert(EvalSeccompBpf(insns, arch, tgkill, SignalArgs(own + 1, own + 1, 23)) == deny)
    Assert(EvalSeccompBpf(
        insns,
        arch,
        tgkill,
        SignalArgs(1, 1, 9),
    ) == if pid == 1 { own_result } else { deny })
    Assert(EvalSeccompBpf(insns, arch, Clone3Nr, args) == RetErrno(38))

    denied: [11]u32 = [
        ArchNr(arch, 59, 221),  // execve
        ArchNr(arch, 257, 56),  // openat
        437,                    // openat2
        ArchNr(arch, 41, 198),  // socket
        ArchNr(arch, 42, 203),  // connect
        ArchNr(arch, 101, 117), // ptrace
        425,                    // io_uring_setup
        426,                    // io_uring_enter
        427,                    // io_uring_register
        ArchNr(arch, 62, 129),  // kill
        ArchNr(arch, 157, 167), // prctl
    ]
    for nr in denied {
        Assert(EvalSeccompBpf(insns, arch, nr, args) == deny)
    }
}

// SignalNrs are, for arch, the calls that send a signal to a process or a
// thread named by id: tgkill, tkill, kill, rt_sigqueueinfo,
// rt_tgsigqueueinfo and pidfd_send_signal.
SignalNrs(arch: u32): [6]u32 {
    return [
        ArchNr(arch, 234, 131),
        ArchNr(arch, 200, 130),
        ArchNr(arch, 62, 129),
        ArchNr(arch, 129, 138),
        ArchNr(arch, 297, 240),
        424,
    ]
}

// SignalArgs is a call's arguments (tgid or pid, tid, signal).
SignalArgs(tgid: u64, tid: u64, sig: u64): [6]u64 {
    var v := NoArgs()
    v[0] = tgid
    v[1] = tid
    v[2] = sig
    return v
}

test "the compute preset lets no call signal another process" (sys: &System) {
    a := sys.arena
    f := MinimalComputeSeccomp(a, 1).Must()
    insns := f.Build(a).Must()
    arch := HostAuditArch()
    tgids: [5]u64 = [1, 2, 300, 0x7FFFFFFF, 0xFFFFFFFF_FFFFFFFF]
    sigs: [3]u64 = [0, 9, 23]
    for nr in SignalNrs(arch) {
        for tgid in tgids {
            for sig in sigs {
                Assert(EvalSeccompBpf(insns, arch, nr, SignalArgs(tgid, tgid, sig)) == RetErrno(1))
            }
        }
    }
}

test "the runtime base signals no other process on x86_64 and aarch64 under any default" (sys: &System) {
    a := sys.arena
    archs: [2]u32 = [AuditArchX8664, AuditArchAarch64]
    defaults: [4]u32 = [RetErrno(1), RetErrno(13), SeccompRetKillProcess, SeccompRetTrap]
    for arch in archs {
        for d in defaults {
            var f := NewSeccompFilter(a, arch, d)
            f.AllowRuntimeBase().Must()
            insns := f.Build(a).Must()
            for nr in SignalNrs(arch) {
                Assert(EvalSeccompBpf(insns, arch, nr, SignalArgs(1, 1, 9)) == d)
                Assert(EvalSeccompBpf(insns, arch, nr, SignalArgs(4242, 4243, 23)) == d)
                Assert(EvalSeccompBpf(insns, arch, nr, SignalArgs(0, 0, 0)) == d)
            }
        }
    }
}

test "clone3 fails with ENOSYS under the runtime base so libc falls back to clone" (sys: &System) {
    a := sys.arena
    // glibc's thread creation retries with clone only when clone3 fails with ENOSYS.
    archs: [2]u32 = [AuditArchX8664, AuditArchAarch64]
    defaults: [5]u32 = [
        RetErrno(1),
        RetErrno(95),
        SeccompRetKillProcess,
        SeccompRetTrap,
        SeccompRetAllow,
    ]
    var size_args := NoArgs()
    size_args[1] = 88 // sizeof(struct clone_args)
    for arch in archs {
        for d in defaults {
            var f := NewSeccompFilter(a, arch, d)
            f.AllowRuntimeBase().Must()
            insns := f.Build(a).Must()
            Assert(EvalSeccompBpf(insns, arch, Clone3Nr, NoArgs()) == RetErrno(38))
            Assert(EvalSeccompBpf(insns, arch, Clone3Nr, size_args) == RetErrno(38))
        }
    }
    preset := MinimalComputeSeccomp(a, 1).Must()
    p_insns := preset.Build(a).Must()
    Assert(EvalSeccompBpf(p_insns, HostAuditArch(), Clone3Nr, size_args) == RetErrno(38))
}

test "the runtime base lets tgkill name only the process it is built for" (sys: &System) {
    a := sys.arena
    archs: [2]u32 = [AuditArchX8664, AuditArchAarch64]
    defaults: [3]u32 = [RetErrno(1), SeccompRetKillProcess, SeccompRetTrap]
    pids: [4]u32 = [1, 2, 4242, 0x7FFFFFFF]
    tids_off: [3]u64 = [0, 1, 1000]
    sigs: [4]u64 = [0, 6, 9, 23]
    for arch in archs {
        tgkill := ArchNr(arch, 234, 131)
        for d in defaults {
            var f := NewSeccompFilter(a, arch, d)
            f.AllowRuntimeBase().Must()
            for pid in pids {
                insns := f.BuildFor(a, pid).Must()
                own: u64 = u64(pid)
                // Any of its own threads, any signal.
                for off in tids_off {
                    for sig in sigs {
                        Assert(EvalSeccompBpf(
                            insns,
                            arch,
                            tgkill,
                            SignalArgs(own, own + off, sig),
                        ) == SeccompRetAllow)
                    }
                }
                // Another process, no process, or its own id with high bits set.
                others: [6]u64 = [
                    own + 1,
                    own - 1,
                    0,
                    0x1_0000_0000 | own,
                    0xFFFFFFFF_00000000 | own,
                    0xFFFFFFFF_FFFFFFFF,
                ]
                for o in others {
                    Assert(EvalSeccompBpf(insns, arch, tgkill, SignalArgs(o, own, 9)) == d)
                }
                // Its own id opens no other signal call.
                for nr in SignalNrs(arch) {
                    if nr != tgkill {
                        Assert(EvalSeccompBpf(insns, arch, nr, SignalArgs(own, own, 9)) == d)
                    }
                }
                // The rule compares the low word of args[0] with pid.
                var lo_cmp := false
                for i in 1..insns.Len() {
                    ins := insns[i]
                    if ins.code == (BpfJmp | BpfJeq | BpfK) && ins.k == pid && insns[i - 1].k == SeccompDataArgsOff {
                        lo_cmp = true
                    }
                }
                Assert(lo_cmp)
            }
        }
    }
}

test "Build is BuildFor no process: deterministic, and self rules match no call" (sys: &System) {
    a := sys.arena
    archs: [2]u32 = [AuditArchX8664, AuditArchAarch64]
    for arch in archs {
        var f := NewSeccompFilter(a, arch, RetErrno(1))
        f.AllowRuntimeBase().Must()
        b1 := SerializeBpf(a, f.Build(a).Must()).Must()
        b2 := SerializeBpf(a, f.Build(a).Must()).Must()
        b0 := SerializeBpf(a, f.BuildFor(a, 0).Must()).Must()
        bp := SerializeBpf(a, f.BuildFor(a, 4242).Must()).Must()
        Assert(b1.Len() == b2.Len() && b1.Len() == b0.Len())
        for i in 0..b1.Len() {
            Assert(b1[i] == b2[i] && b1[i] == b0[i])
        }
        Assert(bp.Len() > b1.Len())
    }
}

test "AddSelfArgRule binds the process id wherever it stands among the rules" (sys: &System) {
    a := sys.arena
    archs: [2]u32 = [AuditArchX8664, AuditArchAarch64]
    for arch in archs {
        kill := ArchNr(arch, 62, 129)
        write := ArchNr(arch, 1, 64)
        read := ArchNr(arch, 0, 63)
        // A self rule first, then a plain and an argument rule.
        var f := NewSeccompFilter(a, arch, RetErrno(13))
        f.AddSelfArgRule(kill, 0, SeccompRetAllow).Must()
        f.Allow(write).Must()
        f.AddArgRule(read, 0, ArgCmpOp.Eq, 5, 0, SeccompRetAllow).Must()
        var fd5 := NoArgs()
        fd5[0] = 5
        pids: [2]u32 = [0, 900]
        for pid in pids {
            insns := f.BuildFor(a, pid).Must()
            want_own := if pid == 0 { RetErrno(13) } else { SeccompRetAllow }
            Assert(EvalSeccompBpf(insns, arch, kill, SignalArgs(900, 9, 0)) == want_own)
            Assert(EvalSeccompBpf(insns, arch, kill, SignalArgs(901, 9, 0)) == RetErrno(13))
            Assert(EvalSeccompBpf(insns, arch, write, NoArgs()) == SeccompRetAllow)
            Assert(EvalSeccompBpf(insns, arch, read, fd5) == SeccompRetAllow)
            Assert(EvalSeccompBpf(insns, arch, read, NoArgs()) == RetErrno(13))
            Assert(EvalSeccompBpf(insns, arch, ArchNr(arch, 59, 221), NoArgs()) == RetErrno(13))
        }
        // A self rule last, after the runtime base, on another argument.
        var g := NewSeccompFilter(a, arch, SeccompRetKillProcess)
        g.AllowRuntimeBase().Must()
        g.AddSelfArgRule(kill, 1, SeccompRetTrap).Must()
        g_insns := g.BuildFor(a, 31).Must()
        var second := NoArgs()
        second[1] = 31
        Assert(EvalSeccompBpf(g_insns, arch, kill, second) == SeccompRetTrap)
        Assert(EvalSeccompBpf(g_insns, arch, kill, SignalArgs(31, 0, 0)) == SeccompRetKillProcess)
        Assert(EvalSeccompBpf(g_insns, arch, write, NoArgs()) == SeccompRetAllow)
        // A later rule does not change a call the base names.
        g.DenyErrno(Clone3Nr, 1).Must()
        g2 := g.BuildFor(a, 31).Must()
        Assert(EvalSeccompBpf(g2, arch, Clone3Nr, NoArgs()) == RetErrno(38))
    }
    var bad := NewSeccompFilter(a, AuditArchX8664, RetErrno(1))
    var refused_lo := false
    _ = bad.AddSelfArgRule(62, -1, SeccompRetAllow) else err {
        refused_lo = IsInvalidRuleErr(err)
    }
    var refused_hi := false
    _ = bad.AddSelfArgRule(62, 6, SeccompRetAllow) else err {
        refused_hi = IsInvalidRuleErr(err)
    }
    Assert(refused_lo && refused_hi)
}

test "InstallSeccomp is Linux only, and getpid reports no process elsewhere" (sys: &System) {
    a := sys.arena
    if Target.os == Os.Linux {
        Assert(plat.LinuxGetpid() > 0)
        return
    }
    Assert(plat.LinuxGetpid() < 0)
    f := MinimalComputeSeccomp(a, 1).Must()
    var unsup := false
    _ = InstallSeccomp(a, &f) else err {
        unsup = IsUnsupportedTargetErr(err)
    }
    Assert(unsup)
}

IsOsFailedCode(err: Error, want: i64): bool {
    match err {
        OsFailed(code: c, ..) { return c == want }
        _ { return false }
    }
}

test "a Job Object handle closed once leaves the handle that reuses its slot alone" (sys: &System) {
    a := sys.arena
    io := sys.io
    if Target.os != Os.Windows {
        return
    }
    lim := DefaultWorkerJobLimits()
    j1 := CreateJob(a, io, "", lim).Must()
    Assert(j1.Close(io)) // consumes j1: a second Close is E0401, a missing one E0402
    j2 := CreateJob(a, io, "", lim).Must()
    q := j2.QueryLimits(a, io).Must()
    Assert(q.active_process_limit == 1 && q.kill_on_job_close)
    Assert(j2.Close(io))
}

test "a restricted token closed once leaves the handle that reuses its slot alone" (sys: &System) {
    a := sys.arena
    io := sys.io
    if Target.os != Os.Windows {
        return
    }
    t1 := CreateRestrictedToken(io, TokenDisableMaxPrivilege | TokenLua, IntegrityLow, false).Must()
    Assert(t1.integrity_rid == IntegrityLow && !t1.is_restricted)
    Assert(t1.Close(io))
    lim := DefaultWorkerJobLimits()
    j := CreateJob(a, io, "", lim).Must()
    _ = j.QueryLimits(a, io).Must()
    t2 := CreateRestrictedToken(
        io,
        TokenDisableMaxPrivilege | TokenLua,
        IntegrityUntrusted,
        true,
    ).Must()
    Assert(t2.is_restricted && t2.integrity_rid == IntegrityUntrusted)
    _ = j.QueryLimits(a, io).Must()
    Assert(t2.Close(io))
    Assert(j.Close(io))
}

test "Close of a handle-less WinJob or WinRestrictedToken consumes it and reports false" (sys: &System) {
    io := sys.io
    Assert(!WinJob(handle: 0).Close(io))
    Assert(!WinRestrictedToken(
        handle: 0,
        is_restricted: true,
        integrity_rid: IntegrityLow,
    ).Close(io))
}
test "Win32 failures report the failing call's own error code" (sys: &System) {
    a := sys.arena
    io := sys.io
    if Target.os != Os.Windows {
        return
    }
    // A handle value that names no object: every call fails with ERROR_INVALID_HANDLE (6).
    bogus := WinJob(handle: 0x7FFF_FFF0)
    var assign_code := false
    _ = bogus.AssignCurrentProcess(io) else err {
        assign_code = IsOsFailedCode(err, 6)
    }
    Assert(assign_code)
    var query_code := false
    _ = bogus.QueryLimits(a, io) else err {
        query_code = IsOsFailedCode(err, 6)
    }
    Assert(query_code)
    var term_code := false
    _ = bogus.Terminate(io, 1) else err {
        term_code = IsOsFailedCode(err, 6)
    }
    Assert(term_code)
    Assert(!bogus.Close(io))
    // An unknown mitigation policy is ERROR_INVALID_PARAMETER (87).
    var pol_code := false
    _ = QueryMitigationPolicy(io, 999) else err {
        pol_code = IsOsFailedCode(err, 87)
    }
    Assert(pol_code)
}

test "ParseStatThreads reads field 20 after the last parenthesis" (sys: &System) {
    _ = sys
    Assert(ParseStatThreads("1234 (mk) S 1 1234 1234 0 -1 4194560 100 0 0 0 1 2 0 0 20 0 1 0 5 1000 50 18446744073709551615\n".AsBytes()) == 1)
    Assert(ParseStatThreads("1234 (mk) R 1 1234 1234 0 -1 4194560 100 0 0 0 1 2 0 0 20 0 17 0 5 1000 50".AsBytes()) == 17)
    // A command name with spaces and parentheses does not shift the fields.
    Assert(ParseStatThreads("77 (a) b ) (c) S 1 77 77 0 -1 0 0 0 0 0 0 0 0 0 20 0 3 0 9 1 1\n".AsBytes()) == 3)
    Assert(ParseStatThreads("77 (x) S 1 77 77 0 -1 0 0 0 0 0 0 0 0 0 20 0 256 0".AsBytes()) == 256)
    // Malformed lines.
    Assert(ParseStatThreads("".AsBytes()) == -1)
    Assert(ParseStatThreads("77 no parenthesis S 1 2 3".AsBytes()) == -1)
    Assert(ParseStatThreads("77 (x) S 1 77 77 0 -1 0 0 0 0 0 0 0 0 0 20 0\n".AsBytes()) == -1)
    Assert(ParseStatThreads("77 (x) S 1 77 77 0 -1 0 0 0 0 0 0 0 0 0 20 0 1x 0".AsBytes()) == -1)
    Assert(ParseStatThreads("77 (x) S 1 77 77 0 -1 0 0 0 0 0 0 0 0 0 20 0 -1 0".AsBytes()) == -1)
    Assert(ParseStatThreads("77 (x) S 1 77 77 0 -1 0 0 0 0 0 0 0 0 0 20 0 9999999999 0".AsBytes()) == -1)
}

test "the thread count and Landlock are Linux only" (sys: &System) {
    a := sys.arena
    if Target.os == Os.Linux {
        // The test runner itself runs several carriers.
        Assert(ProcessThreadCount().Must() >= 1)
        return
    }
    var count_unsup := false
    _ = ProcessThreadCount() else err {
        count_unsup = IsUnsupportedTargetErr(err)
    }
    Assert(count_unsup)
    var rs := NewLandlockRuleset(a, LandlockFsReadOnly, 0)
    rs.AllowPath("/", LandlockFsReadOnly).Must()
    var apply_unsup := false
    _ = ApplyLandlock(a, &rs) else err {
        apply_unsup = IsUnsupportedTargetErr(err)
    }
    Assert(apply_unsup)
}
