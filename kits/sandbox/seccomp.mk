// Why: Linux worker processes require seccomp-bpf syscall filters emitted and
// verified cleanly across both x86_64 and aarch64 architectures without external
// C headers or libseccomp dependencies.
//
// What: SockFilter, BpfArch, ArgCmpOp, SeccompFilter builder (rules on the
// installing process's own id among them), BPF encoding helpers, SerializeBpf,
// and InstallSeccomp.
//
// How: pure-Mk classic BPF assembler emitting architecture verification, the x86_64
// x32 guard, syscall number dispatch, 64-bit seccomp_data argument predicates, and
// LE bytecode output; InstallSeccomp binds the process's id and installs on
// every thread (TSYNC).

import plat

// Classic BPF instruction constants (<linux/bpf.h> / <linux/seccomp.h>).
export const BpfLd: u16 = 0x00
export const BpfW: u16 = 0x00
export const BpfAbs: u16 = 0x20
export const BpfAlu: u16 = 0x04
export const BpfAnd: u16 = 0x50
export const BpfJmp: u16 = 0x05
export const BpfJa: u16 = 0x00
export const BpfJeq: u16 = 0x10
export const BpfJgt: u16 = 0x20
export const BpfJge: u16 = 0x30
export const BpfJset: u16 = 0x40
export const BpfK: u16 = 0x00
export const BpfRet: u16 = 0x06

export const BpfMaxInsns: int = 4096

export const SeccompDataNrOff: u32 = 0
export const SeccompDataArchOff: u32 = 4
export const SeccompDataArgsOff: u32 = 16

export const AuditArchX8664: u32 = 0xC000003E
export const AuditArchAarch64: u32 = 0xC00000B7

// X32SyscallBit is __X32_SYSCALL_BIT: an x32 system call reports AUDIT_ARCH_X86_64
// and differs from the x86_64 call only by this bit in its number.
export const X32SyscallBit: u32 = 0x40000000

// SeccompFilterFlagTsync is SECCOMP_FILTER_FLAG_TSYNC: install on every thread.
export const SeccompFilterFlagTsync: u32 = 1

export const SeccompRetKillProcess: u32 = 0x80000000
export const SeccompRetKillThread: u32 = 0x00000000
export const SeccompRetTrap: u32 = 0x00030000
export const SeccompRetErrnoBase: u32 = 0x00050000
export const SeccompRetUserNotif: u32 = 0x7FC00000
export const SeccompRetTraceBase: u32 = 0x7FF00000
export const SeccompRetLog: u32 = 0x7FFC0000
export const SeccompRetAllow: u32 = 0x7FFF0000

/// RetErrno constructs a SECCOMP_RET_ERRNO return action returning errno on trap.
export RetErrno(errno: u16): u32 {
    return SeccompRetErrnoBase | u32(errno)
}

/// RetTrace constructs a SECCOMP_RET_TRACE return action with 16-bit tracer data.
export RetTrace(data: u16): u32 {
    return SeccompRetTraceBase | u32(data)
}

/// SockFilter matches the 8-byte Linux kernel `struct sock_filter`.
export struct SockFilter {
    export code: u16
    export jt: u8
    export jf: u8
    export k: u32
}

/// BpfStmt encodes a non-branching classic BPF instruction.
export BpfStmt(code: u16, k: u32): SockFilter {
    return SockFilter(code, k, ..zero)
}

/// BpfJump encodes a conditional or unconditional classic BPF jump instruction.
export BpfJump(code: u16, k: u32, jt: u8, jf: u8): SockFilter {
    return SockFilter(code, jt, jf, k)
}

/// HostAuditArch returns the seccomp audit architecture constant for Target.arch.
export HostAuditArch(): u32 {
    if Target.arch == Arch.Arm64 {
        return AuditArchAarch64
    }
    return AuditArchX8664
}

