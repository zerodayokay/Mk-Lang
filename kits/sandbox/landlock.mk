// Why: Linux Landlock provides unprivileged filesystem and TCP port restriction
// rulesets; pure-Mk ABI/bitmask builders enable deterministic ruleset construction,
// ABI downgrade clamping, and serialization on all targets before syscall installation.
//
// What: Landlock FS/Net access constants, LandlockRuleset, ClampFsAccessForAbi,
// ClampNetAccessForAbi, SerializeRulesetAttr, ParseStatThreads, ProcessThreadCount,
// and ApplyLandlock.
//
// How: models kernel ABI versions 1..5 bitmasks, serializes exact kernel ruleset
// attributes, and delegates enforcement to sandbox.plat on Linux. landlock_restrict_self
// binds only the calling thread, so ApplyLandlock refuses a process running more than
// one thread (counted from /proc/self/stat).

import plat

// Landlock filesystem access flags (ABI v1..v5).
export const LandlockFsExecute: u64 = 1 << 0
export const LandlockFsWriteFile: u64 = 1 << 1
export const LandlockFsReadFile: u64 = 1 << 2
export const LandlockFsReadDir: u64 = 1 << 3
export const LandlockFsRemoveDir: u64 = 1 << 4
export const LandlockFsRemoveFile: u64 = 1 << 5
export const LandlockFsMakeChar: u64 = 1 << 6
export const LandlockFsMakeDir: u64 = 1 << 7
export const LandlockFsMakeReg: u64 = 1 << 8
export const LandlockFsMakeSock: u64 = 1 << 9
export const LandlockFsMakeFifo: u64 = 1 << 10
export const LandlockFsMakeBlock: u64 = 1 << 11
export const LandlockFsMakeSym: u64 = 1 << 12
export const LandlockFsRefer: u64 = 1 << 13    // ABI v2
export const LandlockFsTruncate: u64 = 1 << 14 // ABI v3
export const LandlockFsIoctlDev: u64 = 1 << 15 // ABI v5

export const LandlockFsReadOnly: u64 = LandlockFsExecute | LandlockFsReadFile | LandlockFsReadDir
export const LandlockFsReadWrite: u64 = LandlockFsReadOnly | LandlockFsWriteFile |
    LandlockFsRemoveDir | LandlockFsRemoveFile | LandlockFsMakeDir | LandlockFsMakeReg |
    LandlockFsMakeSym | LandlockFsTruncate

// Landlock network access flags (ABI v4+).
export const LandlockNetBindTcp: u64 = 1 << 0
export const LandlockNetConnectTcp: u64 = 1 << 1

/// LandlockPathRule grants access_fs beneath host filesystem path.
export struct LandlockPathRule {
    export path: str
    export access_fs: u64
}

/// LandlockNetRule grants TCP access_net on port.
export struct LandlockNetRule {
    export access_net: u64
    export port: u64
}

/// LandlockRuleset builds a filesystem and TCP port Landlock sandbox ruleset.
export view struct LandlockRuleset {
    export handled_fs: u64
    export handled_net: u64
    export path_rules: List[LandlockPathRule]
    export net_rules: List[LandlockNetRule]
}

/// NewLandlockRuleset initializes an empty Landlock ruleset handling handled_fs and handled_net.
export NewLandlockRuleset(a: &Arena, handled_fs: u64, handled_net: u64): LandlockRuleset from a {
    return LandlockRuleset(
        handled_fs,
        handled_net,
        path_rules: List[LandlockPathRule].New(a),
        net_rules: List[LandlockNetRule].New(a),
    )
}

/// AllowPath adds a path-beneath rule to the ruleset.
export LandlockRuleset.AllowPath(mut self, path: str into self, access_fs: u64): Error!void {
    try CheckLandlockPath(path)
    try self.path_rules.Push(LandlockPathRule(path, access_fs))
}

/// AllowNetPort adds a TCP bind/connect port rule to the ruleset.
export LandlockRuleset.AllowNetPort(mut self, port: u64, access_net: u64): Error!void {
    try CheckLandlockPort(port)
    try self.net_rules.Push(LandlockNetRule(access_net, port))
}

