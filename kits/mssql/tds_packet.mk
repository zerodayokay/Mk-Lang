// Why: TDS 7.4 and 8.0 frame every message into 8-byte-headed packets (with
// big-endian lengths), and TDS 7.4 tunnels TLS handshake records inside 0x12
// PRELOGIN packets before switching to raw TLS records or plaintext.
//
// What: TDS packet/status constants, endian and UTF-16LE wire helpers,
// WriteTdsMessage, ReadTdsMessage, ReadExact, and zero-unsafe TdsBridgeTransport
// (supporting both full-session TDS 7.4 TLS and login-only ENCRYPT_OFF reclaim).
//
// How: pure safe Mk over net.Conn, Mutex, sync.Shared[BridgeFlags], and a
// capacity-1 Chan[net.Conn] for zero-unsafe login-only TLS teardown.

import std.atomic
import std.net
import std.sync
import std.text

// TDS packet type codes (MS-TDS 2.2.3.1.1).
const PktSqlBatch: u8 = 0x01
const PktRpcRequest: u8 = 0x03
const PktTabularResult: u8 = 0x04
const PktAttention: u8 = 0x06
const PktBulkLoad: u8 = 0x07
const PktTransMgrReq: u8 = 0x0E
const PktLogin7: u8 = 0x10
const PktSspi: u8 = 0x11
const PktPrelogin: u8 = 0x12

// TDS packet header status flags (MS-TDS 2.2.3.1.2).
const StatusNormal: u8 = 0x00
const StatusEom: u8 = 0x01
const StatusIgnore: u8 = 0x02
const StatusResetConnection: u8 = 0x08
const StatusResetConnectionSkipTran: u8 = 0x10

const TdsHeaderSize: int = 8
const TdsMaxPacketHard: int = 32_768

// Big-endian and little-endian wire helpers.
GetU16BE(b: []u8, off: int): u16 {
    return (u16(b[off]) << 8) | u16(b[off + 1])
}

PutU16BE(dst: mut []u8, off: int, v: u16) {
    dst[off] = Trunc[u8]((v >> 8) & 0xFF)
    dst[off + 1] = Trunc[u8](v & 0xFF)
}

GetU16LE(b: []u8, off: int): u16 {
    return u16(b[off]) | (u16(b[off + 1]) << 8)
}

PutU16LE(dst: mut []u8, off: int, v: u16) {
    dst[off] = Trunc[u8](v & 0xFF)
    dst[off + 1] = Trunc[u8]((v >> 8) & 0xFF)
}

GetI16LE(b: []u8, off: int): i16 {
    return Trunc[i16](GetU16LE(b, off))
}

GetU32LE(b: []u8, off: int): u32 {
    return u32(b[off]) | (u32(b[off + 1]) << 8) | (u32(b[off + 2]) << 16) | (u32(b[off + 3]) << 24)
}

PutU32LE(dst: mut []u8, off: int, v: u32) {
    dst[off] = Trunc[u8](v & 0xFF)
    dst[off + 1] = Trunc[u8]((v >> 8) & 0xFF)
    dst[off + 2] = Trunc[u8]((v >> 16) & 0xFF)
    dst[off + 3] = Trunc[u8]((v >> 24) & 0xFF)
}

GetI32LE(b: []u8, off: int): i32 {
    return Trunc[i32](GetU32LE(b, off))
}

GetU32BE(b: []u8, off: int): u32 {
    return (u32(b[off]) << 24) | (u32(b[off + 1]) << 16) | (u32(b[off + 2]) << 8) | u32(b[off + 3])
}

GetU64LE(b: []u8, off: int): u64 {
    return u64(GetU32LE(b, off)) | (u64(GetU32LE(b, off + 4)) << 32)
}

PutU64LE(dst: mut []u8, off: int, v: u64) {
    PutU32LE(dst, off, Trunc[u32](v & 0xFFFF_FFFF))
    PutU32LE(dst, off + 4, Trunc[u32](v >> 32))
}

GetI64LE(b: []u8, off: int): i64 {
    return Trunc[i64](GetU64LE(b, off))
}

PushU8(buf: mut List[u8], v: u8): OutOfMemory!void {
    try buf.Push(v)
}

