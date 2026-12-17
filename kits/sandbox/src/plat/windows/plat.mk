// Why: execute Windows Job Object, Restricted Token, and Process Mitigation
// Policy system APIs via dynamic DLL resolution in kernel32.dll and advapi32.dll,
// while providing identical Linux stub signatures for cross-target checks.
//
// What: Windows implementations of WinCreateJob, WinAssignJob, WinQueryJob,
// WinTerminateJob, WinCloseHandle, WinCurrentProcess, WinCreateRestrictedToken,
// WinSetMitigationPolicy, and WinGetMitigationPolicy, plus Linux stubs.
//
// How: resolves Win32 APIs through std.dl and casts function pointers safely
// inside localized unsafe blocks over validated stack/arena buffers.

import std.dl
import std.raw
import std.text

export LinuxGetpid(): i64 {
    return -1
}

export LinuxSetNoNewPrivs(): i64 {
    return -1
}

export LinuxInstallSeccomp(prog_bytes: []u8, flags: u32): i64 {
    _ = prog_bytes
    _ = flags
    return -1
}

export LinuxReadProcSelfStat(buf: mut []u8): i64 {
    _ = buf
    return -1
}

export LinuxLandlockAbiVersion(): i64 {
    return -1
}

export LinuxLandlockCreateRuleset(attr_bytes: []u8): i64 {
    _ = attr_bytes
    return -1
}

export LinuxLandlockAddPathRule(a: &Arena, ruleset_fd: i32, path: str, access_fs: u64): i64 {
    _ = a
    _ = ruleset_fd
    _ = path
    _ = access_fs
    return -1
}

export LinuxLandlockAddNetRule(ruleset_fd: i32, access_net: u64, port: u64): i64 {
    _ = ruleset_fd
    _ = access_net
    _ = port
    return -1
}

export LinuxLandlockRestrictSelf(ruleset_fd: i32): i64 {
    _ = ruleset_fd
    return -1
}

export LinuxCloseFd(fd: i32): i64 {
    _ = fd
    return -1
}

WinLastError(k32: &dl.Library): i64 {
    sym := k32.Symbol("GetLastError") else return -1
    unsafe "GetLastError has signature fn(): u32 in kernel32.dll" {
        f := raw.FnFromAddr[fn(): u32](raw.Addr(sym))
        return i64(f())
    }
}

/// WinCreateJob creates a Windows Job Object and configures extended, UI, and CPU limits.
export WinCreateJob(
    a: &Arena,
    io: Io,
    ext_info: []u8,
    ui_flags: u32,
    cpu_rate_pct: u32,
    name: str,
): (ok: bool, err: i64, handle: uint) {
    no := (ok: false, err: i64(1), handle: uint(0))
    if ext_info.Len() < 144 {
        return (ok: false, err: 87, handle: 0)
    }
    k32 := dl.Open(io, "kernel32.dll", dl.Search.System) else return no
    defer k32.Close(io)

    s_create := k32.Symbol("CreateJobObjectW") else return no
    s_set := k32.Symbol("SetInformationJobObject") else return no
    s_close := k32.Symbol("CloseHandle") else return no

    var name_ptr := raw.Null[u16]()
    var wbuf := a.Slice[u16](0) else return no
    if name.Len() > 0 {
        w := text.ToUtf16(a, name) else return no
        wbuf = a.Slice[u16](w.Len() + 1) else return no
        (mut wbuf[0..w.Len()]).CopyFrom(w)
        wbuf[w.Len()] = 0
        unsafe "wbuf is NUL-terminated UTF-16 valid until CreateJobObjectW returns" {
            name_ptr = raw.Data(wbuf[..])
        }
    }

    unsafe "Win32 kernel32 CreateJobObjectW / SetInformationJobObject / CloseHandle prototypes" {
        fn_create := raw.FnFromAddr[fn(*u8, *u16): uint](raw.Addr(s_create))
        fn_set := raw.FnFromAddr[fn(uint, i32, *u8, u32): i32](raw.Addr(s_set))
        fn_close := raw.FnFromAddr[fn(uint): i32](raw.Addr(s_close))

        job := fn_create(raw.Null[u8](), name_ptr)
        if job == 0 {
            return (ok: false, err: WinLastError(&k32), handle: 0)
        }
        if fn_set(job, 9, raw.Data(ext_info), 144) == 0 {
            e := WinLastError(&k32)
            _ = fn_close(job)
            return (ok: false, err: e, handle: 0)
        }
        if ui_flags != 0 {
            var ui := ui_flags
            if fn_set(job, 4, raw.PtrCast[u32, u8](raw.Of(&ui)), 4) == 0 {
                e := WinLastError(&k32)
                _ = fn_close(job)
                return (ok: false, err: e, handle: 0)
            }
        }
        if cpu_rate_pct > 0 {
            // JOBOBJECT_CPU_RATE_CONTROL_INFORMATION: ControlFlags (ENABLE|HARD_CAP = 5), CpuRate.
            var cpu: [2]u32 = [5, cpu_rate_pct]
            if fn_set(job, 15, raw.PtrCast[u32, u8](raw.Data(&cpu)), 8) == 0 {
                e := WinLastError(&k32)
                _ = fn_close(job)
                return (ok: false, err: e, handle: 0)
            }
        }
        return (ok: true, err: 0, handle: job)
    }
}

