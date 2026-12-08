// Why: Windows AF_UNIX does not support SCM_RIGHTS handle passing, so cross-
// process IPC on Windows moves handles with DuplicateHandle over a kernel-
// authenticated named pipe. A handle number in a frame is whatever the peer
// wrote, so it is only ever resolved in the peer's own handle table, through
// the peer process held open since connect, never used as a local handle.
//
// What: WinCurrentPid, DuplicateHandle, WinPipeListener (ListenWinPipe,
// ListenWinPipeWith, Accept, Close) and WinPipe (DialWinPipe, PeerPid, Read,
// WriteAll, SendHandles, PushHandles, TrustPushedHandles, RecvHandles,
// Close).
//
// How: wraps std.sys's Win32 named-pipe and DuplicateHandle primitives into
// cancel-safe IOCP-backed channels with zero unsafe code in std.net. A frame
// is a magic, a handle count, the payload length, one 8-byte word per handle
// (a pull frame's claim token first), then the payload. SendHandles stages
// copies and a claim token in its own table and writes a pull frame; the
// receiver claims the token, then takes the copies with DuplicateHandle from
// the sender's process (DUPLICATE_CLOSE_SOURCE), and the sender closes the
// copies of a frame only after winning its token back (ipc_win_sent.mk).
// PushHandles, for a broker that may open its peer but not the reverse,
// duplicates into the peer and writes a push frame, which a receiver
// accepts only after TrustPushedHandles.

import std.core
import std.rt
import std.sys

// The push frame's magic (handle words already in the receiver's table)
// and the pull frame's (handle words in the sender's table).
const IpcPushMagic: u32 = 0x4D4B_4850
const IpcPullMagic: u32 = 0x4D4B_4851
const IpcMaxHandles: int = 64

PutU32LE(b: mut []u8, off: int, v: u32) {
    b[off] = Trunc[u8](v & 0xFF)
    b[off + 1] = Trunc[u8]((v >> 8) & 0xFF)
    b[off + 2] = Trunc[u8]((v >> 16) & 0xFF)
    b[off + 3] = Trunc[u8]((v >> 24) & 0xFF)
}

GetU32LE(b: []u8, off: int): u32 {
    return u32(b[off]) | (u32(b[off + 1]) << 8) | (u32(b[off + 2]) << 16) | (u32(b[off + 3]) << 24)
}

PutU64LE(b: mut []u8, off: int, v: u64) {
    PutU32LE(b, off, Trunc[u32](v & 0xFFFF_FFFF))
    PutU32LE(b, off + 4, Trunc[u32](v >> 32))
}

GetU64LE(b: []u8, off: int): u64 {
    return u64(GetU32LE(b, off)) | (u64(GetU32LE(b, off + 4)) << 32)
}

CheckSys(r: sys.OsResult): Error!i64 {
    return try Check(core.IoResult(value: r.value, err: r.err, os: r.os))
}

PipeReadExact(io: Io, h: uint, buf: mut []u8): Error!bool {
    var off := 0
    for off < buf.Len() {
        n := try CheckCount(core.IoRead(io, h, mut buf[off..], -1), buf.Len() - off)
        if n == 0 {
            if off == 0 {
                return false
            }
            fail Reset
        }
        off += n
    }
    return true
}

PipeWriteExact(io: Io, h: uint, data: []u8): Error!void {
    var off := 0
    for off < data.Len() {
        n := try CheckCount(core.IoWrite(io, h, data[off..], -1), data.Len() - off)
        if n == 0 {
            fail Reset
        }
        off += n
    }
}

/// Returns the current process's Windows process ID. Fails with `Unsupported`
/// outside Windows. O(1); allocates nothing.
export WinCurrentPid(): Error!u32 {
    v := try CheckSys(sys.WinCurrentPid())
    return Trunc[u32](v)
}

/// Duplicates `handle` from the current process into process `target_pid` with
/// `DUPLICATE_SAME_ACCESS`, returning the raw handle value valid inside
/// `target_pid`. The process is opened anew by its ID, so a PID reused since
/// the caller learned it names another process: to hand a handle to a
/// connected peer use `WinPipe.PushHandles`, which goes through the peer
/// process held open since connect. Fails with `Unsupported` outside Windows.
/// O(1) system calls; allocates nothing.
export DuplicateHandle(handle: uint, target_pid: u32): Error!uint {
    v := try CheckSys(sys.WinDuplicateHandle(handle, target_pid))
    return Trunc[uint](v)
}