/// ArgCmpOp specifies how a 64-bit seccomp_data.args[i] value is tested.
export enum ArgCmpOp {
    None
    Eq
    Ne
    MaskedEq
    Lt
    Le
    Gt
    Ge
}

/// SeccompRule pairs a syscall number, optional argument predicate, and BPF action.
/// A self_pid rule tests args[arg_idx] == the id of the process the program is
/// built for (BuildFor) instead of mask_or_val.
export struct SeccompRule {
    export nr: u32
    export has_arg: bool
    export arg_idx: int
    export arg_op: ArgCmpOp
    export mask_or_val: u64
    export masked_eq_val: u64
    export action: u32
    export self_pid: bool
}

/// SeccompFilter builds a classic BPF seccomp program targeting audit_arch.
export view struct SeccompFilter {
    audit_arch: u32
    default_action: u32
    rules: List[SeccompRule]
}

/// NewSeccompFilter creates a filter validating audit_arch and falling back to default_action.
export NewSeccompFilter(a: &Arena, audit_arch: u32, default_action: u32): SeccompFilter from a {
    return SeccompFilter(
        audit_arch,
        default_action,
        rules: List[SeccompRule].New(a),
    )
}

/// Allow adds a rule allowing syscall nr unconditionally.
export SeccompFilter.Allow(mut self, nr: u32): Error!void {
    try self.AddSimple(nr, SeccompRetAllow)
}

/// DenyErrno adds a rule rejecting syscall nr with errno.
export SeccompFilter.DenyErrno(mut self, nr: u32, errno: u16): Error!void {
    try self.AddSimple(nr, RetErrno(errno))
}

/// Kill adds a rule terminating the process on syscall nr.
export SeccompFilter.Kill(mut self, nr: u32): Error!void {
    try self.AddSimple(nr, SeccompRetKillProcess)
}

/// Trap adds a rule raising SIGSYS on syscall nr.
export SeccompFilter.Trap(mut self, nr: u32): Error!void {
    try self.AddSimple(nr, SeccompRetTrap)
}

/// Log adds a rule logging and allowing syscall nr.
export SeccompFilter.Log(mut self, nr: u32): Error!void {
    try self.AddSimple(nr, SeccompRetLog)
}

SeccompFilter.AddSimple(mut self, nr: u32, action: u32): Error!void {
    try self.rules.Push(SeccompRule(nr, action, ..zero))
}

/// AddArgRule adds a rule matching syscall nr when args[arg_idx] satisfies (op, val1, val2).
export SeccompFilter.AddArgRule(
    mut self,
    nr: u32,
    arg_idx: int,
    op: ArgCmpOp,
    val1: u64,
    val2: u64,
    action: u32,
): Error!void {
    if arg_idx < 0 || arg_idx >= 6 {
        fail InvalidRule(reason: "seccomp syscall argument index must be 0..5")
    }
    if op == ArgCmpOp.None {
        fail InvalidRule(reason: "AddArgRule requires a non-None ArgCmpOp")
    }
    try self.rules.Push(SeccompRule(
        nr,
        has_arg: true,
        arg_idx,
        arg_op: op,
        mask_or_val: val1,
        masked_eq_val: val2,
        action,
        self_pid: false,
    ))
}

/// AddSelfArgRule adds a rule matching syscall nr when args[arg_idx], all 64 bits,
/// equals the id of the process that installs the filter: InstallSeccomp binds
/// it to the caller's getpid(), BuildFor to its pid, and Build to none, so
/// the rule then matches no call.
export SeccompFilter.AddSelfArgRule(mut self, nr: u32, arg_idx: int, action: u32): Error!void {
    if arg_idx < 0 || arg_idx >= 6 {
        fail InvalidRule(reason: "seccomp syscall argument index must be 0..5")
    }
    try self.rules.Push(SeccompRule(
        nr,
        has_arg: true,
        arg_idx,
        arg_op: ArgCmpOp.Eq,
        action,
        self_pid: true,
        ..zero
    ))
}

