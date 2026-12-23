// Why: Windows sandboxing requires Job Objects for resource/process limits,
// Restricted Tokens with low/untrusted mandatory integrity labels, and
// Process Mitigation Policies to lock down Win32k/dynamic code/image loading.
//
// What: Win32 constants, WinJobLimits, WinTokenPolicy, WinMitigationPolicy,
// WinJob, WinRestrictedToken, SerializeJobExtLimits, DecodeJobExtLimits,
// ApplyProcessMitigation, QueryProcessMitigation, CreateJob, and CreateRestrictedToken.
//
// How: encodes exact Win64 kernel structures in pure safe Mk and delegates system
// calls to sandbox.plat so serialization and validation run cleanly on all targets.

import plat

// Job Object basic limit flags (JOB_OBJECT_LIMIT_*).
export const JobLimitWorkingSet: u32 = 0x00000001
export const JobLimitProcessTime: u32 = 0x00000002
export const JobLimitJobTime: u32 = 0x00000004
export const JobLimitActiveProcess: u32 = 0x00000008
export const JobLimitProcessMemory: u32 = 0x00000100
export const JobLimitJobMemory: u32 = 0x00000200
export const JobLimitDieOnUnhandledException: u32 = 0x00000400
export const JobLimitBreakawayOk: u32 = 0x00000800
export const JobLimitSilentBreakawayOk: u32 = 0x00001000
export const JobLimitKillOnClose: u32 = 0x00002000

// Job Object UI restriction flags (JOB_OBJECT_UILIMIT_*).
export const JobUiLimitHandles: u32 = 0x00000001
export const JobUiLimitReadClipboard: u32 = 0x00000002
export const JobUiLimitWriteClipboard: u32 = 0x00000004
export const JobUiLimitSystemParameters: u32 = 0x00000008
export const JobUiLimitDisplaySettings: u32 = 0x00000010
export const JobUiLimitGlobalAtoms: u32 = 0x00000020
export const JobUiLimitDesktop: u32 = 0x00000040
export const JobUiLimitExitWindows: u32 = 0x00000080
export const JobUiLimitAll: u32 = 0x000000FF

// CreateRestrictedToken flags.
export const TokenDisableMaxPrivilege: u32 = 0x01
export const TokenSandboxInert: u32 = 0x02
export const TokenLua: u32 = 0x04
export const TokenWriteRestricted: u32 = 0x08

// Mandatory integrity label RIDs (S-1-16-RID).
export const IntegrityUnchanged: u32 = 0xFFFFFFFF
export const IntegrityUntrusted: u32 = 0x00000000
export const IntegrityLow: u32 = 0x00001000
export const IntegrityMedium: u32 = 0x00002000

// PROCESS_MITIGATION_POLICY enum values (<processthreadsapi.h>).
export const PolicyDep: i32 = 0
export const PolicyAslr: i32 = 1
export const PolicyDynamicCode: i32 = 2
export const PolicyStrictHandleCheck: i32 = 3
export const PolicySystemCallDisable: i32 = 4
export const PolicyExtensionPointDisable: i32 = 6
export const PolicyControlFlowGuard: i32 = 7
export const PolicySignature: i32 = 8
export const PolicyFontDisable: i32 = 9
export const PolicyImageLoad: i32 = 10

// Mitigation policy bitflags.
export const DepEnable: u64 = 1 << 0
export const DepDisableAtlThunk: u64 = 1 << 1
export const DynamicCodeProhibit: u64 = 1 << 0
export const StrictHandleRaiseException: u64 = 1 << 0
export const StrictHandlePermanent: u64 = 1 << 1
export const SyscallDisallowWin32k: u64 = 1 << 0
export const SyscallAuditWin32k: u64 = 1 << 1
export const ExtensionPointDisable: u64 = 1 << 0
export const SignatureMicrosoftOnly: u64 = 1 << 0
export const FontDisableNonSystem: u64 = 1 << 0
export const ImageLoadNoRemote: u64 = 1 << 0
export const ImageLoadNoLowLabel: u64 = 1 << 1
export const ImageLoadPreferSystem32: u64 = 1 << 2