/// A Windows named-pipe server listening at `\\.\pipe\<name>`. Linear: `Close`
/// releases it. `Send` but not `Share` so one task accepts connections at a time.
export linear struct WinPipeListener {
    next: uint
    sd: uint
    name_len: int
    name: [260]u8
    nosh: [0]Cell[u8]
}

/// A connected Windows named-pipe IPC channel supporting IOCP-backed async byte
/// I/O, kernel-authenticated peer PID queries, and `DuplicateHandle` transfer
/// through the peer process, held open from connect (`SendHandles`,
/// `PushHandles`, `RecvHandles`). Linear: `Close` releases it.
export linear struct WinPipe {
    h: uint
    // The pipe's OS handle, which h wraps.
    os: uint
    peer_pid: u32
    // The peer process, opened at connect and checked to be the one that
    // held peer_pid then; 0 when it could not be opened at all.
    peer: uint
    // peer carries PROCESS_DUP_HANDLE.
    peer_dup: bool
    // TrustPushedHandles was called.
    take_pushed: bool
    rem_data: i64
    // SendHandles' frames whose claim token is not yet seen taken.
    sent: Cell[WinSent]
    nosh: [0]Cell[u8]
}

/// Opens a Windows named-pipe server listening on `name` (`\\.\pipe\<name>`)
/// with the default security descriptor. Fails with `Unsupported` off Windows
/// or under a simulated `Io`, `InvalidAddress` for a malformed pipe path,
/// `AddrInUse` if another server already holds that name, or `Canceled`.
/// O(name.Len()) plus one runtime call; allocates nothing.
export ListenWinPipe(io: Io, name: str): Error!WinPipeListener {
    return try ListenWinPipeWith(io, name, "")
}

/// Opens a Windows named-pipe server listening on `name` (`\\.\pipe\<name>`)
/// whose every instance is guarded by the security descriptor `sddl` in SDDL
/// form (as `"D:P(A;;GA;;;SY)(A;;GA;;;OW)"`; `""` is the default descriptor),
/// so a broker decides who may connect: a client the DACL does not admit
/// fails to dial with `Os(code: 5)`. Fails as `ListenWinPipe`, and with
/// `InvalidAddress` for an SDDL string longer than 4095 UTF-16 units and
/// `Os` with the system's code for a malformed one. O(name.Len() + sddl.Len())
/// plus OS calls; allocates the security descriptor via Windows LocalAlloc
/// when `sddl` is non-empty (freed by `Close`).
export ListenWinPipeWith(io: Io, name: str, sddl: str): Error!WinPipeListener {
    try CancelPoint(io)
    if !core.IsNative(io) {
        fail Unsupported
    }
    nb := name.AsBytes()
    if nb.Len() <= 9 || nb.Len() > 259 {
        fail InvalidAddress
    }
    var sd: uint = 0
    if sddl.Len() > 0 {
        sd = Trunc[uint](try CheckSys(sys.WinPipeSecurity(sddl)))
    }
    r := sys.WinPipeCreate(name, true, sd)
    if r.err != core.SysErr.None {
        sys.WinFreeSecurity(sd)
        _ = try CheckSys(r)
    }
    var buf: [260]u8 = [0; 260]
    (mut buf[0..nb.Len()]).CopyFrom(nb)
    return WinPipeListener(next: Trunc[uint](r.value), sd: sd, name_len: nb.Len(), name: buf, nosh: [])
}

// PinPeer holds the process at the other end of the connected pipe end h
// open: at, a WinFileTimeNow reading taken once this side saw the
// connection, bounds the process's creation time, so a process created
// after at, or one that has exited, is refused with Reset. The pipe tells
// only the peer's PID, never when that PID's process opened its end, so a
// PID reused before at is not caught when its first process exited while
// another process kept its pipe end (a client that connected before Accept
// saw it, a server whose instance outlived it): Accept's and DialWinPipe's
// docs say so. A peer this process may not open at all gives peer 0: the
// pipe works and handle transfer fails with Os(code: 5).
PinPeer(h: uint, server: bool, at: u64): Error!WinPipe {
    pid := sys.WinPipePeerPid(h, server)
    if pid.err != core.SysErr.None {
        sys.WinCloseHandle(h)
        _ = try CheckSys(pid)
    }
    pin := sys.WinPinProcess(Trunc[u32](pid.value), at)
    var peer: uint = 0
    if pin.err == core.SysErr.None {
        peer = Trunc[uint](pin.value)
    } else if pin.err != core.SysErr.Denied {
        sys.WinCloseHandle(h)
        _ = try CheckSys(pin)
    }
    rh := rt.NewPipeHandle(h)
    if rh == 0 {
        sys.WinCloseHandle(peer)
        sys.WinCloseHandle(h)
        fail OutOfMemory
    }
    return WinPipe(h: rh, os: h, peer_pid: Trunc[u32](pid.value), peer: peer, peer_dup: peer != 0 && pin.os == 1, take_pushed: false, rem_data: 0, sent: Cell[WinSent].New(SentNew()), nosh: [])
}

