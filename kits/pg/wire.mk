// Why: PostgreSQL v3.0 uses length-prefixed big-endian binary frames over either
// plaintext TCP/Unix or upgraded TLS streams, and needs reusable heap buffers
// and strict message-size limits to avoid per-query allocations and OOM attacks.
//
// What: PgTransport (unified net.Conn / tls.Conn linear enum), big-endian codec
// helpers, Wire (buffered reader/writer with message builders for every PG v3.0
// frontend message), and ParseServerError for ErrorResponse ('E') frames.
//
// How: rx_buf and tx_buf live in HeapList[u8] owned by Conn; ReadMsg enforces
// max_message_bytes before buffering and returns a zero-copy view of rx_buf.

import std.binary
import std.net
import std.tls

// PostgreSQL v3.0 protocol constants.
const PgProtocolVersion: u32 = 196_608 // 3 << 16
const PgSslRequestCode: u32 = 80_877_103
const PgCancelRequestCode: u32 = 80_877_102
const WireDefaultBufCap: int = 8192
const WireDefaultTxCap: int = 1024
const WireShrinkThreshold: int = 262_144 // 256 KiB

// Unified linear transport holding either a plaintext net.Conn or upgraded tls.Conn.
enum PgTransport {
    Empty
    Plain(c: net.Conn)
    Tls(c: tls.Conn)
}

// PgTransport.Read reads up to buf.Len() bytes from the active transport.
PgTransport.Read(&self, io: Io, buf: mut []u8): Error!int {
    return match self {
        .Plain(c) { try c.Read(io, buf) }
        .Tls(c) { try c.Read(io, buf) }
        .Empty { fail Closed }
    }
}

// PgTransport.WriteAll writes all bytes of data to the active transport.
PgTransport.WriteAll(&self, io: Io, data: []u8): Error!void {
    match self {
        .Plain(c) { try c.WriteAll(io, data) }
        .Tls(c) { try c.WriteAll(io, data) }
        .Empty { fail Closed }
    }
}

// PgTransport.IsTls reports whether this transport is TLS-encrypted.
PgTransport.IsTls(&self): bool {
    return match self {
        .Tls(..) { true }
        _ { false }
    }
}

// PgTransport.Close closes the transport gracefully, falling back to Abandon on error.
PgTransport.Close(self, io: Io) {
    match self {
        .Plain(c) {
            c.Close(io) else {
                c.Abandon()
            }
        }
        .Tls(c) {
            c.Close(io) else {
                c.Abandon()
            }
        }
        .Empty {}
    }
}

// PgTransport.Abandon releases the transport without network I/O.
PgTransport.Abandon(self) {
    match self {
        .Plain(c) { c.Abandon() }
        .Tls(c) { c.Abandon() }
        .Empty {}
    }
}

// These adapters serve fixed-size buffers and codecs that already checked
// the field width. A Bounds here would mean a bug in the caller's layout.
GetBe16(b: []u8, off: int): u16 {
    return binary.Big.U16(b, off).Must()
}

GetBeI16(b: []u8, off: int): i16 {
    return binary.Big.I16(b, off).Must()
}

GetBe32(b: []u8, off: int): u32 {
    return binary.Big.U32(b, off).Must()
}

GetBeI32(b: []u8, off: int): i32 {
    return binary.Big.I32(b, off).Must()
}

GetBe64(b: []u8, off: int): u64 {
    return binary.Big.U64(b, off).Must()
}

GetBeI64(b: []u8, off: int): i64 {
    return binary.Big.I64(b, off).Must()
}

PutBe16(out: mut []u8, off: int, v: u16) {
    binary.Big.PutU16(out, off, v).Must()
}

PutBe32(out: mut []u8, off: int, v: u32) {
    binary.Big.PutU32(out, off, v).Must()
}

PutBe64(out: mut []u8, off: int, v: u64) {
    binary.Big.PutU64(out, off, v).Must()
}