/// WinAssignJob assigns proc_handle to Windows Job Object job.
export WinAssignJob(io: Io, job: uint, proc_handle: uint): i64 {
    k32 := dl.Open(io, "kernel32.dll", dl.Search.System) else return 1
    defer k32.Close(io)
    s_assign := k32.Symbol("AssignProcessToJobObject") else return 127
    unsafe "AssignProcessToJobObject(HANDLE, HANDLE): BOOL" {
        fn_assign := raw.FnFromAddr[fn(uint, uint): i32](raw.Addr(s_assign))
        if fn_assign(job, proc_handle) == 0 {
            return WinLastError(&k32)
        }
        return 0
    }
}

/// WinQueryJob reads JOBOBJECT_EXTENDED_LIMIT_INFORMATION back from job.
export WinQueryJob(a: &Arena, io: Io, job: uint): (ok: bool, err: i64, out_ext_info: []u8) from a {
    buf := a.Slice[u8](144) else return (ok: false, err: 8, out_ext_info: "".AsBytes())
    k32 := dl.Open(
        io,
        "kernel32.dll",
        dl.Search.System,
    ) else return (ok: false, err: 1, out_ext_info: buf[..])
    defer k32.Close(io)
    s_query := k32.Symbol("QueryInformationJobObject") else return (
        ok: false,
        err: 127,
        out_ext_info: buf[..],
    )
    unsafe "QueryInformationJobObject writes 144 bytes into buf" {
        fn_q := raw.FnFromAddr[fn(uint, i32, *u8, u32, *u32): i32](raw.Addr(s_query))
        var ret_len: u32 = 0
        if fn_q(job, 9, raw.DataMut(buf), 144, raw.OfMut(mut ret_len)) == 0 {
            return (ok: false, err: WinLastError(&k32), out_ext_info: buf[..])
        }
        return (ok: true, err: 0, out_ext_info: buf[..])
    }
}

/// WinTerminateJob terminates all processes in job with exit_code.
export WinTerminateJob(io: Io, job: uint, exit_code: u32): i64 {
    k32 := dl.Open(io, "kernel32.dll", dl.Search.System) else return 1
    defer k32.Close(io)
    s_term := k32.Symbol("TerminateJobObject") else return 127
    unsafe "TerminateJobObject(HANDLE, UINT): BOOL" {
        fn_term := raw.FnFromAddr[fn(uint, u32): i32](raw.Addr(s_term))
        if fn_term(job, exit_code) == 0 {
            return WinLastError(&k32)
        }
        return 0
    }
}

