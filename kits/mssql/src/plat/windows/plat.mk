// Why: SQL Server on Windows commonly uses Named Pipes (such as local Express
// `\\.\pipe\MSSQL$SQLEXPRESS\sql\query`) and Windows Integrated Authentication
// (SSPI Negotiate/NTLM/Kerberos) without requiring any C toolchain or static
// link libraries.
//
// What: DialPipe (overlapped Win32 named pipe wrapped as net.Conn), SspiSession
// (SspiInit, Step, Close), and SspiError/SspiErr/SspiNotSupported.
//
// How: dynamically loads kernel32.dll and secur32.dll via std.dl, runs blocking
// Win32 overlapped I/O and SSPI calls on runtime.Blocking pool threads off M:N
// carriers, and cancels pending overlapped I/O per-operation via SetEvent +
// CancelIoEx(&ov) + GetOverlappedResult so concurrent Read/WriteAll never interfere.

import std.atomic
import std.dl
import std.net
import std.raw
import std.runtime
import std.sync
import std.text
import std.time

/// SSPI security API failure carrying the Win32 SECURITY_STATUS code and step name.
export error SspiErr(status: i32, step: str)

/// Platform does not support Windows SSPI authentication.
export error SspiNotSupported

/// Error union returned by SspiInit and SspiSession.Step.
export type SspiError = SspiErr | SspiNotSupported | Canceled | OutOfMemory

// Win32 file/pipe constants.
const GenericReadWrite: u32 = 0xC000_0000
const OpenExisting: u32 = 3
const FileFlagOverlapped: u32 = 0x4000_0000
const InvalidHandleValue: uint = 0xFFFF_FFFF_FFFF_FFFF
const ErrFileNotFound: u32 = 2
const ErrBrokenPipe: u32 = 109
const ErrInvalidName: u32 = 123
const ErrPipeBusy: u32 = 231
const ErrNoData: u32 = 232
const ErrPipeNotConnected: u32 = 233
const ErrMoreData: u32 = 234
const ErrOperationAborted: u32 = 995
const ErrIoPending: u32 = 997
const WaitObject0: u32 = 0
const WaitInfinite: u32 = 0xFFFF_FFFF
const PipeChunkMax: int = 1_048_576

// Win32 SSPI constants.
const SecPkgCredOutbound: u32 = 2
const SecBufferVersion: u32 = 0
const SecBufferToken: u32 = 2
const SecurityNetworkDrep: u32 = 0
const SecWinntAuthIdentityUnicode: u32 = 2
const IscReqFlags: u32 = 0x0000_090E // ALLOCATE_MEMORY | CONNECTION | MUTUAL_AUTH | REPLAY | SEQUENCE
const SecEOk: i32 = 0
const SecIContinueNeeded: i32 = 0x0009_0312
const SecICompleteNeeded: i32 = 0x0009_0313
const SecICompleteAndContinue: i32 = 0x0009_0314

// Cached kernel32.dll entry-point addresses (kernel32 stays loaded for process life).
struct KernelFns {
    loaded: bool
    create_file: uint
    wait_pipe: uint
    set_pipe_state: uint
    create_event: uint
    set_event: uint
    reset_event: uint
    read_file: uint
    write_file: uint
    get_ov: uint
    wait_multi: uint
    cancel_io_ex: uint
    close_handle: uint
    get_last_err: uint
}

var KernelCache: Mutex[KernelFns] = Mutex[KernelFns].New(Zero[KernelFns]())