/// Waits for and accepts one client connection on `self`, returning a connected
/// `WinPipe` with its kernel-verified `PeerPid`, whose process it holds open:
/// the process holding that PID when `Accept` saw the connection, created no
/// later. A client connects before `Accept` sees it, long before when it
/// connects before `Accept` runs; if in between it exits while another
/// process keeps its pipe end, and its PID is reused, the held process is
/// the PID's new owner, so a broker that hands handles to clients accepts
/// promptly and guards the pipe with `ListenWinPipeWith`.
/// Fails with `Canceled`, `Unsupported`, `Reset` when the client exited
/// before it could be held, or `Os`. O(1) runtime calls besides any wait;
/// allocates one runtime pipe handle slot.
export WinPipeListener.Accept(mut self, io: Io): Error!WinPipe {
    try CancelPoint(io)
    if !core.IsNative(io) {
        fail Unsupported
    }
    pname := str.From(self.name[0..self.name_len]) else {
        fail InvalidAddress
    }
    var inst := self.next
    self.next = 0
    if inst == 0 {
        h := try CheckSys(sys.WinPipeCreate(pname, false, self.sd))
        inst = Trunc[uint](h)
    }
    var ov: [4]u64 = [0; 4]
    beg := sys.WinPipeConnectBegin(inst, mut ov)
    if beg.err != core.SysErr.None {
        sys.WinCloseHandle(inst)
        _ = try CheckSys(beg)
    }
    if beg.value == 0 {
        ev := Trunc[uint](beg.os)
        ev_h := rt.NewHandle(ev, false)
        if ev_h == 0 {
            _ = sys.WinPipeConnectEnd(inst, mut ov, true)
            sys.WinCloseHandle(ev)
            sys.WinCloseHandle(inst)
            fail OutOfMemory
        }
        w := rt.ReadyHandle(io, ev_h, 0)
        done := sys.WinPipeConnectEnd(inst, mut ov, w.err != core.SysErr.None)
        _ = rt.CloseRuntimeHandle(ev_h)
        if w.err != core.SysErr.None {
            sys.WinCloseHandle(inst)
            _ = try Check(w)
        }
        if done.err != core.SysErr.None {
            sys.WinCloseHandle(inst)
            _ = try CheckSys(done)
        }
    }
    at := sys.WinFileTimeNow()
    nxt := sys.WinPipeCreate(pname, false, self.sd)
    if nxt.err == core.SysErr.None {
        self.next = Trunc[uint](nxt.value)
    }
    return try PinPeer(inst, true, at)
}

/// Closes the listening pipe and any standby instance. Never fails. O(1) OS
/// calls; allocates nothing.
export WinPipeListener.Close(self) {
    WinPipeListener(next, sd, name_len: _, name: _, nosh: _) := self
    if next != 0 {
        sys.WinCloseHandle(next)
    }
    sys.WinFreeSecurity(sd)
}

/// Connects to an existing Windows named pipe at `name` (`\\.\pipe\<name>`),
/// retrying `ERROR_PIPE_BUSY` until connected or canceled, and holds the
/// server process open: the process holding the server's PID once connected,
/// created no later (a server that exited while another process kept its
/// pipe instance, its PID since reused, is not told apart). Fails with
/// `Unsupported` off Windows or under a simulated `Io`, `Refused` if nothing
/// is listening, `Os(code: 5)` when the pipe's security descriptor does not
/// admit this process, `Reset` when the server exited before it could be
/// held, or `Canceled`. O(retries) runtime calls while busy; allocates one
/// runtime pipe handle slot.
export DialWinPipe(io: Io, name: str): Error!WinPipe {
    try CancelPoint(io)
    if !core.IsNative(io) {
        fail Unsupported
    }
    for {
        try CancelPoint(io)
        r := sys.WinPipeDialOnce(name)
        if r.err == core.SysErr.None {
            return try PinPeer(Trunc[uint](r.value), false, sys.WinFileTimeNow())
        }
        if r.err == core.SysErr.Other && r.os == 231 {
            io.Sleep(core.DurationOf(5_000_000)) else {
                fail Canceled
            }
            continue
        }
        _ = try CheckSys(r)
    }
}

