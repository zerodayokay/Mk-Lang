// Why: a handle WinPipe sends is a staged copy in the sender's table that
// exactly one side may close: a failed write must never close a copy the
// peer already took, a copy the peer never takes must not outlive the
// connection, a sender that hangs up first must still let the peer take
// its frame, and a client that connected before Accept ran must still be
// held and served.
//
// What: tests for SendHandles and PushHandles whose payload write fails
// after the peer took the handles, for staged copies a peer never takes
// (one per connection and many on one connection), for a send canceled
// after its header left, for a sender that closes before the peer takes
// its frame, and for Accept of a client that dialed first.
//
// How: a server task and the test's own dial talk over a per-PID pipe
// name; a payload larger than the pipe's 64 KiB buffer makes the sender's
// write fail once the receiver hangs up. ClaimRounds probes each frame's
// own handles; other rows compare process-wide counts with ClaimCountLive.

import std.core
import std.sys
import std.time

// ClaimCountLive counts the open handle numbers of this process below
// 65536: each number a duplicate can be made of.
ClaimCountLive(): int {
    var n := 0
    var v: uint = 4
    for v < 65536 {
        s := sys.WinStageHandle(v)
        if s.err == core.SysErr.None {
            n += 1
            sys.WinCloseHandle(Trunc[uint](s.value))
        }
        v += 4
    }
    return n
}

// ClaimBigSend accepts one client and sends v beside a 96 KiB payload, with
// PushHandles when push, else SendHandles; err_out is 0 on success, 1 when
// Accept failed and 2 when the send failed.
ClaimBigSend(srv: mut WinPipeListener, io: Io, v: uint, push: bool, err_out: mut int) {
    var conn := srv.Accept(io) else {
        *err_out = 1
        return
    }
    defer conn.Close()
    var big: [98304]u8 = [7; 98304]
    var hs: [1]uint = [v]
    if push {
        conn.PushHandles(io, &big, &hs) else {
            *err_out = 2
            return
        }
    } else {
        conn.SendHandles(io, &big, &hs) else {
            *err_out = 2
            return
        }
    }
    *err_out = 0
}

// ClaimTakeThenHangUp runs one big send to the test's dial, which takes
// the handle with a 16-byte buffer and hangs up, so the sender's payload
// write fails. 0 when the taken handle and a handle opened after it both
// stay open (neither was closed by the failing sender).
ClaimTakeThenHangUp(sy: &System, tag: str, push: bool): int {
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
    var send_err := -1
    var fresh: uint = 0
    var n := 0
    scope sc := io.Scope() {
        sc.go ClaimBigSend(mut srv, io, shm.handle, push, mut send_err)
        var cli := DialWinPipe(io, pname).Must()
        if push {
            cli.TrustPushedHandles()
        }
        var buf: [16]u8 = [0; 16]
        n = cli.RecvHandles(a, io, mut buf, mut got) else { -1 }
        f := sys.WinStageHandle(shm.handle)
        fresh = Trunc[uint](f.value)
        cli.Close()
    }
    if n != 16 || got.Len() != 1 {
        return 1
    }
    if send_err != 2 {
        return 2
    }
    g := got[0]
    if !HandleLive(g) {
        return 3
    }
    if !HandleLive(fresh) {
        return 4
    }
    adopted := sys.VmShmAdopt(g)
    if adopted.err != 0 {
        return 5
    }
    sys.VmShmClose(adopted.base, adopted.size, adopted.handle)
    sys.WinCloseHandle(fresh)
    if !HandleLive(shm.handle) {
        return 6
    }
    return 0
}

test "WinPipe.SendHandles never closes a handle the peer took when the payload write fails" (sy: &System) {
    if Target.os != core.Os.Windows {
        return
    }
    for _ in 0..4 {
        Assert(ClaimTakeThenHangUp(sy, "claim-send-fail", false) == 0)
    }
}

test "WinPipe.PushHandles never closes a handle the peer took when the payload write fails" (sy: &System) {
    if Target.os != core.Os.Windows {
        return
    }
    for _ in 0..4 {
        Assert(ClaimTakeThenHangUp(sy, "claim-push-fail", true) == 0)
    }
}

