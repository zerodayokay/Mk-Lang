// Why: WinPipe holds its peer process open and moves handles only through
// that held handle, and a listener may carry its own security descriptor;
// each of those paths needs a test of its own.
//
// What: tests for std.sys's WinPinProcess, WinPullHandle, WinPushHandle,
// WinDropRemoteHandle, WinStageHandle and WinPipeSecurity, for
// WinPipe.PushHandles with and without TrustPushedHandles, and for
// ListenWinPipeWith's descriptors; off Windows, that each answers
// Unsupported.
//
// How: the process pins itself (a PID it certainly holds), shared-memory
// sections are the handles moved, and a server task and the test's own
// dial talk over a per-PID pipe name.

import std.core
import std.sys

// PinSelf pins this process with a bound of now.
PinSelf(): sys.OsResult {
    pid := WinCurrentPid().Must()
    return sys.WinPinProcess(pid, sys.WinFileTimeNow())
}

// IsOsCode reports whether e is Os(code: c).
IsOsCode(e: Error, c: i64): bool {
    return match e {
        Os(code: k) { k == c }
        _ { false }
    }
}

// IsReset reports whether e is Reset.
IsReset(e: Error): bool {
    return match e {
        Reset { true }
        _ { false }
    }
}

test "WinPinProcess holds a process created before the bound and refuses one created after" (sy: &System) {
    if Target.os != core.Os.Windows {
        return
    }
    r := PinSelf()
    Assert(r.err == core.SysErr.None)
    Assert(r.value != 0 && r.os == 1)
    sys.WinCloseHandle(Trunc[uint](r.value))
    pid := WinCurrentPid().Must()
    late := sys.WinPinProcess(pid, 1)
    Assert(late.err == core.SysErr.Reset && late.value == 0)
    zero := sys.WinPinProcess(0, sys.WinFileTimeNow())
    Assert(zero.err != core.SysErr.None)
    gone := sys.WinPinProcess(0xFFFF_FFF8, sys.WinFileTimeNow())
    Assert(gone.err != core.SysErr.None)
}

test "WinPullHandle and WinDropRemoteHandle refuse 0 and pseudo handles" (sy: &System) {
    if Target.os != core.Os.Windows {
        return
    }
    r := PinSelf()
    Assert(r.err == core.SysErr.None)
    pin := Trunc[uint](r.value)
    defer sys.WinCloseHandle(pin)
    // -1 is the current process, -2 the current thread, as the peer would
    // resolve them.
    bad: [4]uint = [0, 0xFFFF_FFFF_FFFF_FFFF, 0xFFFF_FFFF_FFFF_FFFE, 0x8000_0000_0000_0000]
    for v in bad {
        p := sys.WinPullHandle(pin, v)
        Assert(p.err != core.SysErr.None && p.value == 0)
        sys.WinDropRemoteHandle(pin, v)
    }
    Assert(sys.WinPullHandle(0, 4).err != core.SysErr.None)
    Assert(sys.WinPushHandle(0, pin).err == core.SysErr.Denied)
    Assert(sys.WinStageHandle(0).err != core.SysErr.None)
}

test "WinStageHandle then WinPullHandle moves a handle and closes the staged copy" (sy: &System) {
    if Target.os != core.Os.Windows {
        return
    }
    r := PinSelf()
    Assert(r.err == core.SysErr.None)
    pin := Trunc[uint](r.value)
    defer sys.WinCloseHandle(pin)
    shm := sys.VmShmCreate(4096)
    Assert(shm.err == 0)
    defer sys.VmShmClose(shm.base, shm.size, shm.handle)
    s := sys.WinStageHandle(shm.handle)
    Assert(s.err == core.SysErr.None)
    staged := Trunc[uint](s.value)
    Assert(staged != shm.handle)
    p := sys.WinPullHandle(pin, staged)
    Assert(p.err == core.SysErr.None)
    got := Trunc[uint](p.value)
    Assert(got != shm.handle)
    adopted := sys.VmShmAdopt(got)
    Assert(adopted.err == 0 && adopted.size >= 4096)
    sys.VmShmClose(adopted.base, adopted.size, adopted.handle)
    // WinPushHandle into this process and WinDropRemoteHandle close again.
    q := sys.WinPushHandle(pin, shm.handle)
    Assert(q.err == core.SysErr.None)
    pushed := Trunc[uint](q.value)
    Assert(HandleLive(pushed))
    sys.WinDropRemoteHandle(pin, pushed)
    // Closed: taking it again finds nothing (no handle is made before the
    // source is looked up, so its number cannot have been reused).
    Assert(sys.WinPullHandle(pin, pushed).err != core.SysErr.None)
    Assert(HandleLive(shm.handle))
}