LoadKernelFns(io: Io): net.Error!KernelFns {
    var g := try KernelCache.Lock(io)
    defer g.Unlock()
    if g.Ref().loaded {
        return *g.Ref()
    }
    k32 := dl.Open(io, "kernel32.dll", dl.Search.System) else fail net.Unsupported
    s_create_file := k32.Symbol("CreateFileW") else {
        k32.Close(io)
        fail net.Unsupported
    }
    s_wait_pipe := k32.Symbol("WaitNamedPipeW") else {
        k32.Close(io)
        fail net.Unsupported
    }
    s_set_pipe := k32.Symbol("SetNamedPipeHandleState") else {
        k32.Close(io)
        fail net.Unsupported
    }
    s_create_ev := k32.Symbol("CreateEventW") else {
        k32.Close(io)
        fail net.Unsupported
    }
    s_set_ev := k32.Symbol("SetEvent") else {
        k32.Close(io)
        fail net.Unsupported
    }
    s_reset_ev := k32.Symbol("ResetEvent") else {
        k32.Close(io)
        fail net.Unsupported
    }
    s_read := k32.Symbol("ReadFile") else {
        k32.Close(io)
        fail net.Unsupported
    }
    s_write := k32.Symbol("WriteFile") else {
        k32.Close(io)
        fail net.Unsupported
    }
    s_get_ov := k32.Symbol("GetOverlappedResult") else {
        k32.Close(io)
        fail net.Unsupported
    }
    s_wait_m := k32.Symbol("WaitForMultipleObjects") else {
        k32.Close(io)
        fail net.Unsupported
    }
    s_cancel := k32.Symbol("CancelIoEx") else {
        k32.Close(io)
        fail net.Unsupported
    }
    s_close := k32.Symbol("CloseHandle") else {
        k32.Close(io)
        fail net.Unsupported
    }
    s_lasterr := k32.Symbol("GetLastError") else {
        k32.Close(io)
        fail net.Unsupported
    }
    fns := KernelFns(
        loaded: true,
        create_file: raw.Addr(s_create_file),
        wait_pipe: raw.Addr(s_wait_pipe),
        set_pipe_state: raw.Addr(s_set_pipe),
        create_event: raw.Addr(s_create_ev),
        set_event: raw.Addr(s_set_ev),
        reset_event: raw.Addr(s_reset_ev),
        read_file: raw.Addr(s_read),
        write_file: raw.Addr(s_write),
        get_ov: raw.Addr(s_get_ov),
        wait_multi: raw.Addr(s_wait_m),
        cancel_io_ex: raw.Addr(s_cancel),
        close_handle: raw.Addr(s_close),
        get_last_err: raw.Addr(s_lasterr),
    )
    // Detach once for process lifetime so WinPipeTransport.Abandon (which has no Io)
    // can safely call CloseHandle with zero per-connection DLL refcount growth.
    k32.Detach()
    *g.Mut() = fns
    return fns
}

WinClose(fns: &KernelFns, handle: uint) {
    if handle == 0 || handle == InvalidHandleValue {
        return
    }
    unsafe "CloseHandle(HANDLE): BOOL" {
        f := raw.FnFromAddr[fn(uint): i32](fns.close_handle)
        _ = f(handle)
    }
}

WinSetEvent(fn_set_event: uint, ev: uint) {
    if ev == 0 {
        return
    }
    unsafe "SetEvent(HANDLE): BOOL" {
        f := raw.FnFromAddr[fn(uint): i32](fn_set_event)
        _ = f(ev)
    }
}

WinResetEvent(fn_reset_event: uint, ev: uint) {
    if ev == 0 {
        return
    }
    unsafe "ResetEvent(HANDLE): BOOL" {
        f := raw.FnFromAddr[fn(uint): i32](fn_reset_event)
        _ = f(ev)
    }
}

WinCreateManualEvent(fns: &KernelFns): uint {
    unsafe "CreateEventW(NULL, TRUE, FALSE, NULL): HANDLE" {
        f := raw.FnFromAddr[fn(*u8, i32, i32, *u16): uint](fns.create_event)
        return f(raw.Null[u8](), 1, 0, raw.Null[u16]())
    }
}

struct PipeDialArgs {
    fns: KernelFns
    name_addr: uint
    wait_ms: u32
    handle: uint
    err: u32
}

PipeDialAttemptJob(args: PipeDialArgs): PipeDialArgs {
    var out := args
    unsafe "CreateFileW / WaitNamedPipeW / SetNamedPipeHandleState on live UTF-16LE NUL-terminated pipe name" {
        fn_create := raw.FnFromAddr[fn(
            *u16,
            u32,
            u32,
            *u8,
            u32,
            u32,
            uint,
        ): uint](out.fns.create_file)
        fn_wait := raw.FnFromAddr[fn(*u16, u32): i32](out.fns.wait_pipe)
        fn_set := raw.FnFromAddr[fn(uint, *u32, *u32, *u32): i32](out.fns.set_pipe_state)
        fn_err := raw.FnFromAddr[fn(): u32](out.fns.get_last_err)
        name_ptr := raw.FromAddr[u16](out.name_addr)

        h := fn_create(
            name_ptr,
            GenericReadWrite,
            0,
            raw.Null[u8](),
            OpenExisting,
            FileFlagOverlapped,
            0,
        )
        if h != InvalidHandleValue {
            var mode: u32 = 0 // PIPE_READMODE_BYTE | PIPE_WAIT
            _ = fn_set(h, raw.OfMut(mut mode), raw.Null[u32](), raw.Null[u32]())
            out.handle = h
            out.err = 0
            return out
        }
        e := fn_err()
        if e == ErrPipeBusy && out.wait_ms > 0 {
            _ = fn_wait(name_ptr, out.wait_ms)
        }
        out.handle = 0
        out.err = e
        return out
    }
}

// Overlapped transport over a Win32 Named Pipe implementing net.Transport.
linear struct WinPipeTransport {
    pipe: uint
    read_ev: uint
    write_ev: uint
    rshut_ev: uint
    wshut_ev: uint
    rcancel_ev: uint
    wcancel_ev: uint
    rshut: atomic.AtomicBool
    wshut: atomic.AtomicBool
    fns: KernelFns
}

