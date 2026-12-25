// Why: WinPipe settles who closes a staged handle with a claim token and
// releases unclaimed frames once the peer is gone; the std.sys entries
// behind both need tests of their own, apart from the pipe.
//
// What: tests for std.sys's WinClaimNew, WinClaim, WinClaimTaken,
// WinCopyRemoteHandle and WinPipePeerGone, and that each answers
// Unsupported off Windows.
//
// How: tokens and their staged copies within this process, a shared-memory
// section as a handle that is no token, and a server end and the test's
// own dial over a per-PID pipe name, one side hanging up with and without
// bytes left unread.

import std.core
import std.sys
test "WinClaim succeeds once per token across its handles and WinClaimTaken sees it" (sy: &System) {
    if Target.os != core.Os.Windows { return }
    r := sys.WinClaimNew()
    Assert(r.err == core.SysErr.None && r.value != 0)
    p := Trunc[uint](r.value)
    defer sys.WinCloseHandle(p)
    Assert(!sys.WinClaimTaken(p))
    c := Trunc[uint](sys.WinStageHandle(p).value)
    Assert(sys.WinClaim(c).err == core.SysErr.None)
    Assert(sys.WinClaim(c).err != core.SysErr.None)
    Assert(sys.WinClaim(p).err != core.SysErr.None)
    Assert(sys.WinClaimTaken(p))
    Assert(!sys.WinClaimTaken(p))
    sys.WinCloseHandle(c)
    // A handle that is no semaphore, 0 and the invalid handle never claim.
    shm := sys.VmShmCreate(4096)
    Assert(shm.err == 0)
    defer sys.VmShmClose(shm.base, shm.size, shm.handle)
    Assert(sys.WinClaim(shm.handle).err != core.SysErr.None)
    Assert(sys.WinClaim(0).err != core.SysErr.None)
    Assert(!sys.WinClaimTaken(0))
    // WinCopyRemoteHandle leaves the source open; 0 and pseudo handles fail.
    pin := PinSelf()
    Assert(pin.err == core.SysErr.None)
    ph := Trunc[uint](pin.value)
    defer sys.WinCloseHandle(ph)
    cp := sys.WinCopyRemoteHandle(ph, shm.handle)
    Assert(cp.err == core.SysErr.None && Trunc[uint](cp.value) != shm.handle)
    sys.WinCloseHandle(Trunc[uint](cp.value))
    Assert(HandleLive(shm.handle))
    Assert(sys.WinCopyRemoteHandle(ph, 0).err != core.SysErr.None)
    Assert(sys.WinCopyRemoteHandle(ph, 0xFFFF_FFFF_FFFF_FFFF).err != core.SysErr.None)
    Assert(sys.WinCopyRemoteHandle(0, shm.handle).err != core.SysErr.None)
}

test "WinPipePeerGone sees the peer hang up, with or without unread bytes" (sy: &System) {
    if Target.os != core.Os.Windows { return }
    io := sy.io
    var nbuf: [96]u8 = [0; 96]
    pname := IpcTestPipeName(mut nbuf, "claim-gone")
    var srv := ListenWinPipe(io, pname).Must()
    defer srv.Close()
    for unread in 0..2 {
        var cli := DialWinPipe(io, pname).Must()
        var conn := srv.Accept(io).Must()
        Assert(!sys.WinPipePeerGone(conn.os, conn.peer))
        Assert(!sys.WinPipePeerGone(cli.os, cli.peer))
        if unread == 1 {
            cli.WriteAll(io, "abc".AsBytes()).Must()
        }
        cli.Close()
        Assert(sys.WinPipePeerGone(conn.os, conn.peer))
        Assert(sys.WinPipePeerGone(conn.os, 0))
        conn.Close()
        // And the client's view of a server that hung up.
        var cli2 := DialWinPipe(io, pname).Must()
        var conn2 := srv.Accept(io).Must()
        if unread == 1 {
            conn2.WriteAll(io, "abc".AsBytes()).Must()
        }
        conn2.Close()
        Assert(sys.WinPipePeerGone(cli2.os, 0))
        cli2.Close()
    }
    Assert(!sys.WinPipePeerGone(0, 0))
}

test "the claim-token entries answer Unsupported off Windows" (sy: &System) {
    if Target.os == core.Os.Windows { return }
    Assert(sys.WinClaimNew().err == core.SysErr.Unsupported)
    Assert(sys.WinClaim(1).err == core.SysErr.Unsupported)
    Assert(!sys.WinClaimTaken(1))
    Assert(sys.WinCopyRemoteHandle(1, 1).err == core.SysErr.Unsupported)
    Assert(!sys.WinPipePeerGone(1, 1))
}