PushU16LE(buf: mut List[u8], v: u16): OutOfMemory!void {
    try buf.Push(Trunc[u8](v & 0xFF))
    try buf.Push(Trunc[u8]((v >> 8) & 0xFF))
}

PushU16BE(buf: mut List[u8], v: u16): OutOfMemory!void {
    try buf.Push(Trunc[u8]((v >> 8) & 0xFF))
    try buf.Push(Trunc[u8](v & 0xFF))
}

PushU32LE(buf: mut List[u8], v: u32): OutOfMemory!void {
    try buf.Push(Trunc[u8](v & 0xFF))
    try buf.Push(Trunc[u8]((v >> 8) & 0xFF))
    try buf.Push(Trunc[u8]((v >> 16) & 0xFF))
    try buf.Push(Trunc[u8]((v >> 24) & 0xFF))
}

PushU64LE(buf: mut List[u8], v: u64): OutOfMemory!void {
    try PushU32LE(buf, Trunc[u32](v & 0xFFFF_FFFF))
    try PushU32LE(buf, Trunc[u32](v >> 32))
}

PushBytes(buf: mut List[u8], data: []u8): OutOfMemory!void {
    for b in data {
        try buf.Push(b)
    }
}

// Encodes UTF-8 string s as UTF-16LE bytes appended to buf; returns UTF-16 unit count.
PushUtf16LE(a: &Arena, buf: mut List[u8], s: str): OutOfMemory!int {
    if s.Len() == 0 {
        return 0
    }
    var scratch := try a.Sub()
    defer scratch.Free()
    units := try text.ToUtf16(&scratch, s)
    for u in units {
        try buf.Push(Trunc[u8](u & 0xFF))
        try buf.Push(Trunc[u8]((u >> 8) & 0xFF))
    }
    return units.Len()
}

// Decodes UTF-16LE wire bytes into a UTF-8 str allocated in a.
DecodeUtf16LE(a: &Arena, raw: []u8): Error!str from a {
    if raw.Len() == 0 {
        return ""
    }
    if (raw.Len() & 1) != 0 {
        fail Protocol(detail: "odd byte count in UTF-16LE string")
    }
    n := raw.Len() / 2
    // The length of a column name is a single byte of UTF-16 units.
    if n <= 255 {
        var local: [255]u16 = [0; 255]
        return try DecodeUnits(a, raw, mut local[..n])
    }
    var scratch := try a.Sub()
    defer scratch.Free()
    units := try scratch.Slice[u16](n)
    return try DecodeUnits(a, raw, units)
}

DecodeUnits(a: &Arena, raw: []u8, units: mut []u16): Error!str from a {
    for i in 0..units.Len() {
        units[i] = GetU16LE(raw, i * 2)
    }
    return text.FromUtf16(a, units[..]) else e {
        match e {
            OutOfMemory { fail OutOfMemory }
            _ { fail Protocol(detail: "invalid UTF-16LE surrogate sequence") }
        }
    }
}

// Reads exactly dst.Len() bytes from conn, setting any_read = true as soon as
// any byte (> 0) is consumed from conn, and failing net.Reset on premature EOF.
ReadExactTracked(conn: &net.Conn, io: Io, dst: mut []u8, any_read: mut bool): Error!void {
    var off := 0
    for off < dst.Len() {
        n := try conn.Read(io, mut dst[off..])
        if n == 0 {
            fail net.Reset
        }
        *any_read = true
        off += n
    }
}

// Reads exactly dst.Len() bytes from conn, failing net.Reset on premature EOF.
ReadExact(conn: &net.Conn, io: Io, dst: mut []u8): Error!void {
    var ignored := false
    try ReadExactTracked(conn, io, dst, mut ignored)
}

// Writes a complete TDS message split into packet_size chunks with 8-byte headers.
// extra_status (e.g. StatusResetConnection) is applied only on the first packet.
WriteTdsMessage(
    a: &Arena,
    conn: &net.Conn,
    io: Io,
    pkt_type: u8,
    extra_status: u8,
    packet_size: int,
    payload: []u8,
): Error!void {
    var started := false
    try WriteTracked(a, conn, io, pkt_type, extra_status, packet_size, payload, mut started)
}