/// Build compiles the SeccompFilter into classic BPF SockFilter instructions
/// for no particular process: AddSelfArgRule's rules are left out, so their
/// calls fall to the later rules and the default. It is BuildFor(a, 0).
export SeccompFilter.Build(&self, a: &Arena): Error![]SockFilter from a {
    return try self.BuildFor(a, 0)
}

/// BuildFor compiles the SeccompFilter into classic BPF SockFilter instructions
/// for the process whose id is pid: AddSelfArgRule's rules compare with pid, or
/// are left out when pid is 0. A call of another architecture kills the
/// process, and so does, on x86_64, a call whose number has X32SyscallBit set:
/// x32 calls share the x86_64 audit architecture, so without that check their
/// numbers would pass every rule.
export SeccompFilter.BuildFor(&self, a: &Arena, pid: u32): Error![]SockFilter from a {
    if self.audit_arch != AuditArchX8664 && self.audit_arch != AuditArchAarch64 {
        fail InvalidRule(reason: "unsupported seccomp audit architecture")
    }
    var out := List[SockFilter].New(a)
    // Verify seccomp_data.arch == audit_arch; kill process immediately on mismatch.
    try out.Push(BpfStmt(BpfLd | BpfW | BpfAbs, SeccompDataArchOff))
    try out.Push(BpfJump(BpfJmp | BpfJeq | BpfK, self.audit_arch, 1, 0))
    try out.Push(BpfStmt(BpfRet | BpfK, SeccompRetKillProcess))

    x32_guard := self.audit_arch == AuditArchX8664
    if x32_guard || self.rules.Len() > 0 {
        try out.Push(BpfStmt(BpfLd | BpfW | BpfAbs, SeccompDataNrOff))
    }
    if x32_guard {
        try out.Push(BpfJump(BpfJmp | BpfJge | BpfK, X32SyscallBit, 0, 1))
        try out.Push(BpfStmt(BpfRet | BpfK, SeccompRetKillProcess))
    }

    for i in 0..self.rules.Len() {
        var r := self.rules[i]
        if r.self_pid {
            if pid == 0 {
                continue
            }
            r.mask_or_val = u64(pid)
        }
        if !r.has_arg {
            try out.Push(BpfJump(BpfJmp | BpfJeq | BpfK, r.nr, 0, 1))
            try out.Push(BpfStmt(BpfRet | BpfK, r.action))
            continue
        }
        try EmitArgRule(a, mut out, r, i + 1 < self.rules.Len())
    }

    try out.Push(BpfStmt(BpfRet | BpfK, self.default_action))
    if out.Len() > BpfMaxInsns {
        fail InvalidRule(reason: "seccomp BPF program exceeds 4096 instruction kernel limit")
    }
    return out.Done()[..]
}