/// Returns the kernel-authenticated process ID of the connected peer. The
/// process is held open from connect, so the ID names it until `Close`. O(1);
/// allocates nothing.
export WinPipe.PeerPid(&self): u32 {
    return self.peer_pid
}

/// Reads up to `buf.Len()` bytes from the pipe. Returns 0 on EOF. Fails with
/// `Canceled`, `Reset`, `Closed`, or `Os`. One runtime call; allocates
/// nothing.
export WinPipe.Read(mut self, io: Io, buf: mut []u8): Error!int {
    try CancelPoint(io)
    if buf.Len() == 0 {
        return 0
    }
    max := if self.rem_data > 0 && i64(buf.Len()) > self.rem_data {
        int(self.rem_data)
    } else {
        buf.Len()
    }
    n := try CheckCount(core.IoRead(io, self.h, mut buf[0..max], -1), max)
    if self.rem_data > 0 {
        self.rem_data -= i64(n)
    }
    return n
}

/// Writes every byte of `data` to the pipe. Fails with `Canceled`, `Reset`,
/// `Closed`, or `Os`. O(data.Len()) across runtime calls; allocates nothing.
export WinPipe.WriteAll(&self, io: Io, data: []u8): Error!void {
    try CancelPoint(io)
    try PipeWriteExact(io, self.h, data)
}

// PipeWriteSome writes every byte of data, setting wrote once any byte
// may have left: after a write that moved bytes, and after a canceled
// write, which may have moved a prefix it does not count.
PipeWriteSome(io: Io, h: uint, data: []u8, wrote: mut bool): Error!void {
    var off := 0
    for off < data.Len() {
        r := core.IoWrite(io, h, data[off..], -1)
        if r.err == core.SysErr.Canceled {
            *wrote = true
        }
        n := try CheckCount(r, data.Len() - off)
        if n == 0 {
            fail Reset
        }
        *wrote = true
        off += n
    }
}

// FrameWrite writes a frame of magic whose header counts count handles,
// then the words of ws (a pull frame's token first), then data; wrote is
// set once any byte of the frame has left.
FrameWrite(io: Io, h: uint, magic: u32, count: int, ws: []uint, data: []u8, wrote: mut bool): Error!void {
    var frame: [536]u8 = [0; 536]
    PutU32LE(mut frame, 0, magic)
    PutU32LE(mut frame, 4, Trunc[u32](count))
    PutU64LE(mut frame, 8, Trunc[u64](data.Len()))
    for i, w in ws {
        PutU64LE(mut frame, 16 + i * 8, u64(w))
    }
    try PipeWriteSome(io, h, frame[0..16 + ws.Len() * 8], wrote)
    try PipeWriteSome(io, h, data, wrote)
}

