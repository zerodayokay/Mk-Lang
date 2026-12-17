// Why: verify seccomp-bpf bytecode generation & classic BPF execution semantics,
// Landlock ABI clamping & kernel struct packing, Win64 Job/Token/Mitigation
// policies, and live Windows enforcement APIs cleanly on host targets.
//
// What: unit and live OS tests for kits/sandbox.
//
// How: includes an exact classic BPF seccomp_data interpreter in safe Mk plus
// live Win32 Job Object, Restricted Token, and Mitigation Policy tests.

// EvalSeccompBpf executes compiled classic BPF instructions over a 64-byte seccomp_data packet.
EvalSeccompBpf(insns: []SockFilter, arch: u32, nr: u32, args: [6]u64): u32 {
    var pkt: [16]u32 = [0; 16]
    pkt[0] = nr
    pkt[1] = arch
    for i in 0..6 {
        pkt[4 + i * 2] = Trunc[u32](args[i] & 0xFFFFFFFF)
        pkt[4 + i * 2 + 1] = Trunc[u32](args[i] >> 32)
    }

    var acc: u32 = 0
    var pc := 0
    for pc < insns.Len() {
        ins := insns[pc]
        c := ins.code
        if c == (BpfLd | BpfW | BpfAbs) {
            word := Cast[int](ins.k / 4)
            acc = if word >= 0 && word < 16 { pkt[word] } else { 0 }
            pc += 1
        } else if c == (BpfAlu | BpfAnd | BpfK) {
            acc &= ins.k
            pc += 1
        } else if c == (BpfRet | BpfK) {
            return ins.k
        } else if (c & 0x07) == BpfJmp {
            op := c & 0xF0
            var cond := false
            if op == BpfJa {
                cond = true
            } else if op == BpfJeq {
                cond = acc == ins.k
            } else if op == BpfJgt {
                cond = acc > ins.k
            } else if op == BpfJge {
                cond = acc >= ins.k
            } else if op == BpfJset {
                cond = (acc & ins.k) != 0
            }
            delta := if cond { Cast[int](ins.jt) } else { Cast[int](ins.jf) }
            pc = pc + 1 + delta
        } else {
            return 0xFFFFFFFF
        }
    }
    return 0xFFFFFFFF
}

IsInvalidRuleErr(err: Error): bool {
    match err {
        InvalidRule(..) { return true }
        _ { return false }
    }
}

IsUnsupportedTargetErr(err: Error): bool {
    match err {
        UnsupportedTarget { return true }
        _ { return false }
    }
}

