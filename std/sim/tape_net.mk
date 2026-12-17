// Why: UDP datagram and DNS resolution entries of the Recorder/Replayer tape
// carry address-prefixed payloads and non-blocking call wrappers that form a
// self-contained networking subset of TapeTable.
//
// What: TUdp, TSendTo, TUdpConnect, TTryRecvFrom, TRecvFrom, and TResolve.
//
// How: digests address and buffer-length inputs, replays logged datagrams and
// address lists via Take/TakeV/TakeV2, or forwards to the inner Io and logs
// the result with Post/Post2.

import std.core
import std.raw

TUdp(io: Io, addr: core.IoAddr): core.IoResult {
    d := FnvAddr(FnvSeed, addr)
    m := ModeOf(io)
    var nil := NoOut()
    if !m.ok {
        return Dead()
    }
    if m.replay {
        return Take(io, OUdp, 0, d, mut nil, HNew)
    }
    r := core.IoUdp(m.inner, addr)
    Post(io, m, OUdp, 0, d, r, &nil)
    return r
}

TSendTo(io: Io, h: uint, data: []u8, to: core.IoAddr): core.IoResult {
    d := FnvAddr(Digest(FnvSeed, data), to)
    m := ModeOf(io)
    var nil := NoOut()
    if !m.ok {
        return Dead()
    }
    if m.replay {
        return TakeV(
            io,
            OSendTo,
            h,
            d,
            mut nil,
            HNone,
            Bound(max: i64(data.Len()), hdr: 0, unit: 0),
        )
    }
    r := core.IoSendTo(m.inner, h, data, to)
    Post(io, m, OSendTo, h, d, r, &nil)
    return r
}

TUdpConnect(io: Io, a: *core.IoCallArgs): core.IoResult {
    var h: uint = 0
    var to := Zero[core.IoAddr]()
    var has_addr := false
    unsafe "a is the caller's record, live until this returns" {
        h = (*a).h
        if (*a).pn >= SizeOf[core.IoAddr]() {
            to = raw.Read(raw.PtrCast[u8, core.IoAddr]((*a).p))
            has_addr = true
        }
    }
    d := if has_addr { FnvAddr(FnvSeed, to) } else { FnvSeed }
    m := ModeOf(io)
    var nil := NoOut()
    if !m.ok {
        return Dead()
    }
    if m.replay {
        r := Take(io, OUdpConnect, h, d, mut nil, HNone)
        unsafe "a is the caller's record, live until this returns" {
            (*a).res = r
        }
        return r
    }
    r := core.IoCall(m.inner, a)
    Post(io, m, OUdpConnect, h, d, r, &nil)
    return r
}

TTryRecvFrom(io: Io, a: *core.IoCallArgs): core.IoResult {
    var h: uint = 0
    var outn := 0
    unsafe "a is the caller's record, live until this returns" {
        h = (*a).h
        outn = (*a).outn
    }
    d := FnvI(FnvSeed, i64(outn))
    m := ModeOf(io)
    if !m.ok {
        return Dead()
    }
    if m.replay {
        var tmp: [65560]u8 = [0; 65560]
        var empty: [0]u8 = [0; 0]
        var got := 0
        r := TakeV2(
            io,
            OTryRecvFrom,
            h,
            d,
            mut tmp,
            mut empty,
            HNone,
            Bound(max: -1, hdr: 0, unit: 0),
            mut got,
        )
        if r.err == core.SysErr.None && r.value >= 0 {
            if r.value > i64(outn) || i64(AddrSize) + r.value > i64(got) {
                e := EnterTape(io)
                if e.ok {
                    TapeOf(&e).diverged = true
                    UnlockSlot(e.slot)
                }
                return Fail(core.SysErr.Canceled)
            }
            from := GetAddr(&tmp, 0)
            n := Cast[int](r.value)
            unsafe "TakeV2 and the check above bound n <= outn and AddrSize + n <= got" {
                if (*a).qn >= SizeOf[core.IoAddr]() {
                    raw.Write(raw.PtrCast[u8, core.IoAddr]((*a).q), from)
                }
                if n > 0 {
                    raw.Copy((*a).out, raw.Data(tmp[AddrSize..AddrSize + n]), n)
                }
                (*a).res = r
            }
        } else {
            unsafe "a is the caller's record, live until this returns" {
                (*a).res = r
            }
        }
        return r
    }
    r := core.IoCall(m.inner, a)
    var ab: [24]u8 = [0; 24]
    if r.err == core.SysErr.None && r.value >= 0 && r.value <= 65535 && r.value <= i64(outn) {
        unsafe "a is the caller's record, out holds outn bytes, q holds IoAddr" {
            var from := Zero[core.IoAddr]()
            if (*a).qn >= SizeOf[core.IoAddr]() {
                from = raw.Read(raw.PtrCast[u8, core.IoAddr]((*a).q))
            }
            PutAddr(mut ab, 0, from)
            Post2(
                io,
                m,
                OTryRecvFrom,
                h,
                d,
                r,
                ab[0..AddrSize],
                raw.Slice((*a).out, Cast[int](r.value)),
            )
        }
    } else {
        Post(io, m, OTryRecvFrom, h, d, r, ab[0..0])
    }
    return r
}