PushBe16(buf: mut HeapList[u8], a: &Alloc, v: u16): OutOfMemory!void {
    var b: [2]u8 = [0; 2]
    PutBe16(mut b[..], 0, v)
    try buf.Extend(a, &b)
}

PushBe32(buf: mut HeapList[u8], a: &Alloc, v: u32): OutOfMemory!void {
    var b: [4]u8 = [0; 4]
    PutBe32(mut b[..], 0, v)
    try buf.Extend(a, &b)
}

PushBe64(buf: mut HeapList[u8], a: &Alloc, v: u64): OutOfMemory!void {
    var b: [8]u8 = [0; 8]
    PutBe64(mut b[..], 0, v)
    try buf.Extend(a, &b)
}

// HasNulByte reports whether s contains an embedded NUL (0x00) byte.
HasNulByte(s: str): bool {
    for b in s.AsBytes() {
        if b == 0 {
            return true
        }
    }
    return false
}

PushCStr(buf: mut HeapList[u8], a: &Alloc, s: str): Error!void {
    if HasNulByte(s) {
        fail Protocol(detail: "embedded NUL byte in wire string")
    }
    try buf.Extend(a, s.AsBytes())
    try buf.Push(a, 0)
}

// ReadCStr parses a NUL-terminated UTF-8 string from b starting at *pos,
// advancing *pos past the NUL byte.
ReadCStr(b: []u8, pos: mut int): Error!str from b {
    start := *pos
    var i := start
    for i < b.Len() && b[i] != 0 {
        i += 1
    }
    if i >= b.Len() {
        fail Protocol(detail: "unterminated C string in wire message")
    }
    *pos = i + 1
    return str.From(b[start..i]) else fail Protocol(detail: "invalid UTF-8 in wire message")
}

// Wire holds reusable heap-backed rx/tx buffers for one PostgreSQL connection.
linear struct Wire {
    rx_buf: HeapList[u8]
    rx_pos: int
    rx_end: int
    tx_buf: HeapList[u8]
    max_message_bytes: int
}

Wire.New(a: &Alloc, max_message_bytes: int): OutOfMemory!Wire {
    var rx := HeapList[u8].New(a)
    rx.Resize(a, WireDefaultBufCap, 0) else {
        rx.Free(a)
        fail OutOfMemory
    }
    var tx := HeapList[u8].New(a)
    tx.Reserve(a, WireDefaultTxCap) else {
        rx.Free(a)
        tx.Free(a)
        fail OutOfMemory
    }
    return Wire(rx_buf: rx, rx_pos: 0, rx_end: 0, tx_buf: tx, max_message_bytes)
}

Wire.Free(self, a: &Alloc) {
    Wire(rx_buf, tx_buf, ..) := self
    rx_buf.Free(a)
    tx_buf.Free(a)
}

Wire.ClearTx(mut self) {
    self.tx_buf.Clear()
}

// ShrinkIfOversized releases oversized (> 256 KiB) rx_buf/tx_buf allocations back to defaults.
Wire.ShrinkIfOversized(mut self, a: &Alloc) {
    if self.rx_pos == self.rx_end && self.rx_buf.Cap() > WireShrinkThreshold {
        self.rx_buf.Resize(a, WireDefaultBufCap, 0) else {}
        self.rx_buf.ShrinkToFit(a)
        self.rx_pos = 0
        self.rx_end = 0
    }
    if self.tx_buf.Len() == 0 && self.tx_buf.Cap() > WireShrinkThreshold {
        self.tx_buf.ShrinkToFit(a)
        self.tx_buf.Reserve(a, WireDefaultTxCap) else {}
    }
}

Wire.Flush(mut self, io: Io, tr: &PgTransport): Error!void {
    if self.tx_buf.Len() == 0 {
        return
    }
    defer self.tx_buf.Clear()
    try tr.WriteAll(io, self.tx_buf.Items())
}

Wire.BeginMsg(mut self, a: &Alloc, tag: u8): OutOfMemory!int {
    try self.tx_buf.Push(a, tag)
    len_off := self.tx_buf.Len()
    try PushBe32(mut self.tx_buf, a, 0)
    return len_off
}

