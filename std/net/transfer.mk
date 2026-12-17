// Why: HTTP and application servers write header/body pairs and static files
// at high throughput without extra copies, while keeping full parity over TLS
// transports and std.sim.
//
// What: Stream.WriteVectored, Conn.WriteVectored, Stream.SendFile and
// Conn.SendFile.
//
// How: WriteVectored routes socket handles through rt.SockWriteVectored
// (sendmsg on Linux/macOS, WSASend on Windows), advancing across partial
// writes and empty buffers until all bytes are sent, and falls back to
// core.IoSend under std.sim, Recorders or boxed Conn transports. SendFile
// routes native file/socket pairs through rt.SockSendFile (Linux sendfile(2))
// and falls back to a 32 KiB stack-buffered core.IoRead -> SendAll/WriteAll
// loop everywhere else (Windows, macOS, TLS Conn, std.sim), never mutating the
// file's cursor and allocating no heap memory.

import std.core
import std.fs
import std.rt

// RemainingBytes sums the unread byte length across bufs starting at (bi, bo).
RemainingBytes(bufs: [][]u8, bi: int, bo: int): int {
    var total := 0
    var i := bi
    var off := bo
    for i < bufs.Len() {
        if off < bufs[i].Len() {
            total += bufs[i].Len() - off
        }
        i += 1
        off = 0
    }
    return total
}

// SendVectored writes every byte of bufs on socket handle h using OS vectored
// writes when supported, advancing across partial writes, and falling back to
// SendAll when the Io does not support vectored calls (std.sim, Recorder).
SendVectored(io: Io, h: uint, bufs: [][]u8): Error!int {
    var bi := 0
    var bo := 0
    for bi < bufs.Len() && bufs[bi].Len() == 0 {
        bi += 1
    }
    if bi >= bufs.Len() {
        try CancelPoint(io)
        return 0
    }
    var total := 0
    for bi < bufs.Len() {
        r := rt.SockWriteVectored(io, h, bufs, bi, bo)
        if r.err == core.SysErr.Unsupported {
            for bi < bufs.Len() {
                if bo < bufs[bi].Len() {
                    sub := bufs[bi][bo..]
                    try SendAll(io, h, sub)
                    total += sub.Len()
                }
                bi += 1
                bo = 0
            }
            return total
        }
        rem := RemainingBytes(bufs, bi, bo)
        n := try CheckCount(r, rem)
        if n == 0 {
            fail Os(code: 0)
        }
        total += n
        var adv := n
        for adv > 0 && bi < bufs.Len() {
            avail := bufs[bi].Len() - bo
            if adv < avail {
                bo += adv
                adv = 0
            } else {
                adv -= avail
                bi += 1
                bo = 0
                for bi < bufs.Len() && bufs[bi].Len() == 0 {
                    bi += 1
                }
            }
        }
    }
    return total
}

// SendFileSock transfers up to len bytes from file_h at offset onto socket h,
// using Linux sendfile(2) when available and falling back to a 32 KiB stack
// buffer via core.IoRead + SendAll elsewhere (including std.sim).
SendFileSock(io: Io, sock_h: uint, file_h: uint, offset: i64, len: i64): Error!i64 {
    if offset < 0 || len < 0 {
        try CancelPoint(io)
        fail Os(code: 22)
    }
    if len == 0 {
        try CancelPoint(io)
        return 0
    }
    r := rt.SockSendFile(io, sock_h, file_h, offset, len)
    if r.err != core.SysErr.Unsupported {
        n := try Check(r)
        if n < 0 || n > len {
            fail Os(code: 0)
        }
        return n
    }
    var buf: [32768]u8 = [0; 32768]
    var sent: i64 = 0
    for sent < len {
        want := if len - sent > 32768 { 32768 } else { int(len - sent) }
        got := try CheckCount(core.IoRead(io, file_h, mut buf[0..want], offset + sent), want)
        if got == 0 {
            break
        }
        try SendAll(io, sock_h, buf[0..got])
        sent += i64(got)
    }
    return sent
}

/// Sends every byte of bufs in order using OS vectored writes (sendmsg on
/// Linux/macOS, WSASend on Windows), looping over partial writes and empty
/// slices, and returns the total byte count sent. Under std.sim or a Recorder
/// it sends each slice through io's send entry. On Canceled an unknown prefix
/// was sent: close the stream. O(bytes) plus one runtime call per write;
/// allocates nothing.
export Stream.WriteVectored(&self, io: Io, bufs: [][]u8): Error!int {
    return try SendVectored(io, self.h, bufs)
}

/// Sends every byte of bufs in order before any other write on this Conn sends
/// one, using OS vectored writes for socket-backed connections and sequential
/// transport WriteAll calls for boxed transports (such as TLS), and returns
/// the total byte count sent. On Canceled an unknown prefix was sent: close
/// the connection. O(bytes); allocates nothing.
export Conn.WriteVectored(&self, io: Io, bufs: [][]u8): Error!int {
    g := try self.writes.Lock(io)
    defer g.Unlock()
    if self.box.IsNone() {
        return try SendVectored(io, self.sock, bufs)
    }
    f := self.do_write
    var total := 0
    var any := false
    for s in bufs {
        if s.Len() == 0 {
            continue
        }
        any = true
        try f(self, io, s)
        total += s.Len()
    }
    if !any {
        try CancelPoint(io)
    }
    return total
}

/// Transfers up to len bytes from file starting at offset onto the stream
/// without changing file's read position, stopping early at end of file and
/// returning the number of bytes sent. Uses Linux sendfile(2) when available
/// and a zero-allocation stack-buffered read/write loop on Windows, macOS,
/// and std.sim. Errors: Reset, Canceled, Closed, Os (code 22 for negative
/// offset or len). O(len); allocates no heap memory.
export Stream.SendFile(&self, io: Io, file: &fs.File, offset: i64, len: i64): Error!i64 {
    return try SendFileSock(io, self.h, file.IoHandle(), offset, len)
}

/// Transfers up to len bytes from file starting at offset onto this Conn
/// before any other write on this Conn sends one, without changing file's read
/// position, stopping early at end of file and returning the number of bytes
/// sent. Uses Linux sendfile(2) for socket-backed connections when available,
/// and a zero-allocation 32 KiB stack-buffered read/write loop on Windows,
/// macOS, boxed transports (such as TLS), and std.sim. Errors: Reset,
/// Canceled, Closed, Os (code 22 for negative offset or len). O(len);
/// allocates no heap memory.
export Conn.SendFile(&self, io: Io, file: &fs.File, offset: i64, len: i64): Error!i64 {
    g := try self.writes.Lock(io)
    defer g.Unlock()
    file_h := file.IoHandle()
    if self.box.IsNone() {
        return try SendFileSock(io, self.sock, file_h, offset, len)
    }
    if offset < 0 || len < 0 {
        try CancelPoint(io)
        fail Os(code: 22)
    }
    if len == 0 {
        try CancelPoint(io)
        return 0
    }
    f := self.do_write
    var buf: [32768]u8 = [0; 32768]
    var sent: i64 = 0
    for sent < len {
        want := if len - sent > 32768 { 32768 } else { int(len - sent) }
        got := try CheckCount(core.IoRead(io, file_h, mut buf[0..want], offset + sent), want)
        if got == 0 {
            break
        }
        try f(self, io, buf[0..got])
        sent += i64(got)
    }
    return sent
}