/// WinCloseHandle closes a Win32 kernel handle.
export WinCloseHandle(io: Io, handle: uint): bool {
    k32 := dl.Open(io, "kernel32.dll", dl.Search.System) else return false
    defer k32.Close(io)
    s_close := k32.Symbol("CloseHandle") else return false
    unsafe "CloseHandle(HANDLE): BOOL" {
        fn_close := raw.FnFromAddr[fn(uint): i32](raw.Addr(s_close))
        return fn_close(handle) != 0
    }
}

/// WinCurrentProcess returns GetCurrentProcess().
export WinCurrentProcess(io: Io): uint {
    k32 := dl.Open(io, "kernel32.dll", dl.Search.System) else return 0
    defer k32.Close(io)
    s_cur := k32.Symbol("GetCurrentProcess") else return 0
    unsafe "GetCurrentProcess(): HANDLE" {
        fn_cur := raw.FnFromAddr[fn(): uint](raw.Addr(s_cur))
        return fn_cur()
    }
}

/// WinCreateRestrictedToken derives a restricted token from the current process token,
/// optionally assigns S-1-5-12 restricting SID and mandatory integrity_rid, and verifies restriction and integrity RID.
export WinCreateRestrictedToken(
    io: Io,
    flags: u32,
    integrity_rid: u32,
    add_restricted_sid: bool,
): (ok: bool, err: i64, token: uint, is_restricted: bool, actual_rid: u32) {
    no := (ok: false, err: i64(1), token: uint(0), is_restricted: false, actual_rid: u32(0))
    k32 := dl.Open(io, "kernel32.dll", dl.Search.System) else return no
    defer k32.Close(io)
    adv := dl.Open(io, "advapi32.dll", dl.Search.System) else return no
    defer adv.Close(io)

    s_cur := k32.Symbol("GetCurrentProcess") else return no
    s_close := k32.Symbol("CloseHandle") else return no
    s_open_tok := adv.Symbol("OpenProcessToken") else return no
    s_restr := adv.Symbol("CreateRestrictedToken") else return no
    s_is_r := adv.Symbol("IsTokenRestricted") else return no
    s_alloc_sid := adv.Symbol("AllocateAndInitializeSid") else return no
    s_free_sid := adv.Symbol("FreeSid") else return no
    s_len_sid := adv.Symbol("GetLengthSid") else return no
    s_set_tok := adv.Symbol("SetTokenInformation") else return no
    s_get_tok := adv.Symbol("GetTokenInformation") else return no
    s_sub_auth := adv.Symbol("GetSidSubAuthority") else return no

    unsafe "advapi32.dll and kernel32.dll prototypes operate over stack buffers and owned token handles" {
        fn_cur := raw.FnFromAddr[fn(): uint](raw.Addr(s_cur))
        fn_close := raw.FnFromAddr[fn(uint): i32](raw.Addr(s_close))
        fn_open_tok := raw.FnFromAddr[fn(uint, u32, *uint): i32](raw.Addr(s_open_tok))
        fn_restr := raw.FnFromAddr[fn(
            uint,
            u32,
            u32,
            *u8,
            u32,
            *u8,
            u32,
            *u8,
            *uint,
        ): i32](raw.Addr(s_restr))
        fn_is_r := raw.FnFromAddr[fn(uint): i32](raw.Addr(s_is_r))
        fn_alloc_sid := raw.FnFromAddr[fn(
            *u8,
            u8,
            u32,
            u32,
            u32,
            u32,
            u32,
            u32,
            u32,
            u32,
            **u8,
        ): i32](raw.Addr(s_alloc_sid))
        fn_free_sid := raw.FnFromAddr[fn(*u8): *u8](raw.Addr(s_free_sid))
        fn_len_sid := raw.FnFromAddr[fn(*u8): u32](raw.Addr(s_len_sid))
        fn_set_tok := raw.FnFromAddr[fn(uint, i32, *u8, u32): i32](raw.Addr(s_set_tok))
        fn_get_tok := raw.FnFromAddr[fn(uint, i32, *u8, u32, *u32): i32](raw.Addr(s_get_tok))
        fn_sub_auth := raw.FnFromAddr[fn(*u8, u32): *u32](raw.Addr(s_sub_auth))

        var cur_tok: uint = 0
        // MAXIMUM_ALLOWED (0x02000000).
        if fn_open_tok(fn_cur(), 0x02000000, raw.OfMut(mut cur_tok)) == 0 {
            return (
                ok: false,
                err: WinLastError(&k32),
                token: 0,
                is_restricted: false,
                actual_rid: 0,
            )
        }
        defer { _ = fn_close(cur_tok) }

        var new_tok: uint = 0
        n := raw.Null[u8]()
        if add_restricted_sid {
            var restr_auth: [6]u8 = [0, 0, 0, 0, 0, 5]
            var restr_sid := raw.Null[u8]()
            if fn_alloc_sid(
                raw.Data(&restr_auth),
                1,
                12,
                0,
                0,
                0,
                0,
                0,
                0,
                0,
                raw.OfMut(mut restr_sid),
            ) == 0 {
                return (
                    ok: false,
                    err: WinLastError(&k32),
                    token: 0,
                    is_restricted: false,
                    actual_rid: 0,
                )
            }
            var saa: [16]u8 = [0; 16]
            WriteAddr64(mut saa, 0, raw.Addr(restr_sid))
            ok_restr := fn_restr(
                cur_tok,
                flags,
                0,
                n,
                0,
                n,
                1,
                raw.Data(&saa),
                raw.OfMut(mut new_tok),
            )
            _ = fn_free_sid(restr_sid)
            if ok_restr == 0 {
                return (
                    ok: false,
                    err: WinLastError(&k32),
                    token: 0,
                    is_restricted: false,
                    actual_rid: 0,
                )
            }
        } else {
            if fn_restr(cur_tok, flags, 0, n, 0, n, 0, n, raw.OfMut(mut new_tok)) == 0 {
                return (
                    ok: false,
                    err: WinLastError(&k32),
                    token: 0,
                    is_restricted: false,
                    actual_rid: 0,
                )
            }
        }

        if integrity_rid != 0xFFFFFFFF {
            var auth: [6]u8 = [0, 0, 0, 0, 0, 16]
            var sid := raw.Null[u8]()
            if fn_alloc_sid(
                raw.Data(&auth),
                1,
                integrity_rid,
                0,
                0,
                0,
                0,
                0,
                0,
                0,
                raw.OfMut(mut sid),
            ) == 0 {
                e := WinLastError(&k32)
                _ = fn_close(new_tok)
                return (ok: false, err: e, token: 0, is_restricted: false, actual_rid: 0)
            }
            // TOKEN_MANDATORY_LABEL on Win64: Sid ptr (8 bytes) + Attributes (u32=0x20, SE_GROUP_INTEGRITY) + 4 pad,
            // with trailing buffer space up to 16 + GetLengthSid(sid) (max 84 bytes) for SetTokenInformation's length check.
            var tml: [96]u8 = [0; 96]
            WriteAddr64(mut tml, 0, raw.Addr(sid))
            WriteU32LE(mut tml, 8, 0x20)
            info_sz := 16 + fn_len_sid(sid)
            if info_sz <= 16 || info_sz > 96 {
                _ = fn_free_sid(sid)
                _ = fn_close(new_tok)
                return (ok: false, err: 87, token: 0, is_restricted: false, actual_rid: 0)
            }
            ok_set := fn_set_tok(new_tok, 25, raw.Data(&tml), info_sz)
            _ = fn_free_sid(sid)
            if ok_set == 0 {
                e := WinLastError(&k32)
                _ = fn_close(new_tok)
                return (ok: false, err: e, token: 0, is_restricted: false, actual_rid: 0)
            }
        }

        is_r := fn_is_r(new_tok) != 0
        var actual_rid: u32 = integrity_rid
        var qbuf: [128]u8 = [0; 128]
        var qlen: u32 = 0
        if fn_get_tok(new_tok, 25, raw.DataMut(mut qbuf), 128, raw.OfMut(mut qlen)) != 0 {
            sid_addr := ReadAddr64(&qbuf, 0)
            if sid_addr != 0 {
                p_rid := fn_sub_auth(raw.FromAddr[u8](sid_addr), 0)
                if !raw.IsNull(p_rid) {
                    actual_rid = raw.Read(p_rid)
                }
            }
        }
        return (ok: true, err: 0, token: new_tok, is_restricted: is_r, actual_rid)
    }
}