// Size in bytes of JOBOBJECT_EXTENDED_LIMIT_INFORMATION on x86_64 Windows.
export const JobExtLimitInfoSize: int = 144

// PeakJobMemoryUsed is the last field of that structure.
const JobPeakMemoryOffset: int = 136

/// WinJobLimits configures resource, process count, CPU, and UI limits on a Windows Job Object.
export struct WinJobLimits {
    export active_process_limit: u32
    export per_process_mem_bytes: u64
    export job_mem_bytes: u64
    export per_process_user_time_100ns: i64
    export per_job_user_time_100ns: i64
    export cpu_rate_percent_x100: u32 // 1..10000 (e.g. 2500 = 25% hard cap); 0 = disabled
    export ui_restrict_flags: u32
    export kill_on_job_close: bool
    export die_on_unhandled_exception: bool
}

/// DefaultWorkerJobLimits returns restrictive Job Object defaults suitable for a sandbox worker.
export DefaultWorkerJobLimits(): WinJobLimits {
    return WinJobLimits(
        active_process_limit: 1,
        per_process_mem_bytes: 256 * 1024 * 1024,
        job_mem_bytes: 512 * 1024 * 1024,
        ui_restrict_flags: JobUiLimitAll,
        kill_on_job_close: true,
        die_on_unhandled_exception: true,
        ..zero
    )
}

/// SerializeJobExtLimits encodes WinJobLimits into the 144-byte Win64
/// JOBOBJECT_EXTENDED_LIMIT_INFORMATION layout.
export SerializeJobExtLimits(a: &Arena, lim: WinJobLimits): OutOfMemory![]u8 from a {
    buf := try a.Slice[u8](JobExtLimitInfoSize)
    var flags: u32 = 0
    if lim.per_process_user_time_100ns > 0 {
        flags |= JobLimitProcessTime
        WriteU64LE(buf, 0, Trunc[u64](lim.per_process_user_time_100ns))
    }
    if lim.per_job_user_time_100ns > 0 {
        flags |= JobLimitJobTime
        WriteU64LE(buf, 8, Trunc[u64](lim.per_job_user_time_100ns))
    }
    if lim.active_process_limit > 0 {
        flags |= JobLimitActiveProcess
        WriteU32LE(buf, 40, lim.active_process_limit)
    }
    if lim.per_process_mem_bytes > 0 {
        flags |= JobLimitProcessMemory
        WriteU64LE(buf, 112, lim.per_process_mem_bytes)
    }
    if lim.job_mem_bytes > 0 {
        flags |= JobLimitJobMemory
        WriteU64LE(buf, 120, lim.job_mem_bytes)
    }
    if lim.kill_on_job_close {
        flags |= JobLimitKillOnClose
    }
    if lim.die_on_unhandled_exception {
        flags |= JobLimitDieOnUnhandledException
    }
    WriteU32LE(buf, 16, flags)
    return buf[..]
}

