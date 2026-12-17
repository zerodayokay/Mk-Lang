// Why: execute macOS Seatbelt (sandbox_init / sandbox_free_error) through
// libSystem.B.dylib via std.dl, while matching sandbox.plat's cross-OS
// signatures for Linux and Windows stubs.
//
// What: MacosSandboxInit plus Linux and Windows stub implementations.
//
// How: opens /usr/lib/libSystem.B.dylib, resolves sandbox_init and
// sandbox_free_error, passes a NUL-terminated SBPL buffer, and frees any
// returned error string before returning.

import std.dl
import std.raw

const SeatbeltMaxErrBytes: int = 512

/// MacosSandboxInit installs a compiled SBPL profile on the current macOS process.
export MacosSandboxInit(a: &Arena, io: Io, sbpl: str): (code: i64, detail: str) from a {
    sb := sbpl.AsBytes()
    c_sbpl := a.Slice[u8](sb.Len() + 1) else return (code: -12, detail: "oom")
    (mut c_sbpl[0..sb.Len()]).CopyFrom(sb)
    c_sbpl[sb.Len()] = 0

    lib := dl.Open(io, "/usr/lib/libSystem.B.dylib", dl.Search.Path) else return (
        code: -1,
        detail: "dlopen libSystem failed",
    )
    defer lib.Close(io)

    s_init := lib.Symbol("sandbox_init") else return (code: -1, detail: "dlsym sandbox_init failed")
    s_free := lib.Symbol("sandbox_free_error") else return (
        code: -1,
        detail: "dlsym sandbox_free_error failed",
    )

    var err_ptr := raw.Null[u8]()
    var rc: i32 = -1
    var detail := ""
    unsafe "sandbox_init(const char *profile, uint64_t flags, char **errorbuf) and sandbox_free_error(char *errorbuf) in libSystem.B.dylib" {
        fn_init := raw.FnFromAddr[fn(*u8, u64, **u8): i32](raw.Addr(s_init))
        fn_free := raw.FnFromAddr[fn(*u8)](raw.Addr(s_free))
        rc = fn_init(raw.Data(c_sbpl[..]), 0, raw.OfMut(mut err_ptr))
        if !raw.IsNull(err_ptr) {
            var n := 0
            for n < SeatbeltMaxErrBytes {
                b := raw.Read[u8](raw.FromAddr[u8](raw.Addr(err_ptr) + Trunc[uint](n)))
                if b == 0 {
                    break
                }
                n += 1
            }
            if n > 0 {
                dst := a.Slice[u8](n) else {
                    fn_free(err_ptr)
                    return (code: i64(rc), detail: "oom")
                }
                raw.Copy[u8](raw.DataMut(mut dst[..]), err_ptr, n)
                detail = str.From(dst[..]) else { "" }
            }
            fn_free(err_ptr)
        }
    }
    return (code: i64(rc), detail)
}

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