/// WinSetMitigationPolicy invokes SetProcessMitigationPolicy on the current process.
export WinSetMitigationPolicy(io: Io, policy: i32, flags: u64, sz: int): (ok: bool, err: i64) {
    if sz != 4 && sz != 8 {
        return (ok: false, err: 87)
    }
    k32 := dl.Open(io, "kernel32.dll", dl.Search.System) else return (ok: false, err: 1)
    defer k32.Close(io)
    s_set := k32.Symbol("SetProcessMitigationPolicy") else return (ok: false, err: 127)
    unsafe "SetProcessMitigationPolicy(i32, *u8, uint): BOOL" {
        fn_set := raw.FnFromAddr[fn(i32, *u8, uint): i32](raw.Addr(s_set))
        var val := flags
        if fn_set(policy, raw.PtrCast[u64, u8](raw.Of(&val)), Trunc[uint](sz)) == 0 {
            return (ok: false, err: WinLastError(&k32))
        }
        return (ok: true, err: 0)
    }
}

/// WinGetMitigationPolicy invokes GetProcessMitigationPolicy for the current process.
export WinGetMitigationPolicy(io: Io, policy: i32, sz: int): (ok: bool, err: i64, flags: u64) {
    if sz != 4 && sz != 8 {
        return (ok: false, err: 87, flags: 0)
    }
    k32 := dl.Open(io, "kernel32.dll", dl.Search.System) else return (ok: false, err: 1, flags: 0)
    defer k32.Close(io)
    s_cur := k32.Symbol("GetCurrentProcess") else return (ok: false, err: 127, flags: 0)
    s_get := k32.Symbol("GetProcessMitigationPolicy") else return (ok: false, err: 127, flags: 0)
    unsafe "GetProcessMitigationPolicy(HANDLE, i32, *u8, uint): BOOL" {
        fn_cur := raw.FnFromAddr[fn(): uint](raw.Addr(s_cur))
        fn_get := raw.FnFromAddr[fn(uint, i32, *u8, uint): i32](raw.Addr(s_get))
        var val: u64 = 0
        if fn_get(
            fn_cur(),
            policy,
            raw.PtrCast[u64, u8](raw.OfMut(mut val)),
            Trunc[uint](sz),
        ) == 0 {
            return (ok: false, err: WinLastError(&k32), flags: 0)
        }
        return (ok: true, err: 0, flags: val)
    }
}

export MacosSandboxInit(a: &Arena, io: Io, sbpl: str): (code: i64, detail: str) from a {
    _ = a
    _ = io
    _ = sbpl
    return (code: -1, detail: "unsupported")
}

WriteU32LE(dst: mut []u8, off: int, v: u32) {
    dst[off] = Trunc[u8](v & 0xFF)
    dst[off + 1] = Trunc[u8]((v >> 8) & 0xFF)
    dst[off + 2] = Trunc[u8]((v >> 16) & 0xFF)
    dst[off + 3] = Trunc[u8]((v >> 24) & 0xFF)
}

WriteAddr64(dst: mut []u8, off: int, v: uint) {
    for i in 0..8 {
        dst[off + i] = Trunc[u8]((v >> Trunc[uint](i * 8)) & 0xFF)
    }
}

ReadAddr64(src: []u8, off: int): uint {
    var v: uint = 0
    for i in 0..8 {
        v |= uint(src[off + i]) << Trunc[uint](i * 8)
    }
    return v
}