// Job result status codes for PipeReadJob and PipeWriteJob.
const IoOk: u8 = 0
const IoEof: u8 = 1
const IoCanceled: u8 = 2
const IoClosed: u8 = 3
const IoReset: u8 = 4
const IoOsErr: u8 = 5

struct PipeIoArgs {
    fns: KernelFns
    pipe: uint
    io_ev: uint
    shut_ev: uint
    cancel_ev: uint
    buf_addr: uint
    want: u32
    is_write: bool
    got: u32
    status: u8
    os_err: u32
}

PipeIoJob(args: PipeIoArgs): PipeIoArgs {
    var out := args
    unsafe "overlapped ReadFile/WriteFile + WaitForMultipleObjects + CancelIoEx(&ov) + GetOverlappedResult" {
        fn_reset := raw.FnFromAddr[fn(uint): i32](out.fns.reset_event)
        fn_read := raw.FnFromAddr[fn(uint, *u8, u32, *u32, *u8): i32](out.fns.read_file)
        fn_write := raw.FnFromAddr[fn(uint, *u8, u32, *u32, *u8): i32](out.fns.write_file)
        fn_get_ov := raw.FnFromAddr[fn(uint, *u8, *u32, i32): i32](out.fns.get_ov)
        fn_wait := raw.FnFromAddr[fn(u32, *uint, i32, u32): u32](out.fns.wait_multi)
        fn_cancel := raw.FnFromAddr[fn(uint, *u8): i32](out.fns.cancel_io_ex)
        fn_err := raw.FnFromAddr[fn(): u32](out.fns.get_last_err)

        // Check shut/cancel events before issuing I/O to avoid losing an early signal.
        var pre: [2]uint = [out.shut_ev, out.cancel_ev]
        pre_r := fn_wait(2, raw.Data(&pre), 0, 0)
        if pre_r == WaitObject0 {
            out.status = if out.is_write { IoClosed } else { IoEof }
            return out
        }
        if pre_r == WaitObject0 + 1 {
            out.status = IoCanceled
            return out
        }

        _ = fn_reset(out.io_ev)
        var ov: [4]u64 = [0, 0, 0, Cast[u64](out.io_ev)]
        ov_ptr := raw.PtrCast[u64, u8](raw.DataMut(mut ov))
        buf_ptr := raw.FromAddr[u8](out.buf_addr)
        var n: u32 = 0

        ok := if out.is_write {
            fn_write(out.pipe, buf_ptr, out.want, raw.Null[u32](), ov_ptr)
        } else {
            fn_read(out.pipe, buf_ptr, out.want, raw.Null[u32](), ov_ptr)
        }
        if ok != 0 {
            if fn_get_ov(out.pipe, ov_ptr, raw.OfMut(mut n), 1) != 0 {
                out.got = n
                out.status = IoOk
                return out
            }
            e_ok := fn_err()
            if !out.is_write && e_ok == ErrMoreData {
                out.got = n
                out.status = IoOk
                return out
            }
            out.status = IoOsErr
            out.os_err = e_ok
            return out
        }

        e := fn_err()
        if !out.is_write && e == ErrMoreData {
            _ = fn_get_ov(out.pipe, ov_ptr, raw.OfMut(mut n), 1)
            out.got = n
            out.status = IoOk
            return out
        }
        if e == ErrIoPending {
            var hs: [3]uint = [out.io_ev, out.shut_ev, out.cancel_ev]
            w := fn_wait(3, raw.Data(&hs), 0, WaitInfinite)
            if w == WaitObject0 {
                if fn_get_ov(out.pipe, ov_ptr, raw.OfMut(mut n), 1) != 0 {
                    out.got = n
                    out.status = IoOk
                    return out
                }
                e2 := fn_err()
                if !out.is_write && e2 == ErrMoreData {
                    out.got = n
                    out.status = IoOk
                    return out
                }
                if e2 == ErrBrokenPipe || e2 == ErrPipeNotConnected || e2 == ErrNoData {
                    out.status = if out.is_write { IoReset } else { IoEof }
                    out.os_err = e2
                    return out
                }
                if e2 == ErrOperationAborted {
                    out.status = IoCanceled
                    return out
                }
                out.status = IoOsErr
                out.os_err = e2
                return out
            }
            // Shutdown or cancel fired: cancel THIS overlapped IRP and wait for kernel retirement.
            _ = fn_cancel(out.pipe, ov_ptr)
            if fn_get_ov(out.pipe, ov_ptr, raw.OfMut(mut n), 1) != 0 && n > 0 {
                out.got = n
                out.status = IoOk
                return out
            }
            e3 := fn_err()
            if !out.is_write && e3 == ErrMoreData && n > 0 {
                out.got = n
                out.status = IoOk
                return out
            }
            if w == WaitObject0 + 1 {
                out.status = if out.is_write { IoClosed } else { IoEof }
            } else {
                out.status = IoCanceled
            }
            return out
        }

        if e == ErrBrokenPipe || e == ErrPipeNotConnected || e == ErrNoData {
            out.status = if out.is_write { IoReset } else { IoEof }
            out.os_err = e
            return out
        }
        if e == ErrOperationAborted {
            out.status = IoCanceled
            return out
        }
        out.status = IoOsErr
        out.os_err = e
        return out
    }
}