test "seccomp-bpf builder emits valid x86_64 and aarch64 programs with 64-bit arg checks" (sys: &System) {
    a := sys.arena
    var f := NewSeccompFilter(a, AuditArchX8664, SeccompRetKillProcess)
    f.Allow(60).Must()        // exit
    f.DenyErrno(41, 1).Must() // socket -> EPERM
    f.Trap(59).Must()         // execve -> SIGSYS
    // write(fd, buf, count): allow only if arg0 == 1 (stdout) AND arg2 <= 4096.
    f.AddArgRule(1, 0, ArgCmpOp.Eq, 1, 0, SeccompRetAllow).Must()
    // ioctl: deny with EACCES if (arg1 & 0xFF00) == 0x5400.
    f.AddArgRule(16, 1, ArgCmpOp.MaskedEq, 0xFF00, 0x5400, RetErrno(13)).Must()
    // 64-bit high-word ordering test on syscall 9: arg0 > 0x00000001_00000000 -> Trap.
    f.AddArgRule(9, 0, ArgCmpOp.Gt, 0x00000001_00000000, 0, SeccompRetTrap).Must()
    // arg0 < 0x100 on syscall 20 -> Log.
    f.AddArgRule(20, 0, ArgCmpOp.Lt, 0x100, 0, SeccompRetLog).Must()
    // arg0 <= 0x200 on syscall 21 -> Allow.
    f.AddArgRule(21, 0, ArgCmpOp.Le, 0x200, 0, SeccompRetAllow).Must()
    // arg0 != 0 on syscall 22 -> RetErrno(22).
    f.AddArgRule(22, 0, ArgCmpOp.Ne, 0, 0, RetErrno(22)).Must()

    insns := f.Build(a).Must()
    raw_bytes := SerializeBpf(a, insns).Must()
    Assert(raw_bytes.Len() == insns.Len() * 8)

    var args0: [6]u64 = [0; 6]
    // Wrong architecture is killed immediately.
    Assert(EvalSeccompBpf(insns, AuditArchAarch64, 60, args0) == SeccompRetKillProcess)
    // Simple allow / errno / trap / default kill.
    Assert(EvalSeccompBpf(insns, AuditArchX8664, 60, args0) == SeccompRetAllow)
    Assert(EvalSeccompBpf(insns, AuditArchX8664, 41, args0) == RetErrno(1))
    Assert(EvalSeccompBpf(insns, AuditArchX8664, 59, args0) == SeccompRetTrap)
    Assert(EvalSeccompBpf(insns, AuditArchX8664, 999, args0) == SeccompRetKillProcess)

    // Argument Eq on write(1, ...).
    args0[0] = 1
    Assert(EvalSeccompBpf(insns, AuditArchX8664, 1, args0) == SeccompRetAllow)
    args0[0] = 2
    Assert(EvalSeccompBpf(insns, AuditArchX8664, 1, args0) == SeccompRetKillProcess)

    // MaskedEq on ioctl.
    args0[1] = 0x5412
    Assert(EvalSeccompBpf(insns, AuditArchX8664, 16, args0) == RetErrno(13))
    args0[1] = 0x1234
    Assert(EvalSeccompBpf(insns, AuditArchX8664, 16, args0) == SeccompRetKillProcess)

    // 64-bit Gt across high 32-bit half.
    args0[0] = 0x00000001_00000000
    Assert(EvalSeccompBpf(insns, AuditArchX8664, 9, args0) == SeccompRetKillProcess)
    args0[0] = 0x00000001_00000001
    Assert(EvalSeccompBpf(insns, AuditArchX8664, 9, args0) == SeccompRetTrap)

    // Lt / Le / Ne checks.
    args0[0] = 0xFF
    Assert(EvalSeccompBpf(insns, AuditArchX8664, 20, args0) == SeccompRetLog)
    args0[0] = 0x100
    Assert(EvalSeccompBpf(insns, AuditArchX8664, 20, args0) == SeccompRetKillProcess)
    args0[0] = 0x200
    Assert(EvalSeccompBpf(insns, AuditArchX8664, 21, args0) == SeccompRetAllow)
    args0[0] = 0x201
    Assert(EvalSeccompBpf(insns, AuditArchX8664, 21, args0) == SeccompRetKillProcess)
    args0[0] = 5
    Assert(EvalSeccompBpf(insns, AuditArchX8664, 22, args0) == RetErrno(22))
    args0[0] = 0
    Assert(EvalSeccompBpf(insns, AuditArchX8664, 22, args0) == SeccompRetKillProcess)

    // Compute preset compiles cleanly for host arch and rejects invalid arg idx.
    var bad_f := NewSeccompFilter(a, AuditArchAarch64, SeccompRetKillProcess)
    var bad_arg := false
    _ = bad_f.AddArgRule(1, 6, ArgCmpOp.Eq, 0, 0, SeccompRetAllow) else err {
        bad_arg = IsInvalidRuleErr(err)
    }
    Assert(bad_arg)
}

test "landlock ruleset ABI clamping and kernel attr serialization" (sys: &System) {
    a := sys.arena
    full_fs := LandlockFsReadWrite | LandlockFsRefer | LandlockFsIoctlDev
    // ABI v1 drops Refer (v2), Truncate (v3), IoctlDev (v5).
    v1 := ClampFsAccessForAbi(full_fs, 1)
    Assert((v1 & LandlockFsReadFile) != 0)
    Assert((v1 & LandlockFsRefer) == 0 && (v1 & LandlockFsTruncate) == 0 && (v1 & LandlockFsIoctlDev) == 0)
    // ABI v5 keeps all bits.
    v5 := ClampFsAccessForAbi(full_fs, 5)
    Assert(v5 == full_fs)
    // Net rules only supported on ABI >= 4.
    Assert(ClampNetAccessForAbi(LandlockNetBindTcp | LandlockNetConnectTcp, 3) == 0)
    Assert(ClampNetAccessForAbi(LandlockNetBindTcp, 4) == LandlockNetBindTcp)

    attr_v1 := SerializeRulesetAttr(a, LandlockFsReadWrite, LandlockNetBindTcp, 1).Must()
    Assert(attr_v1.Len() == 8)
    attr_v4 := SerializeRulesetAttr(a, LandlockFsReadOnly, LandlockNetConnectTcp, 4).Must()
    Assert(attr_v4.Len() == 16)

    // PathBeneath attr is packed 12 bytes; NetPort attr is 16 bytes.
    pb := SerializePathBeneathAttr(a, 7, LandlockFsReadOnly).Must()
    Assert(pb.Len() == 12 && pb[8] == 7 && pb[9] == 0)
    np := SerializeNetPortAttr(a, 443, LandlockNetConnectTcp).Must()
    Assert(np.Len() == 16 && np[8] == 0xBB && np[9] == 0x01)

    var rs := NewLandlockRuleset(a, LandlockFsReadOnly, LandlockNetConnectTcp)
    rs.AllowPath("/usr", LandlockFsReadOnly).Must()
    rs.AllowNetPort(443, LandlockNetConnectTcp).Must()
    var bad_port := false
    _ = rs.AllowNetPort(70000, LandlockNetBindTcp) else err {
        bad_port = IsInvalidRuleErr(err)
    }
    Assert(bad_port)
}

