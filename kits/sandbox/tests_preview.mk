// Why: builders work cross-platform. Selecting a host backend must be
// explicit, including on a machine which cannot apply the policy.
// What: target matrix, byte projections, Landlock ABI and exact checks.
// How: preview the same inputs twice. Compare against independent layout
// constants, known masks and the existing portable renderers.

const LinuxX64 = Platform(os: Os.Linux, arch: Arch.X64)
const LinuxArm = Platform(os: Os.Linux, arch: Arch.Arm64)
const WindowsX64 = Platform(os: Os.Windows, arch: Arch.X64)
const MacArm = Platform(os: Os.Macos, arch: Arch.Arm64)

test "Sandbox capability matrix distinguishes compilation from OS calls" {
    features := [Facility.Seccomp, Facility.Landlock, Facility.Job, Facility.Token,
        Facility.Mitigation, Facility.Seatbelt, Facility.AppContainer]
    systems := [Os.Linux, Os.Windows, Os.Macos, Os.Freestanding, Os.Nutshell]
    cpus := [Arch.X64, Arch.Arm64, Arch.Riscv64]
    masks := [3, 3, 0, 92, 0, 0, 32, 32, 0, 0, 0, 0, 0, 0, 0]
    Assert(Current.arch == Target.arch && Current.os == Target.os)
    for i, os in systems {
        for j, arch in cpus {
            p := Platform(os, arch)
            for k, feature in features {
                want := (masks[3 * i + j] & (1 << k)) != 0
                Assert(p.Supports(feature) == want)
                var accepted := true
                p.Require(feature) else { accepted = false }
                Assert(accepted == want)
            }
        }
    }
}

test "Sandbox Landlock projection checks all 64 bits and seven ABI levels" (sys: &System) {
    masks: [7]u64 = [8191, 16383, 32767, 32767, 65535, 65535, 65535]
    for i, fs in masks {
        abi := i + 1
        net := if abi >= 4 { u64(3) } else { u64(0) }
        for b in 0..64 {
            bit := u64(1) << Cast[u64](b)
            r := NewLandlockRuleset(sys.arena, bit, bit)
            p := try LinuxArm.PreviewLandlock(&r, abi)
            Assert(p.handled_fs == (fs & bit) && p.handled_net == (net & bit))
            Assert((p.dropped_fs | p.handled_fs) == bit && (p.dropped_fs & p.handled_fs) == 0)
            Assert((p.dropped_net | p.handled_net) == bit && (p.dropped_net & p.handled_net) == 0)
            var exact := true
            p.RequireExact() else { exact = false }
            Assert(exact == ((bit & fs & net) != 0))
        }
    }
}

test "Sandbox projection accounts for omitted and partially represented rules" (sys: &System) {
    a := sys.arena
    rights := LandlockFsReadFile | LandlockFsTruncate
    var r := NewLandlockRuleset(a, rights, LandlockNetConnectTcp)
    try r.AllowPath("/a", rights)
    try r.AllowPath("/b", LandlockFsTruncate)
    try r.AllowNetPort(443, LandlockNetConnectTcp)
    p := try LinuxX64.PreviewLandlock(&r, 1)
    Assert(p.handled_fs == LandlockFsReadFile && p.handled_net == 0)
    Assert(p.paths == 1 && p.skipped_paths == 1 && p.ports == 0 && p.skipped_ports == 1)
    Assert(p.dropped_fs == LandlockFsTruncate && p.dropped_net == LandlockNetConnectTcp)
    full := try LinuxX64.PreviewLandlock(&r, 5)
    try full.RequireExact()
    Assert(full.paths == 2 && full.ports == 1 && full.handled_fs == rights)
    Assert(r.path_rules.Len() == 2 && r.path_rules[0].access_fs == rights)
    try r.AllowPath("/c", LandlockFsReadFile | LandlockFsWriteFile)
    partial := try LinuxArm.PreviewLandlock(&r, 5)
    Assert(partial.paths == 3 && partial.dropped_fs == LandlockFsWriteFile)
    match partial.RequireExact() {
        ok(_) { Assert(false) }
        err(_) {}
    }
    for bad in [0, -1] {
        match LinuxArm.PreviewLandlock(&r, bad) {
            ok(_) { Assert(false) }
            err(e) { Assert(IsInvalidRuleErr(e)) }
        }
    }
    var empty := NewLandlockRuleset(a, 0, 0)
    match (try LinuxArm.PreviewLandlock(&empty, 4)).RequireExact() {
        ok(_) { Assert(false) }
        err(_) {}
    }
    try empty.path_rules.Push(LandlockPathRule(path: "a\0b", access_fs: 1))
    match LinuxArm.PreviewLandlock(&empty, 5) {
        ok(_) { Assert(false) }
        err(e) { Assert(IsInvalidRuleErr(e)) }
    }
}

