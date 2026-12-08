// Why: vectored socket writes on Windows need overlapped WSASend over an array
// of WSABUF descriptors without growing poll_iocp.mk past the file-size cap.
//
// What: SubmitSendV, the IOCP submission path for OpSendV.
//
// How: converts the caller's (base, len) u64 pairs (struct iovec layout) into
// up to 64 stack WSABUF records ({u32 len, pad, *u8 buf}), clips the total
// batch byte length to MaxIo so the u32 completion count never overflows, and
// calls overlapped WSASend on op.h with SkipSockets fast-path handling.

import std.core
import std.raw

// MaxSendVBufs caps the stack WSABUF batch per WSASend call.
const MaxSendVBufs: int = 64

// SubmitSendV issues an overlapped WSASend for op (OpSendV): op.buf points to
// op.len (base, len) u64 pairs live until completion; Winsock captures the
// stack WSABUF array before WSASend returns.
SubmitSendV(op: *Op, o: *u8): bool {
    unsafe "op is the caller's pending operation; op.buf holds op.len (base, len) u64 pairs" {
        if !WinsockReady() {
            (*op).res = FailWith(core.SysErr.Other)
            return false
        }
        var nbufs := (*op).len
        if nbufs <= 0 {
            (*op).res = Ok(0)
            return false
        }
        if nbufs > MaxSendVBufs {
            nbufs = MaxSendVBufs
        }
        var wb: [128]u64 = [0; 128]
        var total := 0
        var used := 0
        iov := raw.PtrCast[u8, u64]((*op).buf)
        for i in 0..nbufs {
            base := raw.Read(raw.Offset(iov, i * 2))
            blen := raw.Read(raw.Offset(iov, i * 2 + 1))
            if blen == 0 {
                continue
            }
            var chunk := MaxIo - total
            if chunk <= 0 {
                break
            }
            if blen < Trunc[u64](chunk) {
                chunk = Trunc[int](blen)
            }
            wb[used * 2] = Trunc[u64](chunk)
            wb[used * 2 + 1] = base
            used += 1
            total += chunk
            if total >= MaxIo {
                break
            }
        }
        if used == 0 {
            (*op).res = Ok(0)
            return false
        }
        bufs := raw.PtrCast[u64, u8](raw.Data(wb[..]))
        count := raw.PtrCast[u8, u32](raw.Offset(o, OsCount))
        f := raw.Read(raw.PtrCast[u64, fn(uint, *u8, u32, *u32, u32, *u8, *u8): i32](WsFn(WsSend)))
        r := f((*op).h, bufs, Trunc[u32](used), count, 0, o, raw.Null[u8]())
        if r == 0 {
            if SkipSockets() {
                (*op).res = Ok(i64(Get32(o, OsCount)))
                return false
            }
            return true
        }
        e := WsaError()
        if e == WsaIoPending {
            return true
        }
        (*op).res = Fail(e)
        return false
    }
}
