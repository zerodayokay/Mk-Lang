// Why: Windows IPC relies on WinPipe named pipes and kernel-verified peer PIDs
// with DuplicateHandle framing, so all lifecycle, error, cancel and multi-task
// handle transfer paths must be exercised.
//
// What: tests for WinCurrentPid, DuplicateHandle, ListenWinPipe, DialWinPipe,
// WinPipe.PeerPid, SendHandles, RecvHandles, Read, WriteAll and off-target
// Unsupported behaviour.
//
// How: creates unique per-PID pipe names, sends duplicated OS file mapping
// handles between server and client tasks using task scopes, and verifies
// errors and deadline cancellation.

import std.core
import std.sys
import std.time

IpcTestPipeName(buf: mut [96]u8, tag: str): str from buf {
    pre := "\\\\.\\pipe\\mk-ipc-test-".AsBytes()
    (mut buf[0..pre.Len()]).CopyFrom(pre)
    var idx := pre.Len()
    p := WinCurrentPid() else { 0 }
    var d: [16]u8 = [0; 16]
    var n := 0
    var x := u64(p)
    for {
        d[n] = Trunc[u8](48 + (x % 10))
        n += 1
        x = x / 10
        if x == 0 {
            break
        }
    }
    for i in 0..n {
        buf[idx] = d[n - 1 - i]
        idx += 1
    }
    buf[idx] = 45
    idx += 1
    tb := tag.AsBytes()
    (mut buf[idx..idx + tb.Len()]).CopyFrom(tb)
    idx += tb.Len()
    return str.From(buf[0..idx]).Must()
}

WinPipeServeOne(
    srv: mut WinPipeListener,
    io: Io,
    handle_to_send: uint,
    expected_pid: u32,
    err_out: mut int,
) {
    var conn := srv.Accept(io) else {
        *err_out = 1
        return
    }
    defer conn.Close()
    if conn.PeerPid() != expected_pid {
        *err_out = 2
        return
    }
    var hs: [1]uint = [handle_to_send]
    conn.SendHandles(io, "hello-winpipe".AsBytes(), &hs) else {
        *err_out = 3
        return
    }
    var reply: [8]u8 = [0; 8]
    n := conn.Read(io, mut reply) else {
        *err_out = 4
        return
    }
    if n != 4 || str.From(reply[0..4]).Must() != "pong" {
        *err_out = 5
    }
}

IpcIsUnsupported(e: Error): bool {
    return match e {
        Unsupported { true }
        _ { false }
    }
}

test "WinPipe server and client exchange DuplicateHandle payloads and bytes" (sy: &System) {
    io := sy.io
    a := sy.heap.Alloc()
    if Target.os != core.Os.Windows {
        _ = WinCurrentPid() else e {
            Assert(IpcIsUnsupported(e))
            return
        }
        Assert(false)
        return
    }
    var nbuf: [96]u8 = [0; 96]
    pname := IpcTestPipeName(mut nbuf, "handles")
    var srv := ListenWinPipe(io, pname).Must()
    defer srv.Close()

    var shm := sys.VmShmCreate(4096)
    Assert(shm.err == 0)
    defer sys.VmShmClose(shm.base, shm.size, shm.handle)

    pid := WinCurrentPid().Must()
    var err_ch := 0
    scope sc := io.Scope() {
        sc.go WinPipeServeOne(mut srv, io, shm.handle, pid, mut err_ch)

        var cli := DialWinPipe(io, pname).Must()
        defer cli.Close()
        Assert(cli.PeerPid() == pid)

        var got := HeapList[uint].New(a)
        defer got.Free(a)
        var p1: [5]u8 = [0; 5]
        n1 := cli.RecvHandles(a, io, mut p1, mut got).Must()
        Assert(n1 == 5 && str.From(&p1).Must() == "hello")
        Assert(got.Len() == 1)

        adopted := sys.VmShmAdopt(got[0])
        Assert(adopted.err == 0)
        Assert(adopted.size >= 4096)
        sys.VmShmClose(adopted.base, adopted.size, adopted.handle)

        var p2: [16]u8 = [0; 16]
        n2 := cli.RecvHandles(a, io, mut p2, mut got).Must()
        Assert(n2 == 8 && str.From(p2[0..8]).Must() == "-winpipe")
        Assert(got.Len() == 1)

        cli.WriteAll(io, "pong".AsBytes()).Must()
    }
    Assert(err_ch == 0)
}

test "WinPipe returns Unsupported off Windows for ListenWinPipe and DialWinPipe" (sy: &System) {
    if Target.os == core.Os.Windows {
        return
    }
    l := ListenWinPipe(sy.io, "\\\\.\\pipe\\mk-unused") else e {
        Assert(IpcIsUnsupported(e))
        c := DialWinPipe(sy.io, "\\\\.\\pipe\\mk-unused") else e2 {
            Assert(IpcIsUnsupported(e2))
            return
        }
        c.Close()
        Assert(false)
        return
    }
    l.Close()
    Assert(false)
}

test "WinPipe rejects duplicate listener and malformed paths on Windows" (sy: &System) {
    if Target.os != core.Os.Windows {
        return
    }
    io := sy.io
    var nbuf: [96]u8 = [0; 96]
    pname := IpcTestPipeName(mut nbuf, "dup")
    var srv := ListenWinPipe(io, pname).Must()
    defer srv.Close()

    extra := ListenWinPipe(io, pname) else e {
        dup_err := match e {
            AddrInUse { true }
            _ { false }
        }
        Assert(dup_err)
        bad := ListenWinPipe(io, "bad-name") else e2 {
            bad_err := match e2 {
                InvalidAddress { true }
                _ { false }
            }
            Assert(bad_err)
            return
        }
        bad.Close()
        Assert(false)
        return
    }
    extra.Close()
    Assert(false)
}

test "WinPipe Refused and Accept cancellation" (sy: &System) {
    if Target.os != core.Os.Windows {
        return
    }
    io := sy.io
    c := DialWinPipe(io, "\\\\.\\pipe\\mk-nonexistent-pipe-999999") else e {
        ref_err := match e {
            Refused { true }
            _ { false }
        }
        Assert(ref_err)
        var nbuf: [96]u8 = [0; 96]
        pname := IpcTestPipeName(mut nbuf, "cancel")
        var srv := ListenWinPipe(io, pname).Must()
        defer srv.Close()

        var can_err := false
        scope sc := io.Scope() {
            sc.CancelAfter(time.Millis(20))
            ca := srv.Accept(io) else e2 {
                can_err = match e2 {
                    Canceled { true }
                    _ { false }
                }
                Assert(can_err)
                return
            }
            ca.Close()
            Assert(false)
        }
        Assert(false)
        return
    }
    c.Close()
    Assert(false)
}