// A packet allocation can fail before the transport sees any data. Once
// WriteAll starts, only a complete response permits reuse.
WriteTracked(
    a: &Arena,
    conn: &net.Conn,
    io: Io,
    pkt_type: u8,
    extra_status: u8,
    packet_size: int,
    payload: []u8,
    started: mut bool,
): Error!void {
    *started = false
    var ps := packet_size
    if ps < 512 {
        ps = 512
    }
    if ps > TdsMaxPacketHard {
        ps = TdsMaxPacketHard
    }
    if payload.Len() == 0 {
        var hdr: [8]u8 = [pkt_type, StatusEom | extra_status, 0, 8, 0, 0, 1, 0]
        *started = true
        try conn.WriteAll(io, &hdr)
        return
    }
    if ps <= 4096 {
        var pkt: [4096]u8 = [0; 4096]
        *started = true
        try SendPackets(conn, io, pkt_type, extra_status, payload, mut pkt[..ps])
        return
    }
    var scratch := try a.Sub()
    defer scratch.Free()
    pkt := try scratch.BytesUninit(ps)
    *started = true
    try SendPackets(conn, io, pkt_type, extra_status, payload, pkt)
}

SendPackets(
    conn: &net.Conn,
    io: Io,
    pkt_type: u8,
    extra_status: u8,
    payload: []u8,
    pkt: mut []u8,
): Error!void {
    max_body := pkt.Len() - TdsHeaderSize
    var off := 0
    var pkt_id: u8 = 1
    var first := true
    for off < payload.Len() {
        rem := payload.Len() - off
        chunk := if rem > max_body { max_body } else { rem }
        is_last := off + chunk == payload.Len()
        var status: u8 = if is_last { StatusEom } else { StatusNormal }
        if first {
            status |= extra_status
            first = false
        }
        total_len := TdsHeaderSize + chunk

        pkt[0] = pkt_type
        pkt[1] = status
        PutU16BE(pkt, 2, Trunc[u16](total_len))
        pkt[4] = 0
        pkt[5] = 0
        pkt[6] = pkt_id
        pkt[7] = 0
        (mut pkt[TdsHeaderSize..total_len]).CopyFrom(payload[off..off + chunk])
        try conn.WriteAll(io, pkt[..total_len])
        off += chunk
        pkt_id = pkt_id +% 1
    }
}

/// Reassembled TDS message returned by ReadTdsMessage.
struct TdsMessage {
    pkt_type: u8
    status: u8
    spid: u16
    data: []u8
}

// Reads and reassembles one complete TDS message (until EOM) into a, tracking
// in `partial` whether any bytes (> 0) of the response were already consumed
// from conn (so callers never issue ATTENTION/drain on a misaligned stream).
ReadTdsMessageTracked(
    a: &Arena,
    conn: &net.Conn,
    io: Io,
    limits: Limits,
    partial: mut bool,
): Error!TdsMessage from a {
    *partial = false
    lim := EffectiveLimits(limits)
    var hdr: [8]u8 = [0; 8]
    try ReadExactTracked(conn, io, mut hdr, partial)

    pkt_type := hdr[0]
    var status := hdr[1]
    pkt_len := int(GetU16BE(&hdr, 2))
    spid := GetU16BE(&hdr, 4)
    if pkt_len < TdsHeaderSize || pkt_len > lim.max_packet_bytes {
        fail Protocol(detail: "TDS packet length out of bounds")
    }
    first_body := pkt_len - TdsHeaderSize
    if first_body > lim.max_message_bytes {
        fail Protocol(detail: "TDS message exceeds max_message_bytes")
    }

    // Fast path: single-packet EOM message allocates exact slice directly in a.
    if (status & StatusEom) != 0 {
        body := try a.Slice[u8](first_body)
        if first_body > 0 {
            try ReadExactTracked(conn, io, mut body[..], partial)
        }
        return TdsMessage(pkt_type, status, spid, data: body[..])
    }

    // Multi-packet reassembly.
    var acc := List[u8].New(a)
    if first_body > 0 {
        first := try a.Slice[u8](first_body)
        try ReadExactTracked(conn, io, mut first[..], partial)
        try PushBytes(mut acc, first[..])
    }
    for (status & StatusEom) == 0 {
        try ReadExactTracked(conn, io, mut hdr, partial)
        if hdr[0] != pkt_type {
            fail Protocol(detail: "changed packet type within TDS response")
        }
        status = hdr[1]
        plen := int(GetU16BE(&hdr, 2))
        if plen < TdsHeaderSize || plen > lim.max_packet_bytes {
            fail Protocol(detail: "continuation TDS packet length out of bounds")
        }
        body_len := plen - TdsHeaderSize
        if body_len > lim.max_message_bytes - acc.Len() {
            fail Protocol(detail: "reassembled TDS message exceeds max_message_bytes")
        }
        if body_len > 0 {
            var scratch := try a.Sub()
            chunk := scratch.Slice[u8](body_len) else e {
                scratch.Free()
                fail e
            }
            ReadExactTracked(conn, io, mut chunk[..], partial) else e {
                scratch.Free()
                fail e
            }
            PushBytes(mut acc, chunk[..]) else e {
                scratch.Free()
                fail e
            }
            scratch.Free()
        }
    }
    return TdsMessage(pkt_type, status, spid, data: acc.Done()[..])
}