// ClaimSendThenWait records the frame's handles before waiting for the
// client to hang up. The caller checks them after closing both pipe ends.
ClaimSendThenWait(srv: mut WinPipeListener, io: Io, v: uint, handles: mut [3]uint) {
    var conn := srv.Accept(io) else {
        Assert(false)
        return
    }
    defer conn.Close()
    var hs: [1]uint = [v]
    conn.SendHandles(io, "x".AsBytes(), &hs).Must()
    sent := conn.sent.Load()
    Assert(sent.n == 1 && sent.k[0] == 1)
    *handles = [sent.p[0], sent.t[0], sent.h[0]]
    var tail: [4]u8 = [0; 4]
    _ = conn.Read(io, mut tail) else { 0 }
}

// Probe without first opening a process handle, which could reuse h.
ClaimHandleOpen(h: uint): bool {
    copy := sys.WinStageHandle(h)
    if copy.err != core.SysErr.None {
        return false
    }
    sys.WinCloseHandle(Trunc[uint](copy.value))
    return true
}

// ClaimRounds runs rounds connections, each sending one section handle;
// the test's dial takes it with RecvHandles when take, else reads the
// frame's 33 bytes raw (so the send completes) and hangs up. It checks that
// the frame's claim token and staged copies close while unrelated tokens stay live.
ClaimRounds(sy: &System, tag: str, take: bool, rounds: int) {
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
    var unrelated: [12]uint = [0; 12]
    defer {
        for h in unrelated {
            if h != 0 {
                sys.WinCloseHandle(h)
            }
        }
    }
    for r in 0..rounds + 1 {
        if r == 1 {
            // Other work in the same process can open handles during these rounds.
            for i in 0..unrelated.Len() {
                unrelated[i] = Trunc[uint](CheckSys(sys.WinClaimNew()).Must())
            }
        }
        var handles: [3]uint = [0; 3]
        scope sc := io.Scope() {
            sc.go ClaimSendThenWait(mut srv, io, shm.handle, mut handles)
            var cli := DialWinPipe(io, pname).Must()
            defer cli.Close()
            var b: [1]u8 = [0; 1]
            if take {
                Assert(cli.RecvHandles(a, io, mut b, mut got).Must() == 1)
                Assert(got.Len() == 1)
            } else {
                var raw: [33]u8 = [0; 33]
                var off := 0
                for off < 33 {
                    n := cli.Read(io, mut raw[off..]) else { 0 }
                    if n == 0 {
                        break
                    }
                    off += n
                }
                Assert(off == 33)
            }
        }
        for h in got.Items() {
            sys.WinCloseHandle(h)
        }
        got.Clear()
        // A same-process claim can reuse a staged handle number for the
        // receiver's copy. Check only after closing that copy as well.
        for h in handles {
            Assert(h != 0 && !ClaimHandleOpen(h))
        }
    }
    Assert(HandleLive(shm.handle))
    for h in unrelated {
        Assert(ClaimHandleOpen(h))
    }
}

test "WinPipe staged copies a peer never takes are closed once it hangs up" (sy: &System) {
    if Target.os != core.Os.Windows {
        return
    }
    ClaimRounds(sy, "claim-never", false, 32)
}

test "WinPipe staged copies a peer takes leave no handle behind" (sy: &System) {
    if Target.os != core.Os.Windows {
        return
    }
    ClaimRounds(sy, "claim-taken", true, 32)
}

test "WinPipe sends that write no byte close every copy they made" (sy: &System) {
    if Target.os != core.Os.Windows {
        return
    }
    io := sy.io
    var nbuf: [96]u8 = [0; 96]
    pname := IpcTestPipeName(mut nbuf, "claim-early")
    var srv := ListenWinPipe(io, pname).Must()
    defer srv.Close()
    shm := sys.VmShmCreate(4096)
    Assert(shm.err == 0)
    defer sys.VmShmClose(shm.base, shm.size, shm.handle)
    var sent := 0
    var before := 0
    for r in 0..33 {
        if r == 1 {
            before = ClaimCountLive()
        }
        // The client hangs up before the server sends: the first write
        // fails, so no byte of the frame leaves.
        var cli := DialWinPipe(io, pname).Must()
        var conn := srv.Accept(io).Must()
        cli.Close()
        var hs: [1]uint = [shm.handle]
        if r % 2 == 1 {
            conn.PushHandles(io, "x".AsBytes(), &hs) else {
                sent -= 1
            }
        } else {
            conn.SendHandles(io, "x".AsBytes(), &hs) else {
                sent -= 1
            }
        }
        sent += 1
        conn.Close()
    }
    Assert(sent == 0)
    Assert(HandleLive(shm.handle))
    Assert(ClaimCountLive() - before < 8)
}