PipeCancelWatcher(
    io: Io,
    done: &atomic.AtomicBool,
    wake: &sync.Notify,
    fn_set_event: uint,
    cancel_ev: uint,
) {
    for !done.Load() {
        wake.Wait(io) else {
            if !done.Load() {
                WinSetEvent(fn_set_event, cancel_ev)
            }
            return
        }
    }
}

RunPipeOp(io: Io, args: PipeIoArgs): net.Error!PipeIoArgs {
    io.Sleep(time.Nanos(0)) else fail Canceled
    WinResetEvent(args.fns.reset_event, args.cancel_ev)
    done := atomic.AtomicBool.New(false)
    wake := sync.Notify.New()
    var res := args
    scope s := io.Scope() {
        s.go PipeCancelWatcher(io, &done, &wake, args.fns.set_event, args.cancel_ev)
        r := runtime.Blocking(io.NoCancel(), args, PipeIoJob) else {
            done.Store(true)
            wake.NotifyOne()
            fail Canceled
        }
        res = r
        done.Store(true)
        wake.NotifyOne()
    }
    return res
}

impl net.Transport for WinPipeTransport {
    Read(&self, io: Io, buf: mut []u8): net.Error!int {
        if buf.Len() == 0 {
            io.Sleep(time.Nanos(0)) else fail Canceled
            return 0
        }
        if self.rshut.Load() {
            return 0
        }
        want := if buf.Len() > PipeChunkMax { PipeChunkMax } else { buf.Len() }
        var buf_addr: uint = 0
        unsafe "buf lives across RunPipeOp until kernel IRP is retired" {
            buf_addr = raw.Addr(raw.DataMut(buf))
        }
        args := PipeIoArgs(
            fns: self.fns,
            pipe: self.pipe,
            io_ev: self.read_ev,
            shut_ev: self.rshut_ev,
            cancel_ev: self.rcancel_ev,
            buf_addr,
            want: Trunc[u32](want),
            is_write: false,
            got: 0,
            status: 0,
            os_err: 0,
        )
        res := try RunPipeOp(io, args)
        if res.status == IoOk {
            return int(res.got)
        }
        if res.status == IoEof {
            return 0
        }
        if res.status == IoCanceled {
            fail Canceled
        }
        if res.status == IoReset {
            fail net.Reset
        }
        fail net.Os(code: i64(res.os_err))
    }

    WriteAll(&self, io: Io, data: []u8): net.Error!void {
        if data.Len() == 0 {
            io.Sleep(time.Nanos(0)) else fail Canceled
            return
        }
        var off := 0
        for off < data.Len() {
            if self.wshut.Load() {
                fail Closed
            }
            rem := data.Len() - off
            chunk := if rem > PipeChunkMax { PipeChunkMax } else { rem }
            var buf_addr: uint = 0
            unsafe "data[off..] lives across RunPipeOp until kernel IRP is retired" {
                buf_addr = raw.Addr(raw.Data(data[off..off + chunk]))
            }
            args := PipeIoArgs(
                fns: self.fns,
                pipe: self.pipe,
                io_ev: self.write_ev,
                shut_ev: self.wshut_ev,
                cancel_ev: self.wcancel_ev,
                buf_addr,
                want: Trunc[u32](chunk),
                is_write: true,
                got: 0,
                status: 0,
                os_err: 0,
            )
            res := try RunPipeOp(io, args)
            if res.status == IoOk {
                if res.got == 0 {
                    fail net.Os(code: 0)
                }
                off += int(res.got)
                continue
            }
            if res.status == IoClosed {
                fail Closed
            }
            if res.status == IoCanceled {
                fail Canceled
            }
            if res.status == IoReset {
                fail net.Reset
            }
            fail net.Os(code: i64(res.os_err))
        }
    }

    Shutdown(&self, io: Io, how: net.Shutdown): net.Error!void {
        io.Sleep(time.Nanos(0)) else fail Canceled
        match how {
            .Read {
                self.rshut.Store(true)
                WinSetEvent(self.fns.set_event, self.rshut_ev)
            }
            .Write {
                self.wshut.Store(true)
                WinSetEvent(self.fns.set_event, self.wshut_ev)
            }
            .Both {
                self.rshut.Store(true)
                self.wshut.Store(true)
                WinSetEvent(self.fns.set_event, self.rshut_ev)
                WinSetEvent(self.fns.set_event, self.wshut_ev)
            }
            _ {}
        }
    }

