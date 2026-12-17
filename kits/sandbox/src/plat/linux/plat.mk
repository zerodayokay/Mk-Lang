// Why: execute Linux seccomp-bpf and Landlock syscalls directly across both
// x86_64 and aarch64 architectures without external C headers or std.linux
// x86_64-only restrictions, while matching sandbox.plat's cross-OS signatures.
//
// What: Linux syscall implementations for seccomp, Landlock, getpid and
// reading /proc/self/stat, plus Windows stubs.
//
// How: target-folded inline asm (`syscall` on x86_64, `svc #0` on aarch64) with
// packed kernel attribute serialization inside scoped unsafe blocks.

import std.raw

WriteU16LE(dst: mut []u8, off: int, v: u16) {
    dst[off] = Trunc[u8](v & 0xFF)
    dst[off + 1] = Trunc[u8]((v >> 8) & 0xFF)
}

WriteU32LE(dst: mut []u8, off: int, v: u32) {
    dst[off] = Trunc[u8](v & 0xFF)
    dst[off + 1] = Trunc[u8]((v >> 8) & 0xFF)
    dst[off + 2] = Trunc[u8]((v >> 16) & 0xFF)
    dst[off + 3] = Trunc[u8]((v >> 24) & 0xFF)
}

WriteU64LE(dst: mut []u8, off: int, v: u64) {
    for i in 0..8 {
        dst[off + i] = Trunc[u8]((v >> Trunc[u64](i * 8)) & 0xFF)
    }
}

Syscall6(nr: i64, a0: i64, a1: i64, a2: i64, a3: i64, a4: i64, a5: i64): i64 {
    if Target.arch == Arch.Arm64 {
        var r := a0
        unsafe "Linux AArch64 svc #0 syscall ABI passes nr in x8 and args in x0..x5" {
            asm("svc #0",
                in("x8") nr,
                inout("x0") r,
                in("x1") a1,
                in("x2") a2,
                in("x3") a3,
                in("x4") a4,
                in("x5") a5,
                options(nostack),
            )
        }
        return r
    }
    var r := nr
    unsafe "Linux x86_64 syscall ABI passes nr in rax and args in rdi..r9, clobbering rcx/r11" {
        asm("syscall",
            inout("rax") r,
            in("rdi") a0,
            in("rsi") a1,
            in("rdx") a2,
            in("r10") a3,
            in("r8") a4,
            in("r9") a5,
            out("rcx") _,
            out("r11") _,
            options(nostack),
        )
    }
    return r
}

NrClose(): i64 {
    return if Target.arch == Arch.Arm64 { 57 } else { 3 }
}

NrOpenAt(): i64 {
    return if Target.arch == Arch.Arm64 { 56 } else { 257 }
}

NrRead(): i64 {
    return if Target.arch == Arch.Arm64 { 63 } else { 0 }
}

NrPrctl(): i64 {
    return if Target.arch == Arch.Arm64 { 167 } else { 157 }
}

NrSeccomp(): i64 {
    return if Target.arch == Arch.Arm64 { 277 } else { 317 }
}

NrGetpid(): i64 {
    return if Target.arch == Arch.Arm64 { 172 } else { 39 }
}

/// LinuxGetpid returns getpid(): the calling process's id (its thread group id).
export LinuxGetpid(): i64 {
    return Syscall6(NrGetpid(), 0, 0, 0, 0, 0, 0)
}

/// LinuxSetNoNewPrivs calls prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0).
export LinuxSetNoNewPrivs(): i64 {
    return Syscall6(NrPrctl(), 38, 1, 0, 0, 0, 0)
}

