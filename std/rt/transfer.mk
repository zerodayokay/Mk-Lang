// Why: std.net needs zero-copy vectored socket writes and OS-accelerated
// file-to-socket transfers without exposing raw pointers or unsafe blocks in
// std.net itself.
//
// What: SockWriteVectored and SockSendFile (std-internal).
//
// How: SockWriteVectored packs up to 64 non-empty slices into a stack array
// of (base, len) u64 pairs (struct iovec layout) and submits it through
// core.IoRouteSendV (so native sockets use sendmsg/WSASend on the poller
// while std.sim and Recorders answer Unsupported and fall back to core.IoSend).
// SockSendFile uses Linux sendfile(2) on native file/socket pairs (through the
// blocking pool on io_uring where sockets are blocking, or inline non-blocking
// sendfile plus IoReadyWrite on epoll) and answers Unsupported on other targets
// or non-native Io implementations so std.net falls back to IoRead/SendAll.

import std.core
import std.raw
import std.sys

// MaxIovBatch bounds the stack iovec array per SockWriteVectored call.
const MaxIovBatch: int = 64

// UnsupportedCallJob answers Unsupported if a direct Io ever invokes job
// directly for a poller-routed op.
UnsupportedCallJob(a: *core.IoCallArgs) {
    Answer(a, core.IoResult(value: 0, err: core.SysErr.Unsupported, os: 0))
}

/// SockWriteVectored sends a batch of up to 64 non-empty slices starting from
/// bufs[start_buf][start_off..] on socket h using a single OS vectored write
/// (sendmsg on Linux/macOS, overlapped WSASend on Windows). Returns the byte
/// count written (which may be partial), or Unsupported on non-native Io
/// implementations (std.sim, Recorder, Replayer) so callers fall back cleanly.
/// Allocates nothing.
export SockWriteVectored(
    io: Io,
    h: uint,
    bufs: [][]u8,
    start_buf: int,
    start_off: int,
): core.IoResult {
    if !IsNativeSocket(h) {
        return core.IoResult(value: 0, err: core.SysErr.Unsupported, os: 0)
    }
    var iov: [128]u64 = [0; 128]
    var n := 0
    var i := start_buf
    var off := start_off
    for i < bufs.Len() && n < MaxIovBatch {
        s := bufs[i]
        if off < s.Len() {
            sub := s[off..]
            iov[n * 2] = u64(raw.Addr(raw.Data(sub)))
            iov[n * 2 + 1] = Trunc[u64](sub.Len())
            n += 1
        }
        i += 1
        off = 0
    }
    if n == 0 {
        return core.IoResult(value: 0, err: core.SysErr.None, os: 0)
    }
    var a := CallOf(core.IoOpWriteVectored, core.IoRouteSendV, h, UnsupportedCallJob)
    unsafe "iov lives on this stack frame until Run returns" {
        a.p = raw.PtrCast[u64, u8](raw.Data(&iov))
    }
    a.pn = n
    return Run(io, mut a)
}

// IsNativeRegularFile reports whether h is a live native regular-file handle.
IsNativeRegularFile(h: uint): bool {
    if h == 0 {
        return false
    }
    unsafe "h is a live runtime handle" {
        return (*Rec(h)).kind == 1
    }
}

// SendFilePoolJob runs Linux sendfile(2) on the blocking pool for blocking
// io_uring sockets, polling a.stop between chunks.
SendFilePoolJob(a: *core.IoCallArgs) {
    var sock: uint = 0
    var file: uint = 0
    var off: i64 = 0
    var n: i64 = 0
    var stop := raw.Null[u32]()
    unsafe "a is the call's live record" {
        sock = (*a).os
        file = Trunc[uint]((*a).w.a)
        off = (*a).w.b
        n = (*a).w.c
        stop = (*a).stop
    }
    Answer(a, IoOf(sys.SocketSendFile(sock, file, off, n, stop)))
}

// SendFileNowJob runs one non-blocking Linux sendfile(2) step on epoll sockets.
SendFileNowJob(a: *core.IoCallArgs) {
    var sock: uint = 0
    var file: uint = 0
    var off: i64 = 0
    var n: i64 = 0
    unsafe "a is the call's live record" {
        sock = (*a).os
        file = Trunc[uint]((*a).w.a)
        off = (*a).w.b
        n = (*a).w.c
    }
    Answer(a, IoOf(sys.SocketSendFileNow(sock, file, off, n)))
}

// WaitWriteReady waits on the poller until socket h is writable.
WaitWriteReady(io: Io, h: uint): core.IoResult {
    var a := CallOf(core.IoOpReady, core.IoRouteReady, h, UnsupportedCallJob)
    a.w.a = i64(core.IoReadyWrite)
    return Run(io, mut a)
}

/// SockSendFile transfers up to len bytes from file_h at offset off onto
/// socket sock_h using Linux sendfile(2) without modifying file_h's offset.
/// Returns Unsupported on non-Linux targets, non-native handles, non-native Io
/// implementations (std.sim, Recorder, Replayer), or filesystems that refuse
/// sendfile, so callers fall back to IoRead/SendAll. Allocates nothing.
export SockSendFile(io: Io, sock_h: uint, file_h: uint, off: i64, len: i64): core.IoResult {
    if Target.os != Os.Linux {
        return core.IoResult(value: 0, err: core.SysErr.Unsupported, os: 0)
    }
    if !IsNativeSocket(sock_h) || !IsNativeRegularFile(file_h) {
        return core.IoResult(value: 0, err: core.SysErr.Unsupported, os: 0)
    }
    var file_os: uint = 0
    unsafe "file_h is a live native regular-file handle" {
        file_os = (*Rec(file_h)).os
    }
    if sys.PollSupports(sys.OpOpen) {
        // io_uring backend: sockets are blocking, so sendfile runs on the
        // wait pool (IoRoutePoolWait / OnPoolWait) with stop-word cancellation
        // so slow peers cannot starve bounded disk/metadata pool threads.
        var a := CallOf(core.IoOpSendFile, core.IoRoutePoolWait, sock_h, SendFilePoolJob)
        a.w.a = Trunc[i64](file_os)
        a.w.b = off
        a.w.c = len
        return Run(io, mut a)
    }
    // epoll backend: sockets are O_NONBLOCK; try sendfile inline and wait for
    // writability on EAGAIN without taking a pool thread.
    var sent: i64 = 0
    for sent < len {
        var a := CallOf(core.IoOpSendFile, core.IoRouteChecked, sock_h, SendFileNowJob)
        a.w.a = Trunc[i64](file_os)
        a.w.b = off + sent
        a.w.c = len - sent
        r := Run(io, mut a)
        if r.err != core.SysErr.None {
            if r.err == core.SysErr.Unsupported && sent > 0 {
                return core.IoResult(value: 0, err: core.SysErr.Other, os: r.os)
            }
            return r
        }
        if r.value == -1 {
            w := WaitWriteReady(io, sock_h)
            if w.err != core.SysErr.None {
                return w
            }
            continue
        }
        if r.value == 0 {
            break
        }
        sent += r.value
    }
    return core.IoResult(value: sent, err: core.SysErr.None, os: 0)
}