    PeerAddr(&self): ?net.Addr {
        return none
    }

    Close(&self, io: Io): net.Error!void {
        self.rshut.Store(true)
        self.wshut.Store(true)
        WinSetEvent(self.fns.set_event, self.rshut_ev)
        WinSetEvent(self.fns.set_event, self.wshut_ev)
    }

    Abandon(self) {
        WinPipeTransport(
            pipe,
            read_ev,
            write_ev,
            rshut_ev,
            wshut_ev,
            rcancel_ev,
            wcancel_ev,
            fns,
            ..
        ) := self
        WinClose(&fns, pipe)
        WinClose(&fns, read_ev)
        WinClose(&fns, write_ev)
        WinClose(&fns, rshut_ev)
        WinClose(&fns, wshut_ev)
        WinClose(&fns, rcancel_ev)
        WinClose(&fns, wcancel_ev)
    }
}

/// Opens a Windows Named Pipe (e.g. `\\.\pipe\MSSQL$SQLEXPRESS\sql\query`)
/// in overlapped byte-stream mode and boxes it as a net.Conn on h.
export DialPipe(h: &Heap, io: Io, pipe_name: str): net.Error!net.Conn from h {
    if pipe_name.Len() == 0 {
        fail net.InvalidAddress
    }
    fns := try LoadKernelFns(io)
    var a := try Arena.New(h)
    defer a.Free()
    w := try text.ToUtf16(&a, pipe_name)
    wbuf := try a.Slice[u16](w.Len() + 1)
    (mut wbuf[0..w.Len()]).CopyFrom(w)
    wbuf[w.Len()] = 0
    var name_addr: uint = 0
    unsafe "wbuf is NUL-terminated UTF-16LE live until PipeDialAttemptJob returns" {
        name_addr = raw.Addr(raw.Data(wbuf[..]))
    }
    // Retry busy pipes with 100ms WaitNamedPipeW slices and check io cancellation
    // between every slice so cancel/connect_timeout aborts dialing promptly.
    var dial_handle: uint = 0
    var dial_err: u32 = 0
    for attempt in 0..40 {
        wait_ms: u32 = if attempt < 39 { 100 } else { 0 }
        dial_res := try runtime.Blocking(
            io,
            PipeDialArgs(fns, name_addr, wait_ms, handle: 0, err: 0),
            PipeDialAttemptJob,
        )
        if dial_res.handle != 0 {
            io.Sleep(time.Nanos(0)) else {
                WinClose(&fns, dial_res.handle)
                fail Canceled
            }
            dial_handle = dial_res.handle
            break
        }
        dial_err = dial_res.err
        if dial_err == ErrPipeBusy && attempt < 39 {
            continue
        }
        break
    }
    if dial_handle == 0 {
        if dial_err == ErrFileNotFound {
            fail net.Refused
        }
        if dial_err == ErrInvalidName {
            fail net.InvalidAddress
        }
        fail net.Os(code: i64(dial_err))
    }

    read_ev := WinCreateManualEvent(&fns)
    write_ev := WinCreateManualEvent(&fns)
    rshut_ev := WinCreateManualEvent(&fns)
    wshut_ev := WinCreateManualEvent(&fns)
    rcancel_ev := WinCreateManualEvent(&fns)
    wcancel_ev := WinCreateManualEvent(&fns)
    if read_ev == 0 || write_ev == 0 || rshut_ev == 0 || wshut_ev == 0 || rcancel_ev == 0 || wcancel_ev == 0 {
        WinClose(&fns, dial_handle)
        WinClose(&fns, read_ev)
        WinClose(&fns, write_ev)
        WinClose(&fns, rshut_ev)
        WinClose(&fns, wshut_ev)
        WinClose(&fns, rcancel_ev)
        WinClose(&fns, wcancel_ev)
        fail net.Os(code: 8)
    }

    slot := net.ReserveConn[WinPipeTransport](h) else e {
        WinClose(&fns, dial_handle)
        WinClose(&fns, read_ev)
        WinClose(&fns, write_ev)
        WinClose(&fns, rshut_ev)
        WinClose(&fns, wshut_ev)
        WinClose(&fns, rcancel_ev)
        WinClose(&fns, wcancel_ev)
        fail e
    }
    return slot.Fill(WinPipeTransport(
        pipe: dial_handle,
        read_ev,
        write_ev,
        rshut_ev,
        wshut_ev,
        rcancel_ev,
        wcancel_ev,
        rshut: atomic.AtomicBool.New(false),
        wshut: atomic.AtomicBool.New(false),
        fns,
    ))
}

/// Active Windows SSPI Negotiate/NTLM authentication context. Linear: end with Close.
export linear struct SspiSession {
    sec: dl.Library
    fn_init: uint
    fn_complete: uint
    fn_del_ctx: uint
    fn_free_cred: uint
    fn_free_buf: uint
    cred: [2]u64
    ctxt: [2]u64
    has_cred: bool
    has_ctxt: bool
}