/// Sends `handles` (1 to 64 OS handles of this process, which stay the
/// caller's) with `data` in one framed message for the peer's `RecvHandles`,
/// which takes each with `DuplicateHandle` from this process: the frame names
/// copies staged in this process's own table and a claim token, and the
/// peer that claims the token takes the copies and closes them here, so the
/// caller may close `handles` as soon as this returns. Copies the peer never
/// claims are closed by a failed send that won the token back, and by
/// `Close` once the peer has hung up or exited, for the 16 most recent
/// unclaimed frames (128 handles at most); copies of older unclaimed
/// frames, and of any when the peer is still connected at `Close`, stay for
/// the peer to take. A peer that reads a frame whose token was won back gets
/// `Reset`. The peer must be able to open this process for
/// `PROCESS_DUP_HANDLE` (the same user and integrity level, or more
/// privileged); a sandboxed peer that cannot gets handles from its broker's
/// `PushHandles` instead. Fails with `Os(code: 0)` for an empty `data` or a
/// count outside 1 to 64, `Unsupported` off Windows, and `Os` when a handle
/// cannot be duplicated. After a failure once part of the frame was written
/// the pipe is out of step: close it. O(data.Len() + handles.Len()) across
/// runtime calls; allocates nothing on the Mk heap.
export WinPipe.SendHandles(&self, io: Io, data: []u8, handles: []uint): Error!void {
    if data.Len() == 0 || handles.Len() == 0 || handles.Len() > IpcMaxHandles {
        fail Os(code: 0)
    }
    try CancelPoint(io)
    if !core.IsNative(io) {
        fail Unsupported
    }
    var s := self.sent.Load()
    SentSweep(mut s)
    self.sent.Store(s)
    tok := try CheckSys(sys.WinClaimNew())
    p := Trunc[uint](tok)
    ts := sys.WinStageHandle(p)
    if ts.err != core.SysErr.None {
        sys.WinCloseHandle(p)
        _ = try CheckSys(ts)
    }
    // words[0] is the token's staged copy, words[1..] the staged handles.
    var words: [65]uint = [0; 65]
    words[0] = Trunc[uint](ts.value)
    var count := 0
    for h in handles {
        st := sys.WinStageHandle(h)
        if st.err != core.SysErr.None {
            for j in 0..count + 1 {
                sys.WinCloseHandle(words[j])
            }
            sys.WinCloseHandle(p)
            _ = try CheckSys(st)
        }
        count += 1
        words[count] = Trunc[uint](st.value)
    }
    var wrote := false
    FrameWrite(io, self.h, IpcPullMagic, count, words[0..count + 1], data, mut wrote) else err {
        var s2 := self.sent.Load()
        SentSettle(mut s2, p, words[0], words[1..count + 1], wrote)
        self.sent.Store(s2)
        fail err
    }
    var s3 := self.sent.Load()
    SentAdd(mut s3, p, words[0], words[1..count + 1])
    self.sent.Store(s3)
}

/// Duplicates `handles` (1 to 64 OS handles of this process, which stay the
/// caller's) into the peer process held since connect and sends their numbers
/// in the peer's table with `data` in one framed message. For a broker whose
/// peer cannot open it (a sandboxed child): the peer must have called
/// `TrustPushedHandles`, or its `RecvHandles` refuses the frame. Fails with
/// `Os(code: 0)` as `SendHandles`, `Os(code: 5)` when this process may not
/// duplicate into the peer, `Unsupported` off Windows, and `Os` when a handle
/// cannot be duplicated. The duplicates made in the peer are closed there
/// when no byte of the frame was written; once any was, they are the peer's
/// (it may already hold them), and the pipe is out of step: close it.
/// O(data.Len() + handles.Len()) across runtime calls; allocates nothing on
/// the Mk heap.
export WinPipe.PushHandles(&self, io: Io, data: []u8, handles: []uint): Error!void {
    if data.Len() == 0 || handles.Len() == 0 || handles.Len() > IpcMaxHandles {
        fail Os(code: 0)
    }
    try CancelPoint(io)
    if !core.IsNative(io) {
        fail Unsupported
    }
    if !self.peer_dup {
        fail Os(code: 5)
    }
    var dups: [64]uint = [0; 64]
    var count := 0
    for h in handles {
        d := sys.WinPushHandle(self.peer, h)
        if d.err != core.SysErr.None {
            for j in 0..count {
                sys.WinDropRemoteHandle(self.peer, dups[j])
            }
            _ = try CheckSys(d)
        }
        dups[count] = Trunc[uint](d.value)
        count += 1
    }
    var wrote := false
    FrameWrite(io, self.h, IpcPushMagic, count, dups[0..count], data, mut wrote) else err {
        if !wrote {
            for j in 0..count {
                sys.WinDropRemoteHandle(self.peer, dups[j])
            }
        }
        fail err
    }
}

/// Lets `RecvHandles` accept frames from the peer's `PushHandles`, whose
/// handle words are taken as handles of this process as written. Call it
/// only on a pipe to a broker this process trusts (its `PeerPid` checked):
/// a peer that is trusted can name any handle of this process. O(1);
/// allocates nothing.
export WinPipe.TrustPushedHandles(mut self) {
    self.take_pushed = true
}