// ClaimServeMany accepts one client and sends v in frames frames, each
// with the payload "m", then waits for the client to hang up.
ClaimServeMany(srv: mut WinPipeListener, io: Io, v: uint, frames: int, err_out: mut int) {
    var conn := srv.Accept(io) else {
        *err_out = 1
        return
    }
    defer conn.Close()
    var hs: [1]uint = [v]
    for _ in 0..frames {
        conn.SendHandles(io, "m".AsBytes(), &hs) else {
            *err_out = 2
            return
        }
    }
    var tail: [4]u8 = [0; 4]
    _ = conn.Read(io, mut tail) else { 0 }
}

test "WinPipe.SendHandles delivers more frames on one pipe than it tracks" (sy: &System) {
    if Target.os != core.Os.Windows {
        return
    }
    io := sy.io
    a := sy.heap.Alloc()
    var nbuf: [96]u8 = [0; 96]
    pname := IpcTestPipeName(mut nbuf, "claim-many")
    var srv := ListenWinPipe(io, pname).Must()
    defer srv.Close()
    shm := sys.VmShmCreate(4096)
    Assert(shm.err == 0)
    defer sys.VmShmClose(shm.base, shm.size, shm.handle)
    var got := HeapList[uint].New(a)
    defer got.Free(a)
    var e := 0
    var ok := 0
    before := ClaimCountLive()
    scope sc := io.Scope() {
        sc.go ClaimServeMany(mut srv, io, shm.handle, 40, mut e)
        var cli := DialWinPipe(io, pname).Must()
        for _ in 0..40 {
            var b: [1]u8 = [0; 1]
            n := cli.RecvHandles(a, io, mut b, mut got) else { -1 }
            if n == 1 && b[0] == 109 {
                ok += 1
            }
        }
        cli.Close()
    }
    Assert(e == 0)
    Assert(ok == 40 && got.Len() == 40)
    for h in got.Items() {
        adopted := sys.VmShmAdopt(h)
        Assert(adopted.err == 0)
        sys.VmShmClose(adopted.base, adopted.size, adopted.handle)
    }
    Assert(HandleLive(shm.handle))
    Assert(ClaimCountLive() - before < 8)
}

test "WinPipe refuses a frame whose canceled send won its token back, and leaves nothing open" (sy: &System) {
    if Target.os != core.Os.Windows {
        return
    }
    io := sy.io
    a := sy.heap.Alloc()
    var nbuf: [96]u8 = [0; 96]
    pname := IpcTestPipeName(mut nbuf, "claim-cancel")
    var srv := ListenWinPipe(io, pname).Must()
    defer srv.Close()
    shm := sys.VmShmCreate(4096)
    Assert(shm.err == 0)
    defer sys.VmShmClose(shm.base, shm.size, shm.handle)
    var got := HeapList[uint].New(a)
    defer got.Free(a)
    var before := 0
    for r in 0..9 {
        if r == 1 {
            before = ClaimCountLive()
        }
        var cli := DialWinPipe(io, pname).Must()
        var conn := srv.Accept(io).Must()
        var canceled := false
        scope sc := io.Scope() {
            sc.CancelAfter(time.Millis(200))
            var big: [98304]u8 = [7; 98304]
            var hs: [1]uint = [shm.handle]
            conn.SendHandles(io, &big, &hs) else e {
                canceled = match e {
                    Canceled { true }
                    _ { false }
                }
            }
        }
        Assert(canceled)
        var buf: [16]u8 = [0; 16]
        var refused := false
        _ = cli.RecvHandles(a, io, mut buf, mut got) else e {
            refused = IsReset(e)
            -1
        }
        Assert(refused)
        Assert(got.Len() == 0)
        cli.Close()
        conn.Close()
    }
    Assert(HandleLive(shm.handle))
    Assert(ClaimCountLive() - before < 4)
}