struct SspiStepArgs {
    fn_init: uint
    fn_complete: uint
    cred_addr: uint
    has_ctxt: bool
    ctxt_addr: uint
    spn_addr: uint
    in_ptr: uint
    in_len: u32
    out_buf_addr: uint
    out_len: u32
    status: i32
    step_failed_complete: bool
}

SspiStepJob(args: SspiStepArgs): SspiStepArgs {
    var out := args
    unsafe "InitializeSecurityContextW and optional CompleteAuthToken over live SecHandle/SecBufferDesc" {
        fn_isc := raw.FnFromAddr[fn(
            *u64,
            *u64,
            *u16,
            u32,
            u32,
            u32,
            *u64,
            u32,
            *u64,
            *u64,
            *u32,
            *i64,
        ): i32](out.fn_init)

        cred_ptr := raw.FromAddr[u64](out.cred_addr)
        ctxt_ptr := raw.FromAddr[u64](out.ctxt_addr)
        prev_ctxt := if out.has_ctxt { ctxt_ptr } else { raw.Null[u64]() }
        spn_ptr := if out.spn_addr != 0 { raw.FromAddr[u16](out.spn_addr) } else { raw.Null[u16]() }

        // Input SecBuffer (16B) + SecBufferDesc (16B) when server_token is present.
        var in_buf: [2]u64 = [
            u64(out.in_len) | (u64(SecBufferToken) << 32),
            Cast[u64](out.in_ptr),
        ]
        var in_desc: [2]u64 = [
            u64(SecBufferVersion) | (u64(1) << 32),
            Cast[u64](raw.Addr(raw.Data(&in_buf))),
        ]
        p_in := if out.in_ptr != 0 { raw.Data(&in_desc) } else { raw.Null[u64]() }

        // Output SecBuffer (16B) + SecBufferDesc (16B) with ISC_REQ_ALLOCATE_MEMORY.
        var out_buf: [2]u64 = [
            u64(0) | (u64(SecBufferToken) << 32),
            0,
        ]
        var out_desc: [2]u64 = [
            u64(SecBufferVersion) | (u64(1) << 32),
            Cast[u64](raw.Addr(raw.DataMut(mut out_buf))),
        ]
        var attrs: u32 = 0
        var expiry: i64 = 0

        st := fn_isc(
            cred_ptr,
            prev_ctxt,
            spn_ptr,
            IscReqFlags,
            0,
            SecurityNetworkDrep,
            p_in,
            0,
            ctxt_ptr,
            raw.DataMut(mut out_desc),
            raw.OfMut(mut attrs),
            raw.OfMut(mut expiry),
        )
        out.status = st
        out.out_len = Trunc[u32](out_buf[0] & 0xFFFF_FFFF)
        out.out_buf_addr = Trunc[uint](out_buf[1])
        if st >= 0 {
            out.has_ctxt = true
        }

        if st == SecICompleteNeeded || st == SecICompleteAndContinue {
            if out.fn_complete != 0 {
                fn_comp := raw.FnFromAddr[fn(*u64, *u64): i32](out.fn_complete)
                cst := fn_comp(ctxt_ptr, raw.DataMut(mut out_desc))
                if cst < 0 {
                    out.status = cst
                    out.step_failed_complete = true
                }
            }
        }
    }
    return out
}

FreeSspiContextBuf(fn_free_buf: uint, addr: uint) {
    if addr == 0 || fn_free_buf == 0 {
        return
    }
    unsafe "FreeContextBuffer(PVOID): SECURITY_STATUS" {
        f := raw.FnFromAddr[fn(*u8): i32](fn_free_buf)
        _ = f(raw.FromAddr[u8](addr))
    }
}

CopySspiToken(a: &Arena, fn_free_buf: uint, addr: uint, len: u32): OutOfMemory![]u8 from a {
    if addr == 0 || len == 0 {
        FreeSspiContextBuf(fn_free_buf, addr)
        empty := try a.Slice[u8](0)
        return empty[..]
    }
    dst := a.Slice[u8](int(len)) else e {
        FreeSspiContextBuf(fn_free_buf, addr)
        fail e
    }
    unsafe "copy SSPI-allocated output token then immediately release via FreeContextBuffer" {
        src := raw.Slice(raw.FromAddr[u8](addr), int(len))
        dst.CopyFrom(src)
    }
    FreeSspiContextBuf(fn_free_buf, addr)
    return dst[..]
}