/// DecodeJobExtLimits reads limit flags and resource caps from a 144-byte
/// JOBOBJECT_EXTENDED_LIMIT_INFORMATION buffer.
export DecodeJobExtLimits(buf: []u8): Error!WinJobLimits {
    if buf.Len() < JobExtLimitInfoSize {
        fail InvalidRule(reason: "JOBOBJECT_EXTENDED_LIMIT_INFORMATION buffer shorter than 144 bytes")
    }
    flags := ReadU32LEBuf(buf, 16)
    return WinJobLimits(
        active_process_limit: if (flags & JobLimitActiveProcess) != 0 { ReadU32LEBuf(
            buf,
            40,
        ) } else { 0 },
        per_process_mem_bytes: if (flags & JobLimitProcessMemory) != 0 { ReadU64LEBuf(
            buf,
            112,
        ) } else { 0 },
        job_mem_bytes: if (flags & JobLimitJobMemory) != 0 { ReadU64LEBuf(buf, 120) } else { 0 },
        per_process_user_time_100ns: if (flags & JobLimitProcessTime) != 0 { Trunc[i64](ReadU64LEBuf(
            buf,
            0,
        )) } else { 0 },
        per_job_user_time_100ns: if (flags & JobLimitJobTime) != 0 { Trunc[i64](ReadU64LEBuf(
            buf,
            8,
        )) } else { 0 },
        kill_on_job_close: (flags & JobLimitKillOnClose) != 0,
        die_on_unhandled_exception: (flags & JobLimitDieOnUnhandledException) != 0,
        ..zero
    )
}

/// WinJob owns an open Windows Job Object handle. It is linear: Close consumes it,
/// so the handle is closed exactly once and never after its slot is reused.
export linear struct WinJob {
    export handle: uint
}

/// CreateJob creates a named or anonymous Windows Job Object and applies lim.
export CreateJob(a: &Arena, io: Io, name: str, lim: WinJobLimits): Error!WinJob {
    p := try Current.PreviewJob(a, name, lim)
    r := plat.WinCreateJob(a, io, p.extended, p.ui_flags, p.cpu_rate_percent_x100, name)
    if !r.ok {
        fail OsFailed(code: r.err, op: "CreateJobObjectW/SetInformationJobObject")
    }
    return WinJob(handle: r.handle)
}

/// AssignCurrentProcess assigns the calling process to this Job Object.
export WinJob.AssignCurrentProcess(&self, io: Io): Error!void {
    if Target.os != Os.Windows {
        fail UnsupportedTarget
    }
    try self.AssignProcess(io, plat.WinCurrentProcess(io))
}

/// AssignProcess assigns an existing Win32 process handle to this Job Object.
export WinJob.AssignProcess(&self, io: Io, proc_handle: uint): Error!void {
    if Target.os != Os.Windows {
        fail UnsupportedTarget
    }
    err := plat.WinAssignJob(io, self.handle, proc_handle)
    if err != 0 {
        fail OsFailed(code: err, op: "AssignProcessToJobObject")
    }
}

/// QueryLimits queries JOBOBJECT_EXTENDED_LIMIT_INFORMATION back from the kernel.
export WinJob.QueryLimits(&self, a: &Arena, io: Io): Error!WinJobLimits {
    if Target.os != Os.Windows {
        fail UnsupportedTarget
    }
    r := plat.WinQueryJob(a, io, self.handle)
    if !r.ok {
        fail OsFailed(code: r.err, op: "QueryInformationJobObject")
    }
    return try DecodeJobExtLimits(r.out_ext_info)
}

/// PeakMemory is the most memory, in bytes, that the processes of this Job
/// Object had committed together at any time so far, ended ones included.
/// Windows may count a request that it refused as well.
export WinJob.PeakMemory(&self, a: &Arena, io: Io): Error!u64 {
    if Target.os != Os.Windows {
        fail UnsupportedTarget
    }
    r := plat.WinQueryJob(a, io, self.handle)
    if !r.ok {
        fail OsFailed(code: r.err, op: "QueryInformationJobObject")
    }
    return ReadU64LEBuf(r.out_ext_info, JobPeakMemoryOffset)
}

/// Terminate terminates all processes assigned to this Job Object with exit_code.
export WinJob.Terminate(&self, io: Io, exit_code: u32): Error!void {
    if Target.os != Os.Windows {
        fail UnsupportedTarget
    }
    err := plat.WinTerminateJob(io, self.handle, exit_code)
    if err != 0 {
        fail OsFailed(code: err, op: "TerminateJobObject")
    }
}