/// Receives a handle frame sent by `SendHandles` (or by `PushHandles`, once
/// `TrustPushedHandles` was called), pushing the received handles, new
/// handles of this process the caller owns, onto `into` and reading up to
/// `buf.Len()` payload bytes into `buf`. Returns 0 on EOF. Any unread payload
/// bytes remain available to subsequent `Read` or `RecvHandles` calls. A
/// `SendHandles` frame's words are taken from the sender's table with
/// `DuplicateHandle`, once its claim token is won, so a number the peer
/// forged never names a handle of this process. Fails with `Os(code: 0)` for
/// an empty `buf`, `Reset` for a malformed frame, a push frame this pipe does
/// not trust or a pull frame whose token cannot be claimed (the sender took
/// it back, or the word names no token; nothing the frame names is touched),
/// `Os(code: 5)` when this process may not take handles from the
/// peer, `Os` when a word names no handle of the sender (every handle the
/// frame named is then closed), and `OutOfMemory` when `into` cannot grow
/// (the received handles are closed). O(buf.Len() + handles received) across
/// runtime calls; allocates only when growing `into` on `a`.
export WinPipe.RecvHandles(mut self, a: &Alloc, io: Io, buf: mut []u8, into: mut HeapList[uint]): Error!int {
    if buf.Len() == 0 {
        fail Os(code: 0)
    }
    try CancelPoint(io)
    if !core.IsNative(io) {
        fail Unsupported
    }
    if self.rem_data > 0 {
        return try self.Read(io, buf)
    }
    var hdr: [16]u8 = [0; 16]
    if !(try PipeReadExact(io, self.h, mut hdr)) {
        return 0
    }
    magic := GetU32LE(&hdr, 0)
    count := int(GetU32LE(&hdr, 4))
    data_len := Cast[i64](GetU64LE(&hdr, 8))
    if (magic != IpcPullMagic && magic != IpcPushMagic) || count <= 0 || count > IpcMaxHandles || data_len <= 0 {
        fail Reset
    }
    if magic == IpcPushMagic && !self.take_pushed {
        fail Reset
    }
    // A pull frame's first word is its claim token, the handles follow.
    lead := if magic == IpcPullMagic { 1 } else { 0 }
    var raw_hs: [520]u8 = [0; 520]
    if !(try PipeReadExact(io, self.h, mut raw_hs[0..(count + lead) * 8])) {
        fail Reset
    }
    var got: [64]uint = [0; 64]
    if magic == IpcPushMagic {
        for i in 0..count {
            got[i] = Trunc[uint](GetU64LE(&raw_hs, i * 8))
        }
    } else {
        if !self.peer_dup {
            fail Os(code: 5)
        }
        // Claim the frame before touching any word: a token the sender won
        // back (or a word naming no token) leaves every word alone.
        tword := Trunc[uint](GetU64LE(&raw_hs, 0))
        tc := sys.WinCopyRemoteHandle(self.peer, tword)
        if tc.err != core.SysErr.None {
            fail Reset
        }
        claimed := sys.WinClaim(Trunc[uint](tc.value)).err == core.SysErr.None
        sys.WinCloseHandle(Trunc[uint](tc.value))
        if !claimed {
            fail Reset
        }
        sys.WinDropRemoteHandle(self.peer, tword)
        for i in 0..count {
            r := sys.WinPullHandle(self.peer, Trunc[uint](GetU64LE(&raw_hs, (i + 1) * 8)))
            if r.err != core.SysErr.None {
                for j in 0..i {
                    sys.WinCloseHandle(got[j])
                }
                for j in i + 1..count {
                    sys.WinDropRemoteHandle(self.peer, Trunc[uint](GetU64LE(&raw_hs, (j + 1) * 8)))
                }
                _ = try CheckSys(r)
            }
            got[i] = Trunc[uint](r.value)
        }
    }
    into.Extend(a, got[0..count]) else {
        for j in 0..count {
            sys.WinCloseHandle(got[j])
        }
        fail OutOfMemory
    }
    want := if i64(buf.Len()) > data_len { int(data_len) } else { buf.Len() }
    n := try CheckCount(core.IoRead(io, self.h, mut buf[0..want], -1), want)
    if n == 0 {
        fail Reset
    }
    self.rem_data = data_len - i64(n)
    return n
}

/// Closes the pipe handle and releases the peer process. The copies staged
/// by `SendHandles` frames the peer never claimed are closed when the peer
/// has hung up or exited; while it is still connected they stay for it to
/// take. Never fails. O(unclaimed frames) OS calls; allocates nothing.
export WinPipe.Close(self) {
    WinPipe(h, os, peer_pid: _, peer, peer_dup: _, take_pushed: _, rem_data: _, sent, nosh: _) := self
    var s := sent.Load()
    SentSweep(mut s)
    gone := s.n > 0 && sys.WinPipePeerGone(os, peer)
    SentFinish(mut s, gone)
    sys.WinCloseHandle(peer)
    _ = rt.CloseRuntimeHandle(h)
}