Wire.EndMsg(mut self, len_off: int): Error!void {
    total_len := self.tx_buf.Len() - len_off
    if total_len < 4 || total_len > self.max_message_bytes || total_len > 0x7FFF_FFFF {
        fail Protocol(detail: "outgoing wire message exceeds max_message_bytes")
    }
    msg_len := Trunc[u32](total_len)
    PutBe32(self.tx_buf.ItemsMut(), len_off, msg_len)
}

Wire.WriteSslRequest(mut self, a: &Alloc): OutOfMemory!void {
    try PushBe32(mut self.tx_buf, a, 8)
    try PushBe32(mut self.tx_buf, a, PgSslRequestCode)
}

// A CancelRequest has exactly four 32-bit fields, so every store fits.
CancelPacket(pid: i32, secret: i32): [16]u8 {
    var pkt: [16]u8 = [0; 16]
    var w := binary.Writer.New(mut pkt[..], binary.Big)
    w.PutU32(16).Must()
    w.PutU32(PgCancelRequestCode).Must()
    w.PutI32(pid).Must()
    w.PutI32(secret).Must()
    return pkt
}

Wire.WriteCancelRequest(mut self, a: &Alloc, pid: i32, secret: i32): OutOfMemory!void {
    pkt := CancelPacket(pid, secret)
    try self.tx_buf.Extend(a, &pkt)
}

Wire.WriteStartup(
    mut self,
    a: &Alloc,
    user: str,
    database: str,
    app_name: ?str,
): Error!void {
    len_off := self.tx_buf.Len()
    try PushBe32(mut self.tx_buf, a, 0)
    try PushBe32(mut self.tx_buf, a, PgProtocolVersion)
    try PushCStr(mut self.tx_buf, a, "user")
    try PushCStr(mut self.tx_buf, a, user)
    if database.Len() > 0 {
        try PushCStr(mut self.tx_buf, a, "database")
        try PushCStr(mut self.tx_buf, a, database)
    }
    try PushCStr(mut self.tx_buf, a, "client_encoding")
    try PushCStr(mut self.tx_buf, a, "UTF8")
    try PushCStr(mut self.tx_buf, a, "DateStyle")
    try PushCStr(mut self.tx_buf, a, "ISO, MDY")
    if app := app_name {
        if app.Len() > 0 {
            try PushCStr(mut self.tx_buf, a, "application_name")
            try PushCStr(mut self.tx_buf, a, app)
        }
    }
    try self.tx_buf.Push(a, 0)
    try self.EndMsg(len_off)
}

Wire.WritePassword(mut self, a: &Alloc, password: str): Error!void {
    len_off := try self.BeginMsg(a, b'p')
    try PushCStr(mut self.tx_buf, a, password)
    try self.EndMsg(len_off)
}

Wire.WriteSaslInitial(mut self, a: &Alloc, mech: str, data: []u8): Error!void {
    len_off := try self.BeginMsg(a, b'p')
    try PushCStr(mut self.tx_buf, a, mech)
    try PushBe32(mut self.tx_buf, a, Trunc[u32](data.Len()))
    try self.tx_buf.Extend(a, data)
    try self.EndMsg(len_off)
}

Wire.WriteSaslResponse(mut self, a: &Alloc, data: []u8): Error!void {
    len_off := try self.BeginMsg(a, b'p')
    try self.tx_buf.Extend(a, data)
    try self.EndMsg(len_off)
}

Wire.WriteQuery(mut self, a: &Alloc, sql: str): Error!void {
    len_off := try self.BeginMsg(a, b'Q')
    try PushCStr(mut self.tx_buf, a, sql)
    try self.EndMsg(len_off)
}