EmitArgRule(a: &Arena, out: mut List[SockFilter], r: SeccompRule, has_more: bool): Error!void {
    nr_jmp_idx := out.Len()
    try out.Push(BpfJump(BpfJmp | BpfJeq | BpfK, r.nr, 0, 0))

    base := SeccompDataArgsOff + Trunc[u32](r.arg_idx * 8)
    lo_off := base
    hi_off := base + 4
    hi1 := Trunc[u32](r.mask_or_val >> 32)
    lo1 := Trunc[u32](r.mask_or_val & 0xFFFFFFFF)
    hi2 := Trunc[u32](r.masked_eq_val >> 32)
    lo2 := Trunc[u32](r.masked_eq_val & 0xFFFFFFFF)

    // Jump placeholders patched with -1 (hit) and -2 (miss).
    var fixups := List[int].New(a)
    var kinds := List[int].New(a)

    if r.arg_op == ArgCmpOp.Eq {
        try out.Push(BpfStmt(BpfLd | BpfW | BpfAbs, hi_off))
        try PushPatch(out, mut fixups, mut kinds, BpfJmp | BpfJeq | BpfK, hi1, 0, -2)
        try out.Push(BpfStmt(BpfLd | BpfW | BpfAbs, lo_off))
        try PushPatch(out, mut fixups, mut kinds, BpfJmp | BpfJeq | BpfK, lo1, -1, -2)
    } else if r.arg_op == ArgCmpOp.Ne {
        try out.Push(BpfStmt(BpfLd | BpfW | BpfAbs, hi_off))
        try PushPatch(out, mut fixups, mut kinds, BpfJmp | BpfJeq | BpfK, hi1, 0, -1)
        try out.Push(BpfStmt(BpfLd | BpfW | BpfAbs, lo_off))
        try PushPatch(out, mut fixups, mut kinds, BpfJmp | BpfJeq | BpfK, lo1, -2, -1)
    } else if r.arg_op == ArgCmpOp.MaskedEq {
        try out.Push(BpfStmt(BpfLd | BpfW | BpfAbs, hi_off))
        try out.Push(BpfStmt(BpfAlu | BpfAnd | BpfK, hi1))
        try PushPatch(out, mut fixups, mut kinds, BpfJmp | BpfJeq | BpfK, hi2 & hi1, 0, -2)
        try out.Push(BpfStmt(BpfLd | BpfW | BpfAbs, lo_off))
        try out.Push(BpfStmt(BpfAlu | BpfAnd | BpfK, lo1))
        try PushPatch(out, mut fixups, mut kinds, BpfJmp | BpfJeq | BpfK, lo2 & lo1, -1, -2)
    } else if r.arg_op == ArgCmpOp.Gt || r.arg_op == ArgCmpOp.Ge {
        try out.Push(BpfStmt(BpfLd | BpfW | BpfAbs, hi_off))
        try PushPatch(out, mut fixups, mut kinds, BpfJmp | BpfJgt | BpfK, hi1, -1, 0)
        try PushPatch(out, mut fixups, mut kinds, BpfJmp | BpfJeq | BpfK, hi1, 0, -2)
        try out.Push(BpfStmt(BpfLd | BpfW | BpfAbs, lo_off))
        op_lo := if r.arg_op == ArgCmpOp.Gt { BpfJgt } else { BpfJge }
        try PushPatch(out, mut fixups, mut kinds, BpfJmp | op_lo | BpfK, lo1, -1, -2)
    } else if r.arg_op == ArgCmpOp.Lt {
        try out.Push(BpfStmt(BpfLd | BpfW | BpfAbs, hi_off))
        try PushPatch(out, mut fixups, mut kinds, BpfJmp | BpfJge | BpfK, hi1, 0, -1)
        try PushPatch(out, mut fixups, mut kinds, BpfJmp | BpfJeq | BpfK, hi1, 0, -2)
        try out.Push(BpfStmt(BpfLd | BpfW | BpfAbs, lo_off))
        try PushPatch(out, mut fixups, mut kinds, BpfJmp | BpfJge | BpfK, lo1, -2, -1)
    } else {
        // ArgCmpOp.Le
        try out.Push(BpfStmt(BpfLd | BpfW | BpfAbs, hi_off))
        try PushPatch(out, mut fixups, mut kinds, BpfJmp | BpfJgt | BpfK, hi1, -2, 0)
        try PushPatch(out, mut fixups, mut kinds, BpfJmp | BpfJeq | BpfK, hi1, 0, -1)
        try out.Push(BpfStmt(BpfLd | BpfW | BpfAbs, lo_off))
        try PushPatch(out, mut fixups, mut kinds, BpfJmp | BpfJgt | BpfK, lo1, -2, -1)
    }

    hit_pc := out.Len()
    try out.Push(BpfStmt(BpfRet | BpfK, r.action))
    miss_pc := out.Len()
    if has_more {
        // Reload syscall number for subsequent rules.
        try out.Push(BpfStmt(BpfLd | BpfW | BpfAbs, SeccompDataNrOff))
    }

    out[nr_jmp_idx].jf = Trunc[u8](miss_pc - nr_jmp_idx - 1)
    for fi in 0..fixups.Len() {
        idx := fixups[fi]
        k := kinds[fi]
        jt_spec := k >> 8
        jf_spec := k & 0xFF
        if jt_spec == 1 {
            out[idx].jt = Trunc[u8](hit_pc - idx - 1)
        } else if jt_spec == 2 {
            out[idx].jt = Trunc[u8](miss_pc - idx - 1)
        }
        if jf_spec == 1 {
            out[idx].jf = Trunc[u8](hit_pc - idx - 1)
        } else if jf_spec == 2 {
            out[idx].jf = Trunc[u8](miss_pc - idx - 1)
        }
    }
}

