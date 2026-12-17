// Why: a pull frame's words sit behind its claim token and the sender
// keeps a bounded record of unclaimed frames; frames of many handles, a
// record that overflows, a send whose staging fails and a frame whose
// token is won but whose later word names nothing each take a path of
// their own, and none may leave a handle open or close one twice.
//
// What: tests for SendHandles frames of 3 and 64 handles, for more
// unclaimed frames than the sender records (by count and by handles), for
// SendHandles and PushHandles whose staging fails part way, for a raw pull
// frame with a genuine token and a word naming no handle, and for
// WinPinProcess on a PID no process holds.
//
// How: the test's own dial and an Accept on a per-PID pipe name, used in
// turn from one task (every frame fits the pipe's buffer); raw frames are
// written with WriteAll; ClaimCountLive compares this process's open
// handles before and after.

import std.core
import std.sys

// FramesRound sends one frame of k copies of v from conn to cli, takes it
// and adopts every handle. 0 when all k arrive and map.
FramesRound(
    a: &Alloc,
    io: Io,
    conn: &WinPipe,
    cli: mut WinPipe,
    v: uint,
    k: int,
    got: mut HeapList[uint],
): int {
    var hs: [64]uint = [0; 64]
    for i in 0..k {
        hs[i] = v
    }
    conn.SendHandles(io, "k".AsBytes(), hs[0..k]) else return 1
    var b: [1]u8 = [0; 1]
    n := cli.RecvHandles(a, io, mut b, got) else { -1 }
    if n != 1 || got.Len() != k {
        return 2
    }
    var verdict := 0
    for h in got.Items() {
        if h == v {
            verdict = 3
        }
        adopted := sys.VmShmAdopt(h)
        if adopted.err != 0 {
            verdict = 4
        } else {
            sys.VmShmClose(adopted.base, adopted.size, adopted.handle)
        }
    }
    got.Clear()
    return verdict
}

test "WinPipe frames of 3 and 64 handles arrive whole and leave no handle behind" (sy: &System) {
    if Target.os != core.Os.Windows {
        return
    }
    io := sy.io
    a := sy.heap.Alloc()
    var nbuf: [96]u8 = [0; 96]
    pname := IpcTestPipeName(mut nbuf, "frames-multi")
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
        Assert(FramesRound(a, io, &conn, mut cli, shm.handle, 3, mut got) == 0)
        Assert(FramesRound(a, io, &conn, mut cli, shm.handle, 64, mut got) == 0)
        Assert(FramesRound(a, io, &conn, mut cli, shm.handle, 1, mut got) == 0)
        cli.Close()
        conn.Close()
    }
    Assert(HandleLive(shm.handle))
    Assert(ClaimCountLive() - before < 8)
}

// FramesBacklog sends frames frames of k copies of v before the peer takes
// any, more than the sender records, then takes them all. 0 when every
// frame arrives.
FramesBacklog(
    a: &Alloc,
    io: Io,
    conn: &WinPipe,
    cli: mut WinPipe,
    v: uint,
    frames: int,
    k: int,
    got: mut HeapList[uint],
): int {
    var hs: [64]uint = [0; 64]
    for i in 0..k {
        hs[i] = v
    }
    for _ in 0..frames {
        conn.SendHandles(io, "q".AsBytes(), hs[0..k]) else return 1
    }
    for _ in 0..frames {
        var b: [1]u8 = [0; 1]
        n := cli.RecvHandles(a, io, mut b, got) else { -1 }
        if n != 1 {
            return 2
        }
    }
    if got.Len() != frames * k {
        return 3
    }
    var verdict := 0
    for h in got.Items() {
        adopted := sys.VmShmAdopt(h)
        if adopted.err != 0 {
            verdict = 4
        } else {
            sys.VmShmClose(adopted.base, adopted.size, adopted.handle)
        }
    }
    got.Clear()
    return verdict
}

test "WinPipe frames beyond the sender's record are still taken, by frame count and by handle count" (sy: &System) {
    if Target.os != core.Os.Windows {
        return
    }
    io := sy.io
    a := sy.heap.Alloc()
    var nbuf: [96]u8 = [0; 96]
    pname := IpcTestPipeName(mut nbuf, "frames-backlog")
    var srv := ListenWinPipe(io, pname).Must()
    defer srv.Close()
    shm := sys.VmShmCreate(4096)
    Assert(shm.err == 0)
    defer sys.VmShmClose(shm.base, shm.size, shm.handle)
    var got := HeapList[uint].New(a)
    defer got.Free(a)
    var before := 0
    for r in 0..5 {
        if r == 1 {
            before = ClaimCountLive()
        }
        var cli := DialWinPipe(io, pname).Must()
        var conn := srv.Accept(io).Must()
        // 20 frames of one handle: more than the 16 frames recorded.
        Assert(FramesBacklog(a, io, &conn, mut cli, shm.handle, 20, 1, mut got) == 0)
        // 3 frames of 64 handles: more than the 128 handles recorded.
        Assert(FramesBacklog(a, io, &conn, mut cli, shm.handle, 3, 64, mut got) == 0)
        cli.Close()
        conn.Close()
    }
    Assert(HandleLive(shm.handle))
    Assert(ClaimCountLive() - before < 8)
}