// Reads and reassembles one complete TDS message (until EOM) into a.
ReadTdsMessage(a: &Arena, conn: &net.Conn, io: Io, limits: Limits): Error!TdsMessage from a {
    var ignored := false
    return try ReadTdsMessageTracked(a, conn, io, limits, mut ignored)
}

// Shared atomic flags controlling TdsBridgeTransport phase transitions.
struct BridgeFlags {
    hs_done: atomic.AtomicBool
    reclaim: atomic.AtomicBool
}

// Read/write buffers held inside TdsBridgeTransport's Mutexes during TLS handshake.
// wr_buf coalesces multi-record TLS flights (e.g. ClientKeyExchange + CCS + Finished)
// into a single TDS 0x12 EOM message, which SQL Server strictly requires!
struct BridgeReadBuf {
    buf: [TdsMaxPacketHard]u8
    pos: int
    end: int
}

struct BridgeWriteBuf {
    buf: [16384]u8
    len: int
}

// Zero-unsafe net.Transport bridging TDS 7.4 TLS handshake records inside
// 0x12 PRELOGIN packets, coalescing each client TLS flight into one 0x12 EOM
// message, then switching to transparent pass-through once hs_done is set.
linear view struct TdsBridgeTransport {
    inner: net.Conn
    flags: sync.Shared[BridgeFlags]
    heap: &Heap
    rd: Mutex[BridgeReadBuf]
    wr: Mutex[BridgeWriteBuf]
    packet_size: int
}

// Zero-unsafe net.Transport for ENCRYPT_OFF login-only TLS over a TCP net.Stream:
// coalesces handshake writes into 0x12 PRELOGIN messages, switches to pass-through
// for LOGIN7, and returns the raw net.Stream to return_ch on Abandon when reclaim
// is true so the session continues plaintext without closing TCP.
linear view struct TdsLoginBridgeTransport {
    stream: Mutex[net.Stream]
    flags: sync.Shared[BridgeFlags]
    heap: &Heap
    return_ch: &Chan[net.Stream]
    rd: Mutex[BridgeReadBuf]
    wr: Mutex[BridgeWriteBuf]
    packet_size: int
}

WritePreloginWrappedStream(s: &net.Stream, io: Io, packet_size: int, data: []u8): net.Error!void {
    var ps := packet_size
    if ps < 512 {
        ps = 512
    }
    if ps > TdsMaxPacketHard {
        ps = TdsMaxPacketHard
    }
    max_body := ps - TdsHeaderSize
    var pkt: [4096]u8 = [0; 4096]
    cap_body := if max_body > 4096 - TdsHeaderSize { 4096 - TdsHeaderSize } else { max_body }

    var off := 0
    var pkt_id: u8 = 1
    for off < data.Len() {
        rem := data.Len() - off
        chunk := if rem > cap_body { cap_body } else { rem }
        is_last := off + chunk == data.Len()
        total_len := TdsHeaderSize + chunk
        pkt[0] = PktPrelogin
        pkt[1] = if is_last { StatusEom } else { StatusNormal }
        PutU16BE(mut pkt, 2, Trunc[u16](total_len))
        pkt[4] = 0
        pkt[5] = 0
        pkt[6] = pkt_id
        pkt[7] = 0
        (mut pkt[TdsHeaderSize..total_len]).CopyFrom(data[off..off + chunk])
        try s.WriteAll(io, pkt[0..total_len])
        off += chunk
        pkt_id = pkt_id +% 1
    }
}