/// ClampFsAccessForAbi masks filesystem access bits down to what Landlock abi supports.
export ClampFsAccessForAbi(mask: u64, abi: int): u64 {
    if abi <= 0 {
        return 0
    }
    var sup: u64 = (u64(1) << 13) - 1 // ABI v1: bits 0..12
    if abi >= 2 {
        sup |= LandlockFsRefer
    }
    if abi >= 3 {
        sup |= LandlockFsTruncate
    }
    if abi >= 5 {
        sup |= LandlockFsIoctlDev
    }
    return mask & sup
}

/// ClampNetAccessForAbi masks network access bits down to what Landlock abi supports (ABI v4+).
export ClampNetAccessForAbi(mask: u64, abi: int): u64 {
    if abi < 4 {
        return 0
    }
    return mask & (LandlockNetBindTcp | LandlockNetConnectTcp)
}

/// SerializeRulesetAttr encodes `struct landlock_ruleset_attr` (8 bytes for ABI 1..3,
/// 16 bytes for ABI >= 4 when handled_net != 0).
export SerializeRulesetAttr(
    a: &Arena,
    handled_fs: u64,
    handled_net: u64,
    abi: int,
): Error![]u8 from a {
    eff_fs := ClampFsAccessForAbi(handled_fs, abi)
    eff_net := ClampNetAccessForAbi(handled_net, abi)
    if eff_fs == 0 && eff_net == 0 {
        fail InvalidRule(reason: "landlock ruleset has no supported access flags for ABI")
    }
    sz := if abi >= 4 && eff_net != 0 { 16 } else { 8 }
    buf := try a.Slice[u8](sz)
    WriteU64LE(buf, 0, eff_fs)
    if sz == 16 {
        WriteU64LE(buf, 8, eff_net)
    }
    return buf[..]
}

/// SerializePathBeneathAttr encodes packed 12-byte `struct landlock_path_beneath_attr`.
export SerializePathBeneathAttr(
    a: &Arena,
    parent_fd: i32,
    access_fs: u64,
): OutOfMemory![]u8 from a {
    buf := try a.Slice[u8](12)
    WriteU64LE(buf, 0, access_fs)
    u32_fd := Trunc[u32](parent_fd)
    buf[8] = Trunc[u8](u32_fd & 0xFF)
    buf[9] = Trunc[u8]((u32_fd >> 8) & 0xFF)
    buf[10] = Trunc[u8]((u32_fd >> 16) & 0xFF)
    buf[11] = Trunc[u8]((u32_fd >> 24) & 0xFF)
    return buf[..]
}

/// SerializeNetPortAttr encodes 16-byte `struct landlock_net_port_attr`.
export SerializeNetPortAttr(a: &Arena, port: u64, access_net: u64): OutOfMemory![]u8 from a {
    buf := try a.Slice[u8](16)
    WriteU64LE(buf, 0, access_net)
    WriteU64LE(buf, 8, port)
    return buf[..]
}

/// LandlockAbi returns the running Linux kernel's Landlock ABI version (or UnsupportedTarget).
export LandlockAbi(): Error!int {
    if Target.os != Os.Linux {
        fail UnsupportedTarget
    }
    v := plat.LinuxLandlockAbiVersion()
    if v < 0 {
        fail OsFailed(code: -v, op: "landlock_create_ruleset(VERSION)")
    }
    return Cast[int](v)
}

/// ParseStatThreads returns num_threads, field 20 of a /proc/<pid>/stat line, or -1
/// when stat is not such a line. Fields are counted after the last ')', since the
/// command name in field 2 may hold spaces and parentheses.
export ParseStatThreads(stat: []u8): int {
    var close := -1
    for i, c in stat {
        if c == 0x29 { // ')'
            close = i
        }
    }
    if close < 0 {
        return -1
    }
    // Field 3 (state) is the first field after ") ", so field 20 is the 18th.
    var field := 0
    var i := close + 1
    for i < stat.Len() {
        for i < stat.Len() && stat[i] == 0x20 {
            i += 1
        }
        if i >= stat.Len() || stat[i] == 0x0A {
            return -1
        }
        field += 1
        start := i
        for i < stat.Len() && stat[i] != 0x20 && stat[i] != 0x0A {
            i += 1
        }
        if field == 18 {
            if i - start > 9 {
                return -1
            }
            var n := 0
            for j in start..i {
                d := stat[j]
                if d < 0x30 || d > 0x39 {
                    return -1
                }
                n = n * 10 + Cast[int](d - 0x30)
            }
            return n
        }
    }
    return -1
}