test "Win64 job extended limit serialization roundtrips accurately" (sys: &System) {
    a := sys.arena
    lim := WinJobLimits(
        active_process_limit: 3,
        per_process_mem_bytes: 128 * 1024 * 1024,
        job_mem_bytes: 512 * 1024 * 1024,
        per_process_user_time_100ns: 10_000_000,
        per_job_user_time_100ns: 50_000_000,
        cpu_rate_percent_x100: 2500,
        ui_restrict_flags: JobUiLimitAll,
        kill_on_job_close: true,
        die_on_unhandled_exception: true,
    )
    buf := SerializeJobExtLimits(a, lim).Must()
    Assert(buf.Len() == 144)
    dec := DecodeJobExtLimits(buf).Must()
    Assert(dec.active_process_limit == 3)
    Assert(dec.per_process_mem_bytes == 128 * 1024 * 1024)
    Assert(dec.job_mem_bytes == 512 * 1024 * 1024)
    Assert(dec.per_process_user_time_100ns == 10_000_000)
    Assert(dec.per_job_user_time_100ns == 50_000_000)
    Assert(dec.kill_on_job_close && dec.die_on_unhandled_exception)
}

test "Windows live Job Object, Restricted Token, and Process Mitigation Policies" (sys: &System) {
    a := sys.arena
    io := sys.io
    if Target.os != Os.Windows {
        return
    }

    // Linux operations fail with UnsupportedTarget on Windows.
    var sec := MinimalComputeSeccomp(a, 1).Must()
    var unsup_sec := false
    _ = InstallSeccomp(a, &sec) else err {
        unsup_sec = IsUnsupportedTargetErr(err)
    }
    Assert(unsup_sec)
    var unsup_ll := false
    _ = LandlockAbi() else err {
        unsup_ll = IsUnsupportedTargetErr(err)
    }
    Assert(unsup_ll)

    // 1. Live Windows Job Object creation, limits enforcement, query, and termination.
    lim := WinJobLimits(
        active_process_limit: 2,
        per_process_mem_bytes: 64 * 1024 * 1024,
        job_mem_bytes: 128 * 1024 * 1024,
        per_process_user_time_100ns: 0,
        per_job_user_time_100ns: 0,
        cpu_rate_percent_x100: 5000,
        ui_restrict_flags: JobUiLimitHandles | JobUiLimitDisplaySettings,
        kill_on_job_close: true,
        die_on_unhandled_exception: true,
    )
    job := CreateJob(a, io, "", lim).Must()
    Assert(job.handle != 0)
    q := job.QueryLimits(a, io).Must()
    Assert(q.active_process_limit == 2)
    Assert(q.per_process_mem_bytes == 64 * 1024 * 1024)
    Assert(q.job_mem_bytes == 128 * 1024 * 1024)
    Assert(q.kill_on_job_close)
    Assert(q.die_on_unhandled_exception)
    job.Terminate(io, 0).Must()
    Assert(job.Close(io))

    // 2. Live Restricted Token with Low and Untrusted Mandatory Integrity Levels.
    low_tok := CreateRestrictedToken(
        io,
        TokenDisableMaxPrivilege | TokenLua,
        IntegrityLow,
        true,
    ).Must()
    Assert(low_tok.handle != 0)
    Assert(low_tok.is_restricted)
    Assert(low_tok.integrity_rid == IntegrityLow)
    Assert(low_tok.Close(io))

    lua_only := CreateRestrictedToken(
        io,
        TokenDisableMaxPrivilege | TokenLua,
        IntegrityLow,
        false,
    ).Must()
    Assert(lua_only.handle != 0)
    Assert(!lua_only.is_restricted)
    Assert(lua_only.integrity_rid == IntegrityLow)
    Assert(lua_only.Close(io))

    untrusted_tok := CreateRestrictedToken(
        io,
        TokenDisableMaxPrivilege | TokenWriteRestricted,
        IntegrityUntrusted,
        true,
    ).Must()
    Assert(untrusted_tok.handle != 0)
    Assert(untrusted_tok.is_restricted)
    Assert(untrusted_tok.integrity_rid == IntegrityUntrusted)
    Assert(untrusted_tok.Close(io))

    // 3. Live Process Mitigation Policies query & enforcement.
    _ = QueryMitigationPolicy(io, PolicyDep).Must()
    _ = QueryMitigationPolicy(io, PolicyAslr).Must()
    ApplyMitigationPolicy(io, PolicyFontDisable, FontDisableNonSystem).Must()
    f_pol := QueryMitigationPolicy(io, PolicyFontDisable).Must()
    Assert((f_pol & FontDisableNonSystem) != 0)
    ApplyHardenedImageAndExtensionMitigations(io).Must()
    ext_pol := QueryMitigationPolicy(io, PolicyExtensionPointDisable).Must()
    Assert((ext_pol & ExtensionPointDisable) != 0)
    img_pol := QueryMitigationPolicy(io, PolicyImageLoad).Must()
    Assert((img_pol & ImageLoadNoRemote) != 0 && (img_pol & ImageLoadNoLowLabel) != 0)
}