ReadExactStream(s: &net.Stream, io: Io, dst: mut []u8): net.Error!int {
    var off := 0
    for off < dst.Len() {
        n := try s.Read(io, mut dst[off..])
        if n == 0 {
            if off == 0 {
                return 0
            }
            fail net.Reset
        }
        off += n
    }
    return off
}

WritePreloginWrapped(conn: &net.Conn, io: Io, packet_size: int, data: []u8): net.Error!void {
    var ps := packet_size
    if ps < 512 {
        ps = 512
    }
    if ps > TdsMaxPacketHard {
        ps = TdsMaxPacketHard
    }
    max_body := ps - TdsHeaderSize
    var pkt: [4096]u8 = [0; 4096]
    // Clamp per-packet write to 4096 bytes during handshake to stay stack-only.
    cap_body := if max_body > 4096 - TdsHeaderSize { 4096 - TdsHeaderSize } else { max_body }

    var off := 0
    var pkt_id: u8 = 1
    for off < data.Len() {
        rem := data.Len() - off
        chunk := if rem > cap_body { cap_body } else { rem }
        is_last := off + chunk == data.Len()
        total_len := TdsHeaderSize + chunk
        pkt[0] = PktPrelogin
        pkt[1] = if is_last { StatusEom } else { StatusNormal }
        PutU16BE(mut pkt, 2, Trunc[u16](total_len))
        pkt[4] = 0
        pkt[5] = 0
        pkt[6] = pkt_id
        pkt[7] = 0
        (mut pkt[TdsHeaderSize..total_len]).CopyFrom(data[off..off + chunk])
        try conn.WriteAll(io, pkt[0..total_len])
        off += chunk
        pkt_id = pkt_id +% 1
    }
}

ReadExactNet(conn: &net.Conn, io: Io, dst: mut []u8): net.Error!int {
    var off := 0
    for off < dst.Len() {
        n := try conn.Read(io, mut dst[off..])
        if n == 0 {
            if off == 0 {
                return 0
            }
            fail net.Reset
        }
        off += n
    }
    return off
}

TdsBridgeTransport.FlushWriteFlight(&self, io: Io): net.Error!void {
    var wg := try self.wr.Lock(io)
    defer wg.Unlock()
    w := wg.Mut()
    if w.len == 0 {
        return
    }
    try WritePreloginWrapped(&self.inner, io, self.packet_size, w.buf[0..w.len])
    w.len = 0
}

impl net.Transport for TdsBridgeTransport {
    Read(&self, io: Io, buf: mut []u8): net.Error!int {
        if buf.Len() == 0 {
            return 0
        }
        // Flush any buffered client handshake flight as one TDS 0x12 EOM message before reading!
        if !self.flags.Ref().hs_done.Load() {
            try self.FlushWriteFlight(io)
        }
        // Drain any buffered TLS handshake bytes first, even right after hs_done flips.
        {
            var g := try self.rd.Lock(io)
            defer g.Unlock()
            r := g.Mut()
            if r.pos < r.end {
                avail := r.end - r.pos
                n := if buf.Len() < avail { buf.Len() } else { avail }
                (mut buf[0..n]).CopyFrom(r.buf[r.pos..r.pos + n])
                r.pos += n
                return n
            }
            if !self.flags.Ref().hs_done.Load() {
                for {
                    var hdr: [8]u8 = [0; 8]
                    got := try ReadExactNet(&self.inner, io, mut hdr)
                    if got == 0 {
                        return 0
                    }
                    if hdr[0] != PktPrelogin && hdr[0] != PktTabularResult {
                        fail net.SecureFailed(why: net.SecureFailure.Handshake)
                    }
                    pkt_len := int(GetU16BE(&hdr, 2))
                    if pkt_len < TdsHeaderSize || pkt_len > TdsMaxPacketHard {
                        fail net.SecureFailed(why: net.SecureFailure.Protocol)
                    }
                    body_len := pkt_len - TdsHeaderSize
                    if body_len == 0 {
                        continue
                    }
                    got_b := try ReadExactNet(&self.inner, io, mut r.buf[0..body_len])
                    if got_b < body_len {
                        fail net.Reset
                    }
                    r.pos = 0
                    r.end = body_len
                    n := if buf.Len() < body_len { buf.Len() } else { body_len }
                    (mut buf[0..n]).CopyFrom(r.buf[0..n])
                    r.pos = n
                    return n
                }
            }
        }
        // Post-handshake: direct raw pass-through to inner connection.
        return try self.inner.Read(io, buf)
    }

