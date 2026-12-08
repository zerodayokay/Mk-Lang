// Why: a WinPipe peer writes whatever bytes it likes, so a handle frame it
// forges may name a handle number that is live in the receiver; the
// receiver must neither hand that number back as a received handle nor
// close it on a failure path.
//
// What: tests that RecvHandles refuses a pushed frame the receiver did not
// opt into, with a working and with a failing allocator, leaving the named
// local handle open and the list empty.
//
// How: the accepting task writes a raw frame with the push magic whose one
// handle word is a live shared-memory handle of this process; the dialing
// side calls RecvHandles, then proves the handle still open by duplicating
// it.

import std.core
import std.mem
import std.sys

// ForgedPushFrame writes the push magic, one handle, a 4-byte payload
// length, the handle word v and the payload "data" into b: 28 bytes.
ForgedPushFrame(b: mut [28]u8, v: uint) {
    PutU32LE(b, 0, 0x4D4B_4850)
    PutU32LE(b, 4, 1)
    PutU64LE(b, 8, 4)
    PutU64LE(b, 16, u64(v))
    b[24] = 100
    b[25] = 97
    b[26] = 116
    b[27] = 97
}

// ForgeOne accepts one client on srv and writes a forged push frame naming
// v, then waits for the client to hang up.
ForgeOne(srv: mut WinPipeListener, io: Io, v: uint, err_out: mut int) {
    var conn := srv.Accept(io) else {
        *err_out = 1
        return
    }
    defer conn.Close()
    var f: [28]u8 = [0; 28]
    ForgedPushFrame(mut f, v)
    conn.WriteAll(io, &f) else {
        *err_out = 2
        return
    }
    var tail: [4]u8 = [0; 4]
    _ = conn.Read(io, mut tail) else { 0 }
}

// HandleLive reports whether h names an open handle of this process: a
// duplicate of it into this process succeeds and is closed again.
HandleLive(h: uint): bool {
    pid := WinCurrentPid() else {
        return false
    }
    d := DuplicateHandle(h, pid) else {
        return false
    }
    sys.WinCloseHandle(d)
    return true
}

// ForgedRecv runs one forged exchange: the receiver's list allocates from
// a, failing from request fail_at on (negative: never). It returns 0 when
// RecvHandles refused the frame, received nothing and left the victim open.
ForgedRecv(sy: &System, tag: str, fail_at: int): int {
    io := sy.io
    var nbuf: [96]u8 = [0; 96]
    pname := IpcTestPipeName(mut nbuf, tag)
    var srv := ListenWinPipe(io, pname).Must()
    defer srv.Close()
    shm := sys.VmShmCreate(4096)
    Assert(shm.err == 0)
    defer sys.VmShmClose(shm.base, shm.size, shm.handle)
    victim := shm.handle
    Assert(HandleLive(victim))

    fl := mem.Failing.NewFrom(sy.heap.Alloc(), fail_at)
    a := fl.Alloc()
    var got := HeapList[uint].New(a)
    defer got.Free(a)
    var forge_err := 0
    var verdict := 0
    scope sc := io.Scope() {
        sc.go ForgeOne(mut srv, io, victim, mut forge_err)
        var cli := DialWinPipe(io, pname).Must()
        defer cli.Close()
        var buf: [16]u8 = [0; 16]
        n := cli.RecvHandles(a, io, mut buf, mut got) else { -1 }
        if n >= 0 {
            verdict = 1
        }
        if got.Len() != 0 {
            verdict = 2
        }
    }
    Assert(forge_err == 0)
    if !HandleLive(victim) {
        return 3
    }
    return verdict
}

test "WinPipe.RecvHandles refuses a forged pushed handle naming a live local handle" (sy: &System) {
    if Target.os != core.Os.Windows {
        return
    }
    Assert(ForgedRecv(sy, "forged-push", -1) == 0)
}

test "WinPipe.RecvHandles never closes a forged handle when the list cannot grow" (sy: &System) {
    if Target.os != core.Os.Windows {
        return
    }
    Assert(ForgedRecv(sy, "forged-oom", 0) == 0)
}