/// LinuxInstallSeccomp invokes seccomp(SECCOMP_SET_MODE_FILTER, flags, &sock_fprog).
/// With SECCOMP_FILTER_FLAG_TSYNC a positive result is the id of a thread that
/// could not take the filter.
export LinuxInstallSeccomp(prog_bytes: []u8, flags: u32): i64 {
    if prog_bytes.Len() == 0 || (prog_bytes.Len() & 7) != 0 {
        return -22 // -EINVAL
    }
    count := prog_bytes.Len() / 8
    if count > 4096 {
        return -22
    }
    var fprog: [16]u8 = [0; 16]
    WriteU16LE(mut fprog, 0, Trunc[u16](count))
    unsafe "prog_bytes remains live across the synchronous seccomp syscall" {
        WriteU64LE(mut fprog, 8, Trunc[u64](raw.Addr(raw.Data(prog_bytes))))
        return Syscall6(NrSeccomp(), 1, i64(flags), Cast[i64](raw.Addr(raw.Data(&fprog))), 0, 0, 0)
    }
}

/// LinuxLandlockAbiVersion queries the running kernel's supported Landlock ABI.
export LinuxLandlockAbiVersion(): i64 {
    return Syscall6(444, 0, 0, 1, 0, 0, 0)
}

/// LinuxLandlockCreateRuleset calls landlock_create_ruleset(attr, len, 0).
export LinuxLandlockCreateRuleset(attr_bytes: []u8): i64 {
    if attr_bytes.Len() < 8 {
        return -22
    }
    unsafe "attr_bytes remains valid for the synchronous landlock_create_ruleset syscall" {
        return Syscall6(
            444,
            Cast[i64](raw.Addr(raw.Data(attr_bytes))),
            Cast[i64](attr_bytes.Len()),
            0,
            0,
            0,
            0,
        )
    }
}

/// LinuxLandlockAddPathRule opens path with O_PATH|O_CLOEXEC and attaches a PATH_BENEATH rule.
export LinuxLandlockAddPathRule(a: &Arena, ruleset_fd: i32, path: str, access_fs: u64): i64 {
    pb := path.AsBytes()
    cpath := a.Slice[u8](pb.Len() + 1) else return -12
    (mut cpath[0..pb.Len()]).CopyFrom(pb)
    cpath[pb.Len()] = 0

    // AT_FDCWD (-100), O_PATH | O_CLOEXEC (0x00280000 on both x86_64 and aarch64).
    var fd: i64 = -1
    unsafe "cpath is a NUL-terminated buffer live across openat" {
        fd = Syscall6(
            NrOpenAt(),
            -100,
            Cast[i64](raw.Addr(raw.Data(cpath[..]))),
            0x00280000,
            0,
            0,
            0,
        )
    }
    if fd < 0 {
        return fd
    }
    defer { _ = Syscall6(NrClose(), fd, 0, 0, 0, 0, 0) }

    var attr: [12]u8 = [0; 12]
    WriteU64LE(mut attr, 0, access_fs)
    WriteU32LE(mut attr, 8, Trunc[u32](fd))
    unsafe "attr holds packed landlock_path_beneath_attr live across landlock_add_rule" {
        return Syscall6(445, i64(ruleset_fd), 1, Cast[i64](raw.Addr(raw.Data(&attr))), 0, 0, 0)
    }
}

/// LinuxLandlockAddNetRule attaches a LANDLOCK_RULE_NET_PORT rule for port.
export LinuxLandlockAddNetRule(ruleset_fd: i32, access_net: u64, port: u64): i64 {
    var attr: [16]u8 = [0; 16]
    WriteU64LE(mut attr, 0, access_net)
    WriteU64LE(mut attr, 8, port)
    unsafe "attr holds landlock_net_port_attr live across landlock_add_rule" {
        return Syscall6(445, i64(ruleset_fd), 2, Cast[i64](raw.Addr(raw.Data(&attr))), 0, 0, 0)
    }
}

/// LinuxLandlockRestrictSelf enforces ruleset_fd on the calling thread.
export LinuxLandlockRestrictSelf(ruleset_fd: i32): i64 {
    return Syscall6(446, i64(ruleset_fd), 0, 0, 0, 0, 0)
}