test "Sandbox previews return matching bytes and reject another target before allocation" (sys: &System) {
    a := sys.arena
    var lim := DefaultWorkerJobLimits()
    lim.cpu_rate_percent_x100 = 10000
    lim.active_process_limit = 0x01020304
    lim.per_process_mem_bytes = 0x123456789ABCDEF0
    plan := try WindowsX64.PreviewJob(a, "", lim)
    b := plan.extended
    Assert(plan.cpu_rate_percent_x100 == 10000 && plan.ui_flags == JobUiLimitAll)
    Assert(b.Len() == 144 && b[40] == 4 && b[43] == 1 && b[112] == 0xf0 && b[119] == 0x12)
    decoded := try DecodeJobExtLimits(b)
    Assert(decoded.per_process_mem_bytes == lim.per_process_mem_bytes)
    Assert(decoded.active_process_limit == lim.active_process_limit)
    lim.cpu_rate_percent_x100 = 10001
    match WindowsX64.PreviewJob(a, "", lim) {
        ok(_) { Assert(false) }
        err(e) { Assert(IsInvalidRuleErr(e)) }
    }
    match LinuxX64.PreviewJob(a, "", lim) {
        ok(_) { Assert(false) }
        err(e) { Assert(IsUnsupportedTargetErr(e)) }
    }
    var mac := NewSeatbeltProfile(a)
    try mac.AllowReadPath(a, "/tmp/receipts")
    policy := try MacArm.PreviewSeatbelt(a, &mac)
    Assert(policy == (try mac.RenderSbpl(a)))
    Assert(policy.Has("/private/tmp/receipts"))
    match WindowsX64.PreviewSeatbelt(a, &mac) {
        ok(_) { Assert(false) }
        err(e) { Assert(IsUnsupportedTargetErr(e)) }
    }
    r := NewLandlockRuleset(a, 0, 0)
    match MacArm.PreviewLandlock(&r, 0) {
        ok(_) { Assert(false) }
        err(e) { Assert(IsUnsupportedTargetErr(e)) }
    }
}

test "Sandbox filter preview validates architecture before preparing native input" (sys: &System) {
    a := sys.arena
    for arch in [AuditArchX8664, AuditArchAarch64] {
        p := if arch == AuditArchX8664 { LinuxX64 } else { LinuxArm }
        other := if arch == AuditArchX8664 { LinuxArm } else { LinuxX64 }
        var f := NewSeccompFilter(a, arch, RetErrno(1))
        try f.Allow(1)
        try f.AddSelfArgRule(2, 0, SeccompRetAllow)
        bytes := try p.PreviewSeccomp(a, &f, 17)
        want := try SerializeBpf(a, try f.BuildFor(a, 17))
        Assert(bytes.Len() == want.Len())
        for i, b in bytes { Assert(want[i] == b) }
        match other.PreviewSeccomp(a, &f, 17) {
            ok(_) { Assert(false) }
            err(e) { Assert(IsInvalidRuleErr(e)) }
        }
        match WindowsX64.PreviewSeccomp(a, &f, 17) {
            ok(_) { Assert(false) }
            err(e) { Assert(IsUnsupportedTargetErr(e)) }
        }
        for pid in [u32(0), u32(0x80000000)] {
            match p.PreviewSeccomp(a, &f, pid) {
                ok(_) { Assert(false) }
                err(e) { Assert(IsInvalidRuleErr(e)) }
            }
        }
    }
}