test "WinPipeListener.Accept holds and serves a client that connected before it ran" (sy: &System) {
    if Target.os != core.Os.Windows {
        return
    }
    io := sy.io
    a := sy.heap.Alloc()
    var nbuf: [96]u8 = [0; 96]
    pname := IpcTestPipeName(mut nbuf, "claim-early-dial")
    var srv := ListenWinPipe(io, pname).Must()
    defer srv.Close()
    shm := sys.VmShmCreate(4096)
    Assert(shm.err == 0)
    defer sys.VmShmClose(shm.base, shm.size, shm.handle)
    pid := WinCurrentPid().Must()
    var got := HeapList[uint].New(a)
    defer got.Free(a)
    // Twice: on the listener's first instance and on the standby Accept made.
    for _ in 0..2 {
        var cli := DialWinPipe(io, pname).Must()
        var conn := srv.Accept(io).Must()
        Assert(conn.PeerPid() == pid && cli.PeerPid() == pid)
        Assert(conn.peer != 0 && conn.peer_dup)
        var hs: [1]uint = [shm.handle]
        conn.SendHandles(io, "early".AsBytes(), &hs).Must()
        var buf: [5]u8 = [0; 5]
        n := cli.RecvHandles(a, io, mut buf, mut got).Must()
        Assert(n == 5 && got.Len() == 1)
        adopted := sys.VmShmAdopt(got[0])
        Assert(adopted.err == 0)
        sys.VmShmClose(adopted.base, adopted.size, adopted.handle)
        got.Clear()
        cli.Close()
        conn.Close()
    }
}

test "WinPipe staged copies a peer never takes are closed even with its bytes left unread" (sy: &System) {
    if Target.os != core.Os.Windows {
        return
    }
    io := sy.io
    var nbuf: [96]u8 = [0; 96]
    pname := IpcTestPipeName(mut nbuf, "claim-unread")
    var srv := ListenWinPipe(io, pname).Must()
    defer srv.Close()
    shm := sys.VmShmCreate(4096)
    Assert(shm.err == 0)
    defer sys.VmShmClose(shm.base, shm.size, shm.handle)
    var before := 0
    for r in 0..33 {
        if r == 1 {
            before = ClaimCountLive()
        }
        var cli := DialWinPipe(io, pname).Must()
        var conn := srv.Accept(io).Must()
        var hs: [1]uint = [shm.handle]
        conn.SendHandles(io, "x".AsBytes(), &hs).Must()
        // The peer writes bytes the sender never reads, then hangs up
        // without taking the frame.
        cli.WriteAll(io, "unread".AsBytes()).Must()
        cli.Close()
        conn.Close()
    }
    Assert(HandleLive(shm.handle))
    Assert(ClaimCountLive() - before < 8)
}

test "WinPipe frames a sender closed on are still taken by the peer afterwards" (sy: &System) {
    if Target.os != core.Os.Windows {
        return
    }
    io := sy.io
    a := sy.heap.Alloc()
    var nbuf: [96]u8 = [0; 96]
    pname := IpcTestPipeName(mut nbuf, "claim-send-close")
    var srv := ListenWinPipe(io, pname).Must()
    defer srv.Close()
    shm := sys.VmShmCreate(4096)
    Assert(shm.err == 0)
    defer sys.VmShmClose(shm.base, shm.size, shm.handle)
    var got := HeapList[uint].New(a)
    defer got.Free(a)
    var before := 0
    for r in 0..17 {
        if r == 1 {
            before = ClaimCountLive()
        }
        var cli := DialWinPipe(io, pname).Must()
        var conn := srv.Accept(io).Must()
        var hs: [1]uint = [shm.handle]
        conn.SendHandles(io, "bye".AsBytes(), &hs).Must()
        conn.SendHandles(io, "two".AsBytes(), &hs).Must()
        conn.Close()
        for _ in 0..2 {
            var buf: [3]u8 = [0; 3]
            n := cli.RecvHandles(a, io, mut buf, mut got).Must()
            Assert(n == 3)
        }
        Assert(got.Len() == 2)
        for h in got.Items() {
            adopted := sys.VmShmAdopt(h)
            Assert(adopted.err == 0)
            sys.VmShmClose(adopted.base, adopted.size, adopted.handle)
        }
        got.Clear()
        cli.Close()
    }
    Assert(HandleLive(shm.handle))
    Assert(ClaimCountLive() - before < 8)
}