    WriteAll(&self, io: Io, data: []u8): net.Error!void {
        if data.Len() == 0 {
            return
        }
        if self.flags.Ref().hs_done.Load() {
            // Flush final TLS 1.3 handshake flight (CCS+Finished) wrapped in 0x12 if still buffered!
            try self.FlushWriteFlight(io)
            try self.inner.WriteAll(io, data)
            return
        }
        var wg := try self.wr.Lock(io)
        defer wg.Unlock()
        w := wg.Mut()
        if w.len + data.Len() <= 16384 {
            (mut w.buf[w.len..w.len + data.Len()]).CopyFrom(data)
            w.len += data.Len()
            return
        }
        // Overflow fallback: flush buffered flight then write directly.
        if w.len > 0 {
            try WritePreloginWrapped(&self.inner, io, self.packet_size, w.buf[0..w.len])
            w.len = 0
        }
        try WritePreloginWrapped(&self.inner, io, self.packet_size, data)
    }

    Shutdown(&self, io: Io, how: net.Shutdown): net.Error!void {
        try self.inner.Shutdown(io, how)
    }

    PeerAddr(&self): ?net.Addr {
        return self.inner.PeerAddr()
    }

    Close(&self, io: Io): net.Error!void {
        _ = io
    }

    Abandon(self) {
        TdsBridgeTransport(inner, flags, heap, rd, wr, ..) := self
        _ = rd.Into()
        _ = wr.Into()
        flags.Free(heap)
        inner.Abandon()
    }
}

// Wraps inner in a TdsBridgeTransport boxed as a net.Conn on h, returning
// both the boxed net.Conn and a cloned handle to BridgeFlags for flipping
// hs_done. On OutOfMemory, inner stays untouched with the caller.
NewBridgeConn(
    h: &Heap,
    inner: net.Conn,
    packet_size: int,
): OutOfMemory!(conn: net.Conn, flags: sync.Shared[BridgeFlags]) from h, inner {
    flags := try sync.Shared[BridgeFlags].New(
        h,
        BridgeFlags(
            hs_done: atomic.AtomicBool.New(false),
            reclaim: atomic.AtomicBool.New(false),
        ),
    )
    slot := net.ReserveConn[TdsBridgeTransport](h) else e {
        flags.Free(h)
        fail e
    }
    caller_flags := flags.Clone()
    t := TdsBridgeTransport(
        inner,
        flags,
        heap: h,
        rd: Mutex[BridgeReadBuf].New(Zero[BridgeReadBuf]()),
        wr: Mutex[BridgeWriteBuf].New(Zero[BridgeWriteBuf]()),
        packet_size,
    )
    return (conn: slot.Fill(t), flags: caller_flags)
}

TdsLoginBridgeTransport.FlushWriteFlight(&self, io: Io): net.Error!void {
    var wg := try self.wr.Lock(io)
    defer wg.Unlock()
    w := wg.Mut()
    if w.len == 0 {
        return
    }
    sg := try self.stream.Lock(io)
    defer sg.Unlock()
    try WritePreloginWrappedStream(sg.Ref(), io, self.packet_size, w.buf[0..w.len])
    w.len = 0
}