/// LinuxReadProcSelfStat reads /proc/self/stat into buf and returns the byte
/// count, or a negated errno.
export LinuxReadProcSelfStat(buf: mut []u8): i64 {
    path := "/proc/self/stat\u{0}"
    var fd: i64 = -1
    unsafe "path is a NUL-terminated static string" {
        // AT_FDCWD (-100), O_RDONLY | O_CLOEXEC (0x80000 on both x86_64 and aarch64).
        fd = Syscall6(NrOpenAt(), -100, Cast[i64](raw.Addr(raw.StrData(path))), 0x80000, 0, 0, 0)
    }
    if fd < 0 {
        return fd
    }
    defer { _ = Syscall6(NrClose(), fd, 0, 0, 0, 0, 0) }
    var got := 0
    for got < buf.Len() {
        var n: i64 = 0
        unsafe "buf[got..] is writable for the synchronous read" {
            n = Syscall6(
                NrRead(),
                fd,
                Cast[i64](raw.Addr(raw.DataMut(mut buf[got..]))),
                Cast[i64](buf.Len() - got),
                0,
                0,
                0,
            )
        }
        if n == -4 {
            continue // EINTR
        }
        if n < 0 {
            return n
        }
        if n == 0 {
            break
        }
        got += Cast[int](n)
    }
    return Cast[i64](got)
}

/// LinuxCloseFd closes a Linux file descriptor.
export LinuxCloseFd(fd: i32): i64 {
    return Syscall6(NrClose(), i64(fd), 0, 0, 0, 0, 0)
}

export WinCreateJob(
    a: &Arena,
    io: Io,
    ext_info: []u8,
    ui_flags: u32,
    cpu_rate_pct: u32,
    name: str,
): (ok: bool, err: i64, handle: uint) {
    _ = a
    _ = io
    _ = ext_info
    _ = ui_flags
    _ = cpu_rate_pct
    _ = name
    return (ok: false, err: 1, handle: 0)
}

export WinAssignJob(io: Io, job: uint, proc_handle: uint): i64 {
    _ = io
    _ = job
    _ = proc_handle
    return 1
}

export WinQueryJob(a: &Arena, io: Io, job: uint): (ok: bool, err: i64, out_ext_info: []u8) from a {
    _ = a
    _ = io
    _ = job
    return (ok: false, err: 1, out_ext_info: "".AsBytes())
}

export WinTerminateJob(io: Io, job: uint, exit_code: u32): i64 {
    _ = io
    _ = job
    _ = exit_code
    return 1
}

export WinCloseHandle(io: Io, handle: uint): bool {
    _ = io
    _ = handle
    return false
}

export WinCurrentProcess(io: Io): uint {
    _ = io
    return 0
}

export WinCreateRestrictedToken(
    io: Io,
    flags: u32,
    integrity_rid: u32,
    add_restricted_sid: bool,
): (ok: bool, err: i64, token: uint, is_restricted: bool, actual_rid: u32) {
    _ = io
    _ = flags
    _ = integrity_rid
    _ = add_restricted_sid
    return (ok: false, err: 1, token: 0, is_restricted: false, actual_rid: 0)
}

export WinSetMitigationPolicy(io: Io, policy: i32, flags: u64, sz: int): (ok: bool, err: i64) {
    _ = io
    _ = policy
    _ = flags
    _ = sz
    return (ok: false, err: 1)
}

export WinGetMitigationPolicy(io: Io, policy: i32, sz: int): (ok: bool, err: i64, flags: u64) {
    _ = io
    _ = policy
    _ = sz
    return (ok: false, err: 1, flags: 0)
}

export MacosSandboxInit(a: &Arena, io: Io, sbpl: str): (code: i64, detail: str) from a {
    _ = a
    _ = io
    _ = sbpl
    return (code: -1, detail: "unsupported")
}