// Encodes s as NUL-terminated UTF-16LE directly into one mutable slice in a
// (no intermediate copy in a, so sensitive buffers like passwords can be wiped in place).
EncodeUtf16ZMut(a: &Arena, s: str): OutOfMemory!mut []u16 from a {
    b := s.AsBytes()
    var units := b.Len()
    for x in b {
        if (x & 0xC0) == 0x80 {
            units -= 1
        } else if x >= 0xF0 {
            units += 1
        }
    }
    out := try a.Slice[u16](units + 1)
    var i := 0
    var o := 0
    for i < b.Len() {
        c0 := u32(b[i])
        if c0 < 0x80 {
            out[o] = Trunc[u16](c0)
            o += 1
            i += 1
        } else if c0 < 0xE0 {
            cp := ((c0 & 0x1F) << 6) | u32(b[i + 1] & 0x3F)
            out[o] = Trunc[u16](cp)
            o += 1
            i += 2
        } else if c0 < 0xF0 {
            cp := ((c0 & 0x0F) << 12) | (u32(b[i + 1] & 0x3F) << 6) | u32(b[i + 2] & 0x3F)
            out[o] = Trunc[u16](cp)
            o += 1
            i += 3
        } else {
            cp := ((c0 & 0x07) << 18) | (u32(b[i + 1] & 0x3F) << 12) | (u32(b[i + 2] & 0x3F) << 6) | u32(b[i + 3] & 0x3F)
            v := cp - 0x10000
            out[o] = Trunc[u16](0xD800 | (v >> 10))
            out[o + 1] = Trunc[u16](0xDC00 | (v & 0x3FF))
            o += 2
            i += 4
        }
    }
    out[o] = 0
    return out
}

ToUtf16Z(a: &Arena, s: str): OutOfMemory![]u16 from a {
    out := try EncodeUtf16ZMut(a, s)
    return out[..]
}

/// Initializes a Windows SSPI Negotiate/NTLM outbound credential and generates
/// the first client token to embed in LOGIN7.
export SspiInit(
    a: &Arena,
    io: Io,
    spn: str,
    domain: str,
    user: str,
    password: str,
    use_creds: bool,
): SspiError!(session: SspiSession, token: []u8, done: bool) from a {
    sec := dl.Open(io, "secur32.dll", dl.Search.System) else fail SspiNotSupported
    s_acq := sec.Symbol("AcquireCredentialsHandleW") else {
        sec.Close(io)
        fail SspiNotSupported
    }
    s_init := sec.Symbol("InitializeSecurityContextW") else {
        sec.Close(io)
        fail SspiNotSupported
    }
    s_comp := sec.Symbol("CompleteAuthToken") else {
        sec.Close(io)
        fail SspiNotSupported
    }
    s_del := sec.Symbol("DeleteSecurityContext") else {
        sec.Close(io)
        fail SspiNotSupported
    }
    s_fcred := sec.Symbol("FreeCredentialsHandle") else {
        sec.Close(io)
        fail SspiNotSupported
    }
    s_fbuf := sec.Symbol("FreeContextBuffer") else {
        sec.Close(io)
        fail SspiNotSupported
    }

    var scratch := a.Sub() else e {
        sec.Close(io)
        fail e
    }
    defer scratch.Free()

    pkg_w := ToUtf16Z(&scratch, "Negotiate") else e {
        sec.Close(io)
        fail e
    }
    var auth_id: [6]u64 = [0; 6]
    var p_auth := raw.Null[u8]()
    var pass_w := scratch.Slice[u16](0) else e {
        sec.Close(io)
        fail e
    }
    if use_creds {
        u_w := ToUtf16Z(&scratch, user) else e {
            sec.Close(io)
            fail e
        }
        d_w := ToUtf16Z(&scratch, domain) else e {
            sec.Close(io)
            fail e
        }
        pass_w = EncodeUtf16ZMut(&scratch, password) else e {
            sec.Close(io)
            fail e
        }
        // SEC_WINNT_AUTH_IDENTITY_W (Win64 LLP64, 48 bytes, 8-byte aligned):
        //  0: User*         8: UserLength (u32)   12: pad
        // 16: Domain*      24: DomainLength (u32) 28: pad
        // 32: Password*    40: PasswordLength     44: Flags (UNICODE = 2)
        unsafe "populate SEC_WINNT_AUTH_IDENTITY_W pointers to scratch UTF-16 buffers" {
            if user.Len() > 0 {
                auth_id[0] = Cast[u64](raw.Addr(raw.Data(u_w)))
                auth_id[1] = Cast[u64](u_w.Len() - 1)
            }
            if domain.Len() > 0 {
                auth_id[2] = Cast[u64](raw.Addr(raw.Data(d_w)))
                auth_id[3] = Cast[u64](d_w.Len() - 1)
            }
            if password.Len() > 0 {
                auth_id[4] = Cast[u64](raw.Addr(raw.Data(pass_w[..])))
            }
            auth_id[5] = Cast[u64](if password.Len() > 0 { pass_w.Len() - 1 } else { 0 }) | (u64(SecWinntAuthIdentityUnicode) << 32)
            p_auth = raw.PtrCast[u64, u8](raw.Data(&auth_id))
        }
    }

    var cred: [2]u64 = [0, 0]
    var expiry: i64 = 0
    var acq_st: i32 = 0
    unsafe "AcquireCredentialsHandleW over live Negotiate package name and optional SEC_WINNT_AUTH_IDENTITY_W" {
        fn_acq := raw.FnFromAddr[fn(
            *u16,
            *u16,
            u32,
            *u8,
            *u8,
            *u8,
            *u8,
            *u64,
            *i64,
        ): i32](raw.Addr(s_acq))
        acq_st = fn_acq(
            raw.Null[u16](),
            raw.Data(pkg_w),
            SecPkgCredOutbound,
            raw.Null[u8](),
            p_auth,
            raw.Null[u8](),
            raw.Null[u8](),
            raw.DataMut(mut cred),
            raw.OfMut(mut expiry),
        )
    }
    if pass_w.Len() > 0 {
        for i in 0..pass_w.Len() {
            pass_w[i] = 0
        }
    }
    if acq_st < 0 {
        sec.Close(io)
        fail SspiErr(status: acq_st, step: "AcquireCredentialsHandleW")
    }

    var sess := SspiSession(
        sec,
        fn_init: raw.Addr(s_init),
        fn_complete: raw.Addr(s_comp),
        fn_del_ctx: raw.Addr(s_del),
        fn_free_cred: raw.Addr(s_fcred),
        fn_free_buf: raw.Addr(s_fbuf),
        cred,
        ctxt: [0, 0],
        has_cred: true,
        has_ctxt: false,
    )
    step := sess.Step(a, io, spn, b"") else e {
        sess.Close(io)
        fail e
    }
    return (session: sess, token: step.token, done: step.done)
}