/// ProcessThreadCount returns how many threads the calling process runs on Linux.
export ProcessThreadCount(): Error!int {
    if Target.os != Os.Linux {
        fail UnsupportedTarget
    }
    var buf: [1024]u8 = [0; 1024]
    n := plat.LinuxReadProcSelfStat(mut buf)
    if n < 0 {
        fail OsFailed(code: -n, op: "read /proc/self/stat")
    }
    threads := ParseStatThreads(buf[0..Cast[int](n)])
    if threads < 1 {
        fail OsFailed(code: 0, op: "parse /proc/self/stat num_threads")
    }
    return threads
}

/// ApplyLandlock creates a Landlock ruleset clamped to kernel ABI, attaches rules,
/// enables NO_NEW_PRIVS, and restricts the calling thread on Linux. The kernel binds
/// the ruleset to the calling thread only, and Mk tasks move between carrier
/// threads, so the process must run exactly one thread: start it with MK_CARRIERS=1
/// and MK_IO=epoll (io_uring workers are threads too) and call this before any
/// runtime.Thread, Dedicated, or blocking-pool I/O (including reading sys.Stdin()
/// or files through Io after the scheduler is active, which spawns a helper thread).
/// With more threads ApplyLandlock fails InvalidRule and restricts nothing.
export ApplyLandlock(a: &Arena, ruleset: &LandlockRuleset): Error!void {
    try ApplyProjected(a, ruleset, false)
}

/// As ApplyLandlock, but check the current ABI and reject a policy that
/// would lose any requested rights or skip a rule before creating the
/// ruleset. The same single-thread requirement applies. O(rules + paths).
export ApplyLandlockExact(a: &Arena, ruleset: &LandlockRuleset): Error!void {
    try ApplyProjected(a, ruleset, true)
}

ApplyProjected(a: &Arena, ruleset: &LandlockRuleset, exact: bool): Error!void {
    try Current.Require(Facility.Landlock)
    if try ProcessThreadCount() != 1 {
        fail InvalidRule(reason: "landlock restricts only the calling thread: the process must run one thread")
    }
    abi := try LandlockAbi()
    preview := try Current.PreviewLandlock(ruleset, abi)
    if exact { try preview.RequireExact() }
    eff_fs := preview.handled_fs
    eff_net := preview.handled_net
    attr := try SerializeRulesetAttr(a, eff_fs, eff_net, abi)

    rfd_i64 := plat.LinuxLandlockCreateRuleset(attr)
    if rfd_i64 < 0 {
        fail OsFailed(code: -rfd_i64, op: "landlock_create_ruleset")
    }
    rfd := Trunc[i32](rfd_i64)
    defer { _ = plat.LinuxCloseFd(rfd) }

    for i in 0..ruleset.path_rules.Len() {
        pr := ruleset.path_rules[i]
        acc := pr.access_fs & eff_fs
        if acc == 0 {
            continue
        }
        rc := plat.LinuxLandlockAddPathRule(a, rfd, pr.path, acc)
        if rc < 0 {
            fail OsFailed(code: -rc, op: "landlock_add_rule(PATH_BENEATH)")
        }
    }
    if abi >= 4 && eff_net != 0 {
        for i in 0..ruleset.net_rules.Len() {
            nr := ruleset.net_rules[i]
            acc := nr.access_net & eff_net
            if acc == 0 {
                continue
            }
            rc := plat.LinuxLandlockAddNetRule(rfd, acc, nr.port)
            if rc < 0 {
                fail OsFailed(code: -rc, op: "landlock_add_rule(NET_PORT)")
            }
        }
    }
    nnp := plat.LinuxSetNoNewPrivs()
    if nnp < 0 {
        fail OsFailed(code: -nnp, op: "prctl(PR_SET_NO_NEW_PRIVS)")
    }
    res := plat.LinuxLandlockRestrictSelf(rfd)
    if res < 0 {
        fail OsFailed(code: -res, op: "landlock_restrict_self")
    }
}

WriteU64LE(buf: mut []u8, off: int, v: u64) {
    for i in 0..8 {
        buf[off + i] = Trunc[u8]((v >> Trunc[u64](i * 8)) & 0xFF)
    }
}