impl net.Transport for TdsLoginBridgeTransport {
    Read(&self, io: Io, buf: mut []u8): net.Error!int {
        if buf.Len() == 0 {
            return 0
        }
        if !self.flags.Ref().hs_done.Load() {
            try self.FlushWriteFlight(io)
        }
        {
            var g := try self.rd.Lock(io)
            defer g.Unlock()
            r := g.Mut()
            if r.pos < r.end {
                avail := r.end - r.pos
                n := if buf.Len() < avail { buf.Len() } else { avail }
                (mut buf[0..n]).CopyFrom(r.buf[r.pos..r.pos + n])
                r.pos += n
                return n
            }
            if !self.flags.Ref().hs_done.Load() {
                sg := try self.stream.Lock(io)
                defer sg.Unlock()
                for {
                    var hdr: [8]u8 = [0; 8]
                    got := try ReadExactStream(sg.Ref(), io, mut hdr)
                    if got == 0 {
                        return 0
                    }
                    if hdr[0] != PktPrelogin && hdr[0] != PktTabularResult {
                        fail net.SecureFailed(why: net.SecureFailure.Handshake)
                    }
                    pkt_len := int(GetU16BE(&hdr, 2))
                    if pkt_len < TdsHeaderSize || pkt_len > TdsMaxPacketHard {
                        fail net.SecureFailed(why: net.SecureFailure.Protocol)
                    }
                    body_len := pkt_len - TdsHeaderSize
                    if body_len == 0 {
                        continue
                    }
                    got_b := try ReadExactStream(sg.Ref(), io, mut r.buf[0..body_len])
                    if got_b < body_len {
                        fail net.Reset
                    }
                    r.pos = 0
                    r.end = body_len
                    n := if buf.Len() < body_len { buf.Len() } else { body_len }
                    (mut buf[0..n]).CopyFrom(r.buf[0..n])
                    r.pos = n
                    return n
                }
            }
        }
        sg := try self.stream.Lock(io)
        defer sg.Unlock()
        return try sg.Ref().Read(io, buf)
    }

    WriteAll(&self, io: Io, data: []u8): net.Error!void {
        if data.Len() == 0 {
            return
        }
        if self.flags.Ref().hs_done.Load() {
            try self.FlushWriteFlight(io)
            sg := try self.stream.Lock(io)
            defer sg.Unlock()
            try sg.Ref().WriteAll(io, data)
            return
        }
        var wg := try self.wr.Lock(io)
        defer wg.Unlock()
        w := wg.Mut()
        if w.len + data.Len() <= 16384 {
            (mut w.buf[w.len..w.len + data.Len()]).CopyFrom(data)
            w.len += data.Len()
            return
        }
        sg := try self.stream.Lock(io)
        defer sg.Unlock()
        if w.len > 0 {
            try WritePreloginWrappedStream(sg.Ref(), io, self.packet_size, w.buf[0..w.len])
            w.len = 0
        }
        try WritePreloginWrappedStream(sg.Ref(), io, self.packet_size, data)
    }

    Shutdown(&self, io: Io, how: net.Shutdown): net.Error!void {
        sg := try self.stream.Lock(io)
        defer sg.Unlock()
        try sg.Ref().Shutdown(io, how)
    }

    PeerAddr(&self): ?net.Addr {
        return none
    }

    Close(&self, io: Io): net.Error!void {
        _ = io
    }

    Abandon(self) {
        TdsLoginBridgeTransport(stream, flags, heap, return_ch, rd, wr, ..) := self
        _ = rd.Into()
        _ = wr.Into()
        s := stream.Into()
        do_reclaim := flags.Ref().reclaim.Load()
        flags.Free(heap)
        if do_reclaim {
            leftover := return_ch.TrySend(s) else {
                s.Close()
                return
            }
            if rem := leftover {
                rem.Close()
            }
            return
        }
        s.Close()
    }
}

// Wraps a TCP net.Stream in TdsLoginBridgeTransport for ENCRYPT_OFF login-only TLS.
NewLoginBridgeConn(
    h: &Heap,
    stream: net.Stream,
    packet_size: int,
    return_ch: &Chan[net.Stream],
): OutOfMemory!(conn: net.Conn, flags: sync.Shared[BridgeFlags]) from h, return_ch {
    flags := try sync.Shared[BridgeFlags].New(
        h,
        BridgeFlags(
            hs_done: atomic.AtomicBool.New(false),
            reclaim: atomic.AtomicBool.New(false),
        ),
    )
    slot := net.ReserveConn[TdsLoginBridgeTransport](h) else e {
        flags.Free(h)
        fail e
    }
    caller_flags := flags.Clone()
    t := TdsLoginBridgeTransport(
        stream: Mutex[net.Stream].New(stream),
        flags,
        heap: h,
        return_ch,
        rd: Mutex[BridgeReadBuf].New(Zero[BridgeReadBuf]()),
        wr: Mutex[BridgeWriteBuf].New(Zero[BridgeWriteBuf]()),
        packet_size,
    )
    return (conn: slot.Fill(t), flags: caller_flags)
}