/// Advances the SSPI handshake with an optional server challenge token from a
/// TDS SSPI (0xED) token, returning the next client token bytes allocated in a.
export SspiSession.Step(
    mut self,
    a: &Arena,
    io: Io,
    spn: str,
    server_token: []u8,
): SspiError!(token: []u8, done: bool) from a {
    var scratch := try a.Sub()
    defer scratch.Free()

    var spn_addr: uint = 0
    if spn.Len() > 0 {
        spn_w := try ToUtf16Z(&scratch, spn)
        unsafe "spn_w lives until SspiStepJob completes" {
            spn_addr = raw.Addr(raw.Data(spn_w))
        }
    }

    var in_ptr: uint = 0
    var in_len: u32 = 0
    if server_token.Len() > 0 {
        unsafe "server_token lives until SspiStepJob completes" {
            in_ptr = raw.Addr(raw.Data(server_token))
            in_len = Trunc[u32](server_token.Len())
        }
    }

    var cred_addr: uint = 0
    var ctxt_addr: uint = 0
    unsafe "self.cred and self.ctxt live until SspiStepJob completes" {
        cred_addr = raw.Addr(raw.Data(&self.cred))
        ctxt_addr = raw.Addr(raw.DataMut(mut self.ctxt))
    }

    args := SspiStepArgs(
        fn_init: self.fn_init,
        fn_complete: self.fn_complete,
        cred_addr,
        has_ctxt: self.has_ctxt,
        ctxt_addr,
        spn_addr,
        in_ptr,
        in_len,
        out_buf_addr: 0,
        out_len: 0,
        status: 0,
        step_failed_complete: false,
    )
    res := try runtime.Blocking(io, args, SspiStepJob)
    if res.has_ctxt {
        self.has_ctxt = true
    }
    if res.status < 0 {
        FreeSspiContextBuf(self.fn_free_buf, res.out_buf_addr)
        step_name := if res.step_failed_complete { "CompleteAuthToken" } else { "InitializeSecurityContextW" }
        fail SspiErr(status: res.status, step: step_name)
    }
    tok := try CopySspiToken(a, self.fn_free_buf, res.out_buf_addr, res.out_len)
    done := res.status == SecEOk || res.status == SecICompleteNeeded
    return (token: tok, done)
}

/// Releases the SSPI security context, credentials handle, and secur32.dll handle.
export SspiSession.Close(self, io: Io) {
    SspiSession(
        sec,
        fn_del_ctx,
        fn_free_cred,
        cred,
        ctxt,
        has_cred,
        has_ctxt,
        ..
    ) := self
    var ctxt_copy := ctxt
    var cred_copy := cred
    if has_ctxt && fn_del_ctx != 0 {
        unsafe "DeleteSecurityContext(&ctxt)" {
            f := raw.FnFromAddr[fn(*u64): i32](fn_del_ctx)
            _ = f(raw.DataMut(mut ctxt_copy))
        }
    }
    if has_cred && fn_free_cred != 0 {
        unsafe "FreeCredentialsHandle(&cred)" {
            f := raw.FnFromAddr[fn(*u64): i32](fn_free_cred)
            _ = f(raw.DataMut(mut cred_copy))
        }
    }
    sec.Close(io)
}