Wire.WriteParse(mut self, a: &Alloc, name: str, sql: str, param_oids: []u32): Error!void {
    if param_oids.Len() > 65535 {
        fail Protocol(detail: "too many query parameters")
    }
    len_off := try self.BeginMsg(a, b'P')
    try PushCStr(mut self.tx_buf, a, name)
    try PushCStr(mut self.tx_buf, a, sql)
    try PushBe16(mut self.tx_buf, a, Trunc[u16](param_oids.Len()))
    for oid in param_oids {
        try PushBe32(mut self.tx_buf, a, oid)
    }
    try self.EndMsg(len_off)
}

Wire.WriteDescribe(mut self, a: &Alloc, kind: u8, name: str): Error!void {
    len_off := try self.BeginMsg(a, b'D')
    try self.tx_buf.Push(a, kind)
    try PushCStr(mut self.tx_buf, a, name)
    try self.EndMsg(len_off)
}

Wire.WriteBind(
    mut self,
    a: &Alloc,
    portal: str,
    stmt: str,
    params: []Param,
    result_formats: []i16,
): Error!void {
    if params.Len() > 65535 || result_formats.Len() > 65535 {
        fail Protocol(detail: "too many bind parameters or result formats")
    }
    len_off := try self.BeginMsg(a, b'B')
    try PushCStr(mut self.tx_buf, a, portal)
    try PushCStr(mut self.tx_buf, a, stmt)
    // Parameter format codes.
    try PushBe16(mut self.tx_buf, a, Trunc[u16](params.Len()))
    for p in params {
        try PushBe16(mut self.tx_buf, a, Trunc[u16](ParamFormat(&p)))
    }
    // Parameter values.
    try PushBe16(mut self.tx_buf, a, Trunc[u16](params.Len()))
    for p in params {
        try EncodeParam(mut self.tx_buf, a, &p)
    }
    // Result column format codes.
    try PushBe16(mut self.tx_buf, a, Trunc[u16](result_formats.Len()))
    for fmt in result_formats {
        try PushBe16(mut self.tx_buf, a, Trunc[u16](fmt))
    }
    try self.EndMsg(len_off)
}

Wire.WriteExecute(mut self, a: &Alloc, portal: str, max_rows: i32): Error!void {
    len_off := try self.BeginMsg(a, b'E')
    try PushCStr(mut self.tx_buf, a, portal)
    try PushBe32(mut self.tx_buf, a, Trunc[u32](max_rows))
    try self.EndMsg(len_off)
}

Wire.WriteSync(mut self, a: &Alloc): Error!void {
    len_off := try self.BeginMsg(a, b'S')
    try self.EndMsg(len_off)
}

Wire.WriteClose(mut self, a: &Alloc, kind: u8, name: str): Error!void {
    len_off := try self.BeginMsg(a, b'C')
    try self.tx_buf.Push(a, kind)
    try PushCStr(mut self.tx_buf, a, name)
    try self.EndMsg(len_off)
}

Wire.WriteCopyData(mut self, a: &Alloc, chunk: []u8): Error!void {
    len_off := try self.BeginMsg(a, b'd')
    try self.tx_buf.Extend(a, chunk)
    try self.EndMsg(len_off)
}

Wire.WriteCopyDone(mut self, a: &Alloc): Error!void {
    len_off := try self.BeginMsg(a, b'c')
    try self.EndMsg(len_off)
}

Wire.WriteCopyFail(mut self, a: &Alloc, msg: str): Error!void {
    len_off := try self.BeginMsg(a, b'f')
    try PushCStr(mut self.tx_buf, a, msg)
    try self.EndMsg(len_off)
}

Wire.WriteTerminate(mut self, a: &Alloc): Error!void {
    len_off := try self.BeginMsg(a, b'X')
    try self.EndMsg(len_off)
}