// The payload is the sender's address, then the datagram's bytes.
TRecvFrom(io: Io, h: uint, buf: mut []u8, from: mut core.IoAddr): core.IoResult {
    d := FnvI(FnvSeed, i64(buf.Len()))
    m := ModeOf(io)
    if !m.ok {
        return Dead()
    }
    if m.replay {
        var tmp: [65560]u8 = [0; 65560]
        r := TakeV(
            io,
            ORecvFrom,
            h,
            d,
            mut tmp,
            HNone,
            Bound(max: i64(buf.Len()), hdr: AddrSize, unit: 1),
        )
        if r.err == core.SysErr.None {
            *from = GetAddr(&tmp, 0)
            n := Cast[int](r.value)
            if n > 0 {
                unsafe "TakeV bounds n by buf.Len() and the payload by AddrSize + n <= tmp.Len()" {
                    raw.Copy(raw.DataMut(mut buf[0..n]), raw.Data(tmp[AddrSize..AddrSize + n]), n)
                }
            }
        }
        return r
    }
    r := core.IoRecvFrom(m.inner, h, buf, from)
    // The address and the bytes go into the record as two parts: no 64 KiB
    // temporary on the recording path.
    var ab: [24]u8 = [0; 24]
    if r.err == core.SysErr.None && r.value >= 0 && r.value <= 65535 && Cast[int](r.value) <= buf.Len() {
        PutAddr(mut ab, 0, *from)
        Post2(io, m, ORecvFrom, h, d, r, ab[0..AddrSize], buf[0..Cast[int](r.value)])
    } else {
        Post(io, m, ORecvFrom, h, d, r, ab[0..0])
    }
    return r
}

TResolve(io: Io, host: str, out: mut []core.IoAddr): core.IoResult {
    d := FnvI(Digest(FnvSeed, host.AsBytes()), i64(out.Len()))
    m := ModeOf(io)
    if !m.ok {
        return Dead()
    }
    var tmp: [736]u8 = [0; 736]
    if m.replay {
        r := TakeV(
            io,
            OResolve,
            0,
            d,
            mut tmp,
            HNone,
            Bound(max: i64(out.Len()), hdr: 0, unit: AddrSize),
        )
        if r.err == core.SysErr.None {
            n := Cast[int](r.value)
            for k in 0..n {
                out[k] = GetAddr(&tmp, k * AddrSize)
            }
        }
        return r
    }
    r := core.IoResolve(m.inner, host, out)
    if r.err == core.SysErr.None && r.value >= 0 && r.value <= 32 && Cast[int](r.value) <= out.Len() {
        n := Cast[int](r.value)
        for k in 0..n {
            PutAddr(mut tmp, k * AddrSize, out[k])
        }
        Post(io, m, OResolve, 0, d, r, tmp[0..n * AddrSize])
    } else {
        Post(io, m, OResolve, 0, d, r, tmp[0..0])
    }
    return r
}