test "WinPipeSecurity converts SDDL and refuses empty, oversized and malformed strings" (sy: &System) {
    if Target.os != core.Os.Windows {
        return
    }
    ok := sys.WinPipeSecurity("D:P(A;;GA;;;SY)(A;;GA;;;OW)")
    Assert(ok.err == core.SysErr.None && ok.value != 0)
    sys.WinFreeSecurity(Trunc[uint](ok.value))
    sys.WinFreeSecurity(0)
    Assert(sys.WinPipeSecurity("").err == core.SysErr.InvalidAddress)
    bad := sys.WinPipeSecurity("D:(bogus")
    Assert(bad.err != core.SysErr.None && bad.value == 0 && bad.os != 0)
    var long: [5000]u8 = [65; 5000]
    Assert(sys.WinPipeSecurity(str.From(&long).Must()).err == core.SysErr.InvalidAddress)
}

// PushedRecv pushes a section into a dialed pipe, which trusts pushed
// handles when trust. Returns 0 when the outcome matches:
// trusted, one new handle to the section; untrusted, Reset and nothing.
PushedRecv(sy: &System, tag: str, trust: bool): int {
    io := sy.io
    a := sy.heap.Alloc()
    var nbuf: [96]u8 = [0; 96]
    pname := IpcTestPipeName(mut nbuf, tag)
    var srv := ListenWinPipe(io, pname).Must()
    defer srv.Close()
    shm := sys.VmShmCreate(4096)
    Assert(shm.err == 0)
    defer sys.VmShmClose(shm.base, shm.size, shm.handle)
    var got := HeapList[uint].New(a)
    defer got.Free(a)
    var cli := DialWinPipe(io, pname).Must()
    defer cli.Close()
    var conn := srv.Accept(io).Must()
    defer conn.Close()
    // The whole frame fits in the pipe buffer. Send it before receiving:
    // an untrusted reader can reject the header without reading the payload.
    hs := [shm.handle]
    conn.PushHandles(io, "push".AsBytes(), &hs).Must()
    if trust {
        cli.TrustPushedHandles()
    }
    var buf: [8]u8 = [0; 8]
    n := cli.RecvHandles(a, io, mut buf, mut got) else e {
        if trust || !IsReset(e) {
            return 1
        }
        -1
    }
    if trust {
        if n != 4 || str.From(buf[..4]).Must() != "push" || got.Len() != 1 || got[0] == shm.handle {
            return 2
        }
        adopted := sys.VmShmAdopt(got[0])
        if adopted.err != 0 {
            return 3
        }
        sys.VmShmClose(adopted.base, adopted.size, adopted.handle)
    } else if n != -1 || got.Len() != 0 {
        return 4
    }
    if !HandleLive(shm.handle) {
        return 5
    }
    return 0
}

test "WinPipe.PushHandles reaches a receiver that trusts pushed handles" (sy: &System) {
    if Target.os != core.Os.Windows {
        return
    }
    Assert(PushedRecv(sy, "push-trusted", true) == 0)
}

test "WinPipe.RecvHandles refuses a genuine pushed frame without TrustPushedHandles" (sy: &System) {
    if Target.os != core.Os.Windows {
        return
    }
    Assert(PushedRecv(sy, "push-untrusted", false) == 0)
}

// SendOneHandle accepts one client on srv and sends v with SendHandles,
// then waits for the client to hang up.
SendOneHandle(srv: mut WinPipeListener, io: Io, v: uint, err_out: mut int) {
    var conn := srv.Accept(io) else {
        *err_out = 1
        return
    }
    defer conn.Close()
    var hs: [1]uint = [v]
    conn.SendHandles(io, "send".AsBytes(), &hs) else {
        *err_out = 2
        return
    }
    var tail: [4]u8 = [0; 4]
    _ = conn.Read(io, mut tail) else { 0 }
}