test "WinPipe sends whose staging fails part way close every copy they made" (sy: &System) {
    if Target.os != core.Os.Windows {
        return
    }
    io := sy.io
    a := sy.heap.Alloc()
    var nbuf: [96]u8 = [0; 96]
    pname := IpcTestPipeName(mut nbuf, "frames-stagefail")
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
        var bad: [3]uint = [shm.handle, shm.handle, 0]
        var failed := 0
        conn.SendHandles(io, "s".AsBytes(), &bad) else {
            failed += 1
        }
        conn.PushHandles(io, "s".AsBytes(), &bad) else {
            failed += 1
        }
        Assert(failed == 2)
        // Nothing was written: the pipe still carries a good frame.
        Assert(FramesRound(a, io, &conn, mut cli, shm.handle, 2, mut got) == 0)
        cli.Close()
        conn.Close()
    }
    Assert(HandleLive(shm.handle))
    Assert(ClaimCountLive() - before < 8)
}

// FramesRawPull writes, from conn, a pull frame naming the words ws (the
// token first) and the payload "r", then lets cli receive it. It returns
// RecvHandles' result, -1 for Reset and -2 for any other failure.
FramesRawPull(
    a: &Alloc,
    io: Io,
    conn: &WinPipe,
    cli: mut WinPipe,
    ws: []uint,
    got: mut HeapList[uint],
): int {
    var f: [64]u8 = [0; 64]
    PutU32LE(mut f, 0, 0x4D4B_4851)
    PutU32LE(mut f, 4, Trunc[u32](ws.Len() - 1))
    PutU64LE(mut f, 8, 1)
    for i, w in ws {
        PutU64LE(mut f, 16 + i * 8, u64(w))
    }
    end := 16 + ws.Len() * 8
    f[end] = 114
    conn.WriteAll(io, f[0..end + 1]) else return -3
    var b: [1]u8 = [0; 1]
    return cli.RecvHandles(a, io, mut b, got) else e {
        if IsReset(e) { -1 } else { -2 }
    }
}

test "WinPipe.RecvHandles that wins a token but meets a word naming no handle closes all it took" (sy: &System) {
    if Target.os != core.Os.Windows {
        return
    }
    io := sy.io
    a := sy.heap.Alloc()
    var nbuf: [96]u8 = [0; 96]
    pname := IpcTestPipeName(mut nbuf, "frames-badword")
    var srv := ListenWinPipe(io, pname).Must()
    defer srv.Close()
    shm := sys.VmShmCreate(4096)
    Assert(shm.err == 0)
    defer sys.VmShmClose(shm.base, shm.size, shm.handle)
    var got := HeapList[uint].New(a)
    defer got.Free(a)
    // A number far above any this process opens names no handle.
    nothing: uint = 0x3F_FFF0
    Assert(!HandleLive(nothing))
    var before := 0
    for r in 0..9 {
        if r == 1 {
            before = ClaimCountLive()
        }
        var cli := DialWinPipe(io, pname).Must()
        var conn := srv.Accept(io).Must()
        for bad_first in 0..2 {
            p := Trunc[uint](sys.WinClaimNew().value)
            t := Trunc[uint](sys.WinStageHandle(p).value)
            good := Trunc[uint](sys.WinStageHandle(shm.handle).value)
            Assert(p != 0 && t != 0 && good != 0)
            var ws: [3]uint = [t, good, nothing]
            if bad_first == 1 {
                ws[1] = nothing
                ws[2] = good
            }
            res := FramesRawPull(a, io, &conn, mut cli, &ws, mut got)
            Assert(res == -2)
            Assert(got.Len() == 0)
            // The receiver claimed the token and closed its staged copy.
            Assert(sys.WinClaimTaken(p))
            sys.WinCloseHandle(p)
            // The frame's payload byte is still unread; drain it.
            var b: [1]u8 = [0; 1]
            Assert(cli.Read(io, mut b).Must() == 1)
        }
        // A frame whose token word names a section, no token, is refused
        // and leaves its words alone.
        keep := Trunc[uint](sys.WinStageHandle(shm.handle).value)
        var ws2: [2]uint = [shm.handle, keep]
        Assert(FramesRawPull(a, io, &conn, mut cli, &ws2, mut got) == -1)
        Assert(HandleLive(keep) && HandleLive(shm.handle))
        sys.WinCloseHandle(keep)
        var b2: [1]u8 = [0; 1]
        _ = cli.Read(io, mut b2) else { 0 }
        cli.Close()
        conn.Close()
    }
    Assert(HandleLive(shm.handle))
    Assert(ClaimCountLive() - before < 8)
}

test "WinPinProcess answers Reset for a PID no process holds" (sy: &System) {
    if Target.os != core.Os.Windows {
        return
    }
    gone := sys.WinPinProcess(0xFFFF_FFF8, sys.WinFileTimeNow())
    Assert(gone.err == core.SysErr.Reset && gone.value == 0)
}