PushPatch(
    out: mut List[SockFilter],
    fixups: mut List[int],
    kinds: mut List[int],
    code: u16,
    k: u32,
    jt: int,
    jf: int,
): OutOfMemory!void {
    idx := out.Len()
    try out.Push(BpfJump(code, k, 0, 0))
    jt_tag := if jt == -1 { 1 } else if jt == -2 { 2 } else { 0 }
    jf_tag := if jf == -1 { 1 } else if jf == -2 { 2 } else { 0 }
    try fixups.Push(idx)
    try kinds.Push((jt_tag << 8) | jf_tag)
}

/// SerializeBpf encodes compiled SockFilter instructions to 8-byte little-endian kernel bytes.
export SerializeBpf(a: &Arena, insns: []SockFilter): Error![]u8 from a {
    if insns.Len() == 0 || insns.Len() > BpfMaxInsns {
        fail InvalidRule(reason: "seccomp BPF instruction count must be 1..4096")
    }
    buf := try a.Slice[u8](insns.Len() * 8)
    for i, ins in insns {
        off := i * 8
        buf[off + 0] = Trunc[u8](ins.code & 0xFF)
        buf[off + 1] = Trunc[u8](ins.code >> 8)
        buf[off + 2] = ins.jt
        buf[off + 3] = ins.jf
        buf[off + 4] = Trunc[u8](ins.k & 0xFF)
        buf[off + 5] = Trunc[u8]((ins.k >> 8) & 0xFF)
        buf[off + 6] = Trunc[u8]((ins.k >> 16) & 0xFF)
        buf[off + 7] = Trunc[u8]((ins.k >> 24) & 0xFF)
    }
    return buf[..]
}

/// InstallSeccomp enables NO_NEW_PRIVS and installs the seccomp-bpf filter built
/// for this process (BuildFor with its getpid(), so AddSelfArgRule's rules name
/// it and no other) on every thread (SECCOMP_FILTER_FLAG_TSYNC), so tasks moving
/// between carrier threads stay filtered. When a thread cannot take the filter
/// (it runs a filter of another tree), nothing is installed and the error is
/// OsFailed with that thread's id as code.
export InstallSeccomp(a: &Arena, filter: &SeccompFilter): Error!void {
    if Target.os != Os.Linux {
        fail UnsupportedTarget
    }
    pid := plat.LinuxGetpid()
    if pid <= 0 || pid > 0x7FFFFFFF {
        fail OsFailed(code: if pid < 0 { -pid } else { 0 }, op: "getpid")
    }
    insns := try filter.BuildFor(a, Trunc[u32](pid))
    bytes := try SerializeBpf(a, insns)
    nnp := plat.LinuxSetNoNewPrivs()
    if nnp < 0 {
        fail OsFailed(code: -nnp, op: "prctl(PR_SET_NO_NEW_PRIVS)")
    }
    rc := plat.LinuxInstallSeccomp(bytes, SeccompFilterFlagTsync)
    if rc < 0 {
        fail OsFailed(code: -rc, op: "seccomp(SECCOMP_SET_MODE_FILTER, TSYNC)")
    }
    if rc > 0 {
        fail OsFailed(
            code: rc,
            op: "seccomp(SECCOMP_SET_MODE_FILTER, TSYNC): a thread could not take the filter",
        )
    }
}