// SddlRound listens on a fresh pipe with sddl and, twice (the second time
// on the instance Accept made with the listener's descriptor), sends a
// section to the test's dial. 0 when both transfers arrive.
SddlRound(sy: &System, tag: str, sddl: str): int {
    io := sy.io
    a := sy.heap.Alloc()
    var nbuf: [96]u8 = [0; 96]
    pname := IpcTestPipeName(mut nbuf, tag)
    var srv := ListenWinPipeWith(io, pname, sddl).Must()
    defer srv.Close()
    shm := sys.VmShmCreate(4096)
    Assert(shm.err == 0)
    defer sys.VmShmClose(shm.base, shm.size, shm.handle)
    var verdict := 0
    var got := HeapList[uint].New(a)
    defer got.Free(a)
    for _ in 0..2 {
        var send_err := 0
        got.Clear()
        scope sc := io.Scope() {
            sc.go SendOneHandle(mut srv, io, shm.handle, mut send_err)
            var cli := DialWinPipe(io, pname).Must()
            defer cli.Close()
            var buf: [8]u8 = [0; 8]
            n := cli.RecvHandles(a, io, mut buf, mut got) else { -1 }
            if n != 4 || got.Len() != 1 {
                verdict = 1
            } else {
                adopted := sys.VmShmAdopt(got[0])
                if adopted.err != 0 {
                    verdict = 2
                } else {
                    sys.VmShmClose(adopted.base, adopted.size, adopted.handle)
                }
            }
        }
        if send_err != 0 {
            verdict = 3
        }
    }
    return verdict
}

test "ListenWinPipeWith admits the dialer its descriptor allows, on every instance" (sy: &System) {
    if Target.os != core.Os.Windows {
        return
    }
    Assert(SddlRound(sy, "sddl-owner", "D:P(A;;GA;;;SY)(A;;GA;;;OW)") == 0)
    Assert(SddlRound(sy, "sddl-everyone", "D:P(A;;GA;;;WD)") == 0)
    Assert(SddlRound(sy, "sddl-default", "") == 0)
}

test "ListenWinPipeWith refuses a dialer its descriptor denies and malformed descriptors" (sy: &System) {
    if Target.os != core.Os.Windows {
        return
    }
    io := sy.io
    var nbuf: [96]u8 = [0; 96]
    pname := IpcTestPipeName(mut nbuf, "sddl-deny")
    var srv := ListenWinPipeWith(io, pname, "D:P(D;;GA;;;WD)").Must()
    defer srv.Close()
    c := DialWinPipe(io, pname) else e {
        Assert(IsOsCode(e, 5))
        var nbuf2: [96]u8 = [0; 96]
        pname2 := IpcTestPipeName(mut nbuf2, "sddl-bad")
        l := ListenWinPipeWith(io, pname2, "D:(bogus") else e2 {
            bad := match e2 {
                Os(code: k) { k != 0 && k != 5 }
                _ { false }
            }
            Assert(bad)
            return
        }
        l.Close()
        Assert(false)
        return
    }
    c.Close()
    Assert(false)
}

test "the pinned-handle entries answer Unsupported off Windows" (sy: &System) {
    if Target.os == core.Os.Windows {
        return
    }
    Assert(sys.WinFileTimeNow() == 0)
    Assert(sys.WinPinProcess(1, 1).err == core.SysErr.Unsupported)
    Assert(sys.WinPushHandle(1, 1).err == core.SysErr.Unsupported)
    Assert(sys.WinPullHandle(1, 1).err == core.SysErr.Unsupported)
    Assert(sys.WinStageHandle(1).err == core.SysErr.Unsupported)
    Assert(sys.WinPipeSecurity("D:").err == core.SysErr.Unsupported)
    Assert(sys.WinPipeCreate("\\\\.\\pipe\\mk-unused", true, 0).err == core.SysErr.Unsupported)
    sys.WinDropRemoteHandle(1, 1)
    sys.WinFreeSecurity(1)
    l := ListenWinPipeWith(sy.io, "\\\\.\\pipe\\mk-unused", "D:") else e {
        Assert(IpcIsUnsupported(e))
        return
    }
    l.Close()
    Assert(false)
}