// EnsureRx guarantees at least need unread bytes exist in rx_buf[rx_pos..rx_end].
Wire.EnsureRx(mut self, a: &Alloc, io: Io, tr: &PgTransport, need: int): Error!void {
    if self.rx_end - self.rx_pos >= need {
        return
    }
    avail := self.rx_end - self.rx_pos
    if self.rx_pos > 0 {
        if avail > 0 {
            items := self.rx_buf.ItemsMut()
            // Shift unread prefix to offset 0 (CopyFrom uses memmove).
            for i in 0..avail {
                items[i] = items[self.rx_pos + i]
            }
        }
        self.rx_pos = 0
        self.rx_end = avail
    }
    if self.rx_buf.Len() < need {
        // The signed wire length includes four length bytes. Apply its
        // ceiling before adding the header even for a MaxInt user limit.
        max_body := if self.max_message_bytes > 0x7fff_fffb { 0x7fff_fffb } else { self.max_message_bytes }
        max_cap := max_body + 5
        var new_cap := self.rx_buf.Len()
        if new_cap < WireDefaultBufCap {
            new_cap = WireDefaultBufCap
        }
        for new_cap < need {
            if new_cap >= max_cap / 2 {
                new_cap = max_cap
                break
            }
            new_cap *= 2
        }
        if new_cap > max_cap {
            new_cap = max_cap
        }
        if new_cap < need {
            new_cap = need
        }
        try self.rx_buf.Resize(a, new_cap, 0)
    }
    for self.rx_end - self.rx_pos < need {
        buf := self.rx_buf.ItemsMut()
        n := try tr.Read(io, mut buf[self.rx_end..])
        if n == 0 {
            fail Closed
        }
        self.rx_end += n
    }
}

// ReadMsg reads one framed backend message, enforcing Limits.max_message_bytes.
// Returns (tag, body) where body borrows from self until the next ReadMsg call.
Wire.ReadMsg(mut self, a: &Alloc, io: Io, tr: &PgTransport): Error!(tag: u8, body: []u8) from self {
    try self.EnsureRx(a, io, tr, 5)
    hdr := self.rx_buf.Items()[self.rx_pos..self.rx_pos + 5]
    tag := hdr[0]
    raw_len := GetBeI32(hdr, 1)
    if raw_len < 4 {
        fail Protocol(detail: "wire message length below 4")
    }
    body_len := int(raw_len) - 4
    if body_len > self.max_message_bytes {
        fail Protocol(detail: "wire message exceeds max_message_bytes")
    }
    total := 5 + body_len
    try self.EnsureRx(a, io, tr, total)
    start := self.rx_pos + 5
    self.rx_pos += total
    return (tag, body: self.rx_buf.Items()[start..start + body_len])
}

// ParseServerError decodes a PostgreSQL ErrorResponse ('E') body into ServerError.
ParseServerError(body: []u8): ServerError {
    var severity := ErrTag.From("ERROR")
    var has_v := false
    var code := SqlCode.From("")
    var message := ErrMsg.From("")
    var detail := ErrDetail.From("")
    var hint := ErrHint.From("")
    var constraint := ErrIdent.From("")
    var schema := ErrIdent.From("")
    var table := ErrIdent.From("")
    var column := ErrIdent.From("")
    var pos := 0
    for pos < body.Len() {
        kind := body[pos]
        pos += 1
        if kind == 0 {
            break
        }
        start := pos
        for pos < body.Len() && body[pos] != 0 {
            pos += 1
        }
        val := str.From(body[start..pos]) else { "" }
        if pos < body.Len() {
            pos += 1
        }
        if kind == b'V' {
            severity = ErrTag.From(val)
            has_v = true
        } else if kind == b'S' && !has_v {
            severity = ErrTag.From(val)
        } else if kind == b'C' {
            code = SqlCode.From(val)
        } else if kind == b'M' {
            message = ErrMsg.From(val)
        } else if kind == b'D' {
            detail = ErrDetail.From(val)
        } else if kind == b'H' {
            hint = ErrHint.From(val)
        } else if kind == b'n' {
            constraint = ErrIdent.From(val)
        } else if kind == b's' {
            schema = ErrIdent.From(val)
        } else if kind == b't' {
            table = ErrIdent.From(val)
        } else if kind == b'c' {
            column = ErrIdent.From(val)
        }
    }
    return ServerError(severity, code, message, detail, hint, constraint, schema, table, column)
}