/// Close consumes the WinJob and closes its Job Object handle; false when
/// CloseHandle fails or the target is not Windows.
export WinJob.Close(self, io: Io): bool {
    WinJob(handle) := self
    if Target.os != Os.Windows || handle == 0 {
        return false
    }
    return plat.WinCloseHandle(io, handle)
}

/// WinRestrictedToken owns a created Windows restricted token handle and its queried
/// attributes. It is linear: Close consumes it, so the handle is closed exactly once.
export linear struct WinRestrictedToken {
    export handle: uint
    export is_restricted: bool
    export integrity_rid: u32
}

/// CreateRestrictedToken derives a restricted token from the current process token
/// with flags (e.g. TokenDisableMaxPrivilege | TokenLua), mandatory integrity_rid,
/// and optional SECURITY_RESTRICTED_CODE_RID (S-1-5-12) in SidsToRestrict.
export CreateRestrictedToken(
    io: Io,
    flags: u32,
    integrity_rid: u32,
    add_restricted_sid: bool,
): Error!WinRestrictedToken {
    if Target.os != Os.Windows {
        fail UnsupportedTarget
    }
    r := plat.WinCreateRestrictedToken(io, flags, integrity_rid, add_restricted_sid)
    if !r.ok {
        fail OsFailed(code: r.err, op: "CreateRestrictedToken")
    }
    return WinRestrictedToken(
        handle: r.token,
        is_restricted: r.is_restricted,
        integrity_rid: r.actual_rid,
    )
}

/// Close consumes the WinRestrictedToken and closes its token handle; false when
/// CloseHandle fails or the target is not Windows.
export WinRestrictedToken.Close(self, io: Io): bool {
    WinRestrictedToken(handle, ..) := self
    if Target.os != Os.Windows || handle == 0 {
        return false
    }
    return plat.WinCloseHandle(io, handle)
}

MitigationStructSize(policy: i32): int {
    // ProcessDEPPolicy is 8 bytes on x64 Windows; policies 1..10 are 4-byte DWORD bitfields.
    return if policy == PolicyDep { 8 } else { 4 }
}

/// ApplyMitigationPolicy enforces a Windows Process Mitigation Policy on the current process.
export ApplyMitigationPolicy(io: Io, policy: i32, flags: u64): Error!void {
    if Target.os != Os.Windows {
        fail UnsupportedTarget
    }
    sz := MitigationStructSize(policy)
    r := plat.WinSetMitigationPolicy(io, policy, flags, sz)
    if !r.ok {
        fail OsFailed(code: r.err, op: "SetProcessMitigationPolicy")
    }
}

/// QueryMitigationPolicy queries a Windows Process Mitigation Policy for the current process.
export QueryMitigationPolicy(io: Io, policy: i32): Error!u64 {
    if Target.os != Os.Windows {
        fail UnsupportedTarget
    }
    sz := MitigationStructSize(policy)
    r := plat.WinGetMitigationPolicy(io, policy, sz)
    if !r.ok {
        fail OsFailed(code: r.err, op: "GetProcessMitigationPolicy")
    }
    return r.flags
}

WriteU32LE(buf: mut []u8, off: int, v: u32) {
    buf[off + 0] = Trunc[u8](v & 0xFF)
    buf[off + 1] = Trunc[u8]((v >> 8) & 0xFF)
    buf[off + 2] = Trunc[u8]((v >> 16) & 0xFF)
    buf[off + 3] = Trunc[u8]((v >> 24) & 0xFF)
}

ReadU32LEBuf(buf: []u8, off: int): u32 {
    return u32(buf[off + 0]) | (u32(buf[off + 1]) << 8) | (u32(buf[off + 2]) << 16) | (u32(buf[off + 3]) << 24)
}

ReadU64LEBuf(buf: []u8, off: int): u64 {
    var v: u64 = 0
    for i in 0..8 {
        v |= u64(buf[off + i]) << Trunc[u64](i * 8)
    }
    return v
}
