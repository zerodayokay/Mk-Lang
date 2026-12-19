// Why: Redis speaks RESP2 and RESP3 over TCP/Unix/TLS byte streams; a zero-copy
// arena Value tree, zero-interpolation binary-safe request encoder, and bounded
// streaming decoder over a reusable heap buffer keep latency low and memory safe.
//
// What: Value, MapEntry, Arg, Value extractors, binary-safe request encoders,
// RedisTransport (Plain/Tls), RespReader (streaming RESP2+RESP3 parser with
// transparent '|' attribute skipping and strict Limits enforcement), and
// DecodeResp for in-memory decoding.
//
// How: request encoding writes directly into a reusable HeapList[u8] using
// stack digit/float buffers (std.text.Capped) with zero per-command heap allocs.
// RespReader buffers into a reusable 16 KiB HeapList[u8], tracks a scan offset
// so 1-byte chunked streams are O(n), checks Limits before allocating in the
// caller's arena, and reads large bulk payloads directly into arena bytes.

import std.net
import std.text
import std.tls

// Initial streaming read buffer size (16 KiB), write buffer size (4 KiB),
// idle buffer shrink threshold (256 KiB), and initial container capacity cap.
const DefaultRxCap: int = 16_384
const DefaultTxCap: int = 4_096
const MaxIdleBufCap: int = 262_144
const MaxInitListCap: int = 256

// Caps initial List pre-allocation so a hostile wire header like `*1048576`
// nested 32 deep cannot trigger multi-gigabyte pre-allocation DoS before real
// elements arrive; List still grows dynamically up to max_collection_len.
BoundedInitCap(count: int, bound: int): int {
    var c := if count < MaxInitListCap { count } else { MaxInitListCap }
    if bound >= 0 && bound < c {
        c = bound
    }
    return c
}

// Maximum consecutive RESP3 '|' attribute frames allowed before a value so a
// hostile peer cannot spin the decoder forever.
const MaxConsecutiveAttrs: int = 16

/// One key-value pair inside a RESP3 Map value.
export struct MapEntry {
    export key: Value
    export value: Value
}

/// A decoded RESP2 or RESP3 value allocated in the caller's arena. Plain view.
export enum Value {
    /// RESP2 `$-1` / `*-1` or RESP3 `_`.
    Null
    /// RESP2/RESP3 `+...`.
    SimpleStr(s: str)
    /// RESP2/RESP3 `$N\r\n<bytes>\r\n` (binary-safe, may contain NUL and CRLF).
    Bulk(b: []u8)
    /// RESP2/RESP3 `:N`.
    Int(n: i64)
    /// RESP3 `#t` or `#f`.
    Bool(b: bool)
    /// RESP3 `,F` (including `inf`, `-inf`, `nan`).
    Double(f: f64)
    /// RESP3 `(N` arbitrary-precision decimal integer preserved as ASCII text.
    BigNum(s: str)
    /// RESP3 `=N\r\n<3-byte fmt>:<data>\r\n` verbatim string.
    Verbatim(fmt: [3]u8, data: []u8)
    /// RESP2/RESP3 `*N` array.
    Array(items: []Value)
    /// RESP3 `%N` map.
    Map(entries: []MapEntry)
    /// RESP3 `~N` set.
    Set(items: []Value)
    /// RESP3 `>N` out-of-band push frame.
    Push(items: []Value)
    /// RESP2 `-` simple error or RESP3 `!` blob error with parsed prefix and message.
    ServerErr(kind: str, message: str)
}

/// Typed command argument for binary-safe RESP request encoding (zero interpolation).
export enum Arg {
    Str(s: str)
    Bytes(b: []u8)
    Int(n: int)
    I64(n: i64)
    F64(f: f64)
}

/// Reports whether self is Null. O(1).
export Value.IsNull(&self): bool {
    return match self {
        .Null { true }
        _ { false }
    }
}

/// Reports whether self is the Redis "+OK" (or bulk "OK") acknowledgement. O(1).
export Value.IsOk(&self): bool {
    return match self {
        .SimpleStr(s) { *s == "OK" }
        .Bulk(b) { (*b).Len() == 2 && (*b)[0] == b'O' && (*b)[1] == b'K' }
        _ { false }
    }
}

// ValueKindTag returns a numeric tag for self so KindNameOf can return a
// static str with zero loans for error payloads.
Value.KindTag(&self): u8 {
    return match self {
        .Null { 0 }
        .SimpleStr(..) { 1 }
        .Bulk(..) { 2 }
        .Int(..) { 3 }
        .Bool(..) { 4 }
        .Double(..) { 5 }
        .BigNum(..) { 6 }
        .Verbatim(..) { 7 }
        .Array(..) { 8 }
        .Map(..) { 9 }
        .Set(..) { 10 }
        .Push(..) { 11 }
        .ServerErr(..) { 12 }
    }
}

KindNameOf(tag: u8): str {
    return match tag {
        0 { "null" }
        1 { "simple_string" }
        2 { "bulk" }
        3 { "integer" }
        4 { "bool" }
        5 { "double" }
        6 { "bignum" }
        7 { "verbatim" }
        8 { "array" }
        9 { "map" }
        10 { "set" }
        11 { "push" }
        12 { "error" }
        _ { "unknown" }
    }
}

/// Static name of this value's RESP variant for diagnostics. O(1).
export Value.KindName(&self): str {
    return KindNameOf(self.KindTag())
}

/// Fails with the classified redis.Error if self is ServerErr; otherwise returns ok.
export Value.Check(&self): Error!void {
    match self {
        .ServerErr(kind, message) {
            fail ClassifyServerError(*kind, *message)
        }
        _ {}
    }
}

/// Extracts self as a UTF-8 string (SimpleStr, valid-UTF-8 Bulk, Verbatim, or BigNum).
export Value.AsStr(self): Error!str from self {
    tag := self.KindTag()
    return match self {
        .SimpleStr(s) { s }
        .Bulk(b) {
            str.From(b) else fail UnexpectedReply(want: "utf8 string", got: "binary bulk")
        }
        .Verbatim(data, ..) {
            str.From(data) else fail UnexpectedReply(want: "utf8 string", got: "binary verbatim")
        }
        .BigNum(s) { s }
        .ServerErr(kind, message) { fail ClassifyServerError(kind, message) }
        _ { fail UnexpectedReply(want: "string", got: KindNameOf(tag)) }
    }
}

/// Extracts self as raw bytes (Bulk, SimpleStr, Verbatim data, or BigNum).
export Value.AsBytes(self): Error![]u8 from self {
    tag := self.KindTag()
    return match self {
        .Bulk(b) { b }
        .SimpleStr(s) { s.AsBytes() }
        .Verbatim(data, ..) { data }
        .BigNum(s) { s.AsBytes() }
        .ServerErr(kind, message) { fail ClassifyServerError(kind, message) }
        _ { fail UnexpectedReply(want: "bytes", got: KindNameOf(tag)) }
    }
}

/// Extracts self as an i64 (Int, decimal string/bulk, or Bool as 1/0).
export Value.AsInt(self): Error!i64 {
    tag := self.KindTag()
    return match self {
        .Int(n) { n }
        .Bool(b) { if b { 1 } else { 0 } }
        .SimpleStr(s) {
            s.ParseInt() else fail UnexpectedReply(want: "integer", got: "simple_string")
        }
        .Bulk(b) {
            s := str.From(b) else fail UnexpectedReply(want: "integer", got: "binary bulk")
            s.ParseInt() else fail UnexpectedReply(want: "integer", got: "bulk")
        }
        .ServerErr(kind, message) { fail ClassifyServerError(kind, message) }
        _ { fail UnexpectedReply(want: "integer", got: KindNameOf(tag)) }
    }
}

/// Extracts self as an f64 (Double, Int, or numeric/inf/-inf/nan string/bulk).
export Value.AsF64(self): Error!f64 {
    tag := self.KindTag()
    return match self {
        .Double(f) { f }
        .Int(n) { Cast[f64](n) }
        .SimpleStr(s) {
            ParseRespDouble(s) else fail UnexpectedReply(want: "double", got: "simple_string")
        }
        .Bulk(b) {
            s := str.From(b) else fail UnexpectedReply(want: "double", got: "binary bulk")
            ParseRespDouble(s) else fail UnexpectedReply(want: "double", got: "bulk")
        }
        .ServerErr(kind, message) { fail ClassifyServerError(kind, message) }
        _ { fail UnexpectedReply(want: "double", got: KindNameOf(tag)) }
    }
}

/// Extracts self as a bool (RESP3 Bool or RESP2 integer 0/non-zero).
export Value.AsBool(self): Error!bool {
    tag := self.KindTag()
    return match self {
        .Bool(b) { b }
        .Int(n) { n != 0 }
        .ServerErr(kind, message) { fail ClassifyServerError(kind, message) }
        _ { fail UnexpectedReply(want: "bool", got: KindNameOf(tag)) }
    }
}

/// Extracts self as a slice of Values (Array, Set, or Push).
export Value.AsArray(self): Error![]Value from self {
    tag := self.KindTag()
    return match self {
        .Array(items) { items }
        .Set(items) { items }
        .Push(items) { items }
        .ServerErr(kind, message) { fail ClassifyServerError(kind, message) }
        _ { fail UnexpectedReply(want: "array", got: KindNameOf(tag)) }
    }
}

/// Extracts self as a RESP3 Map entry slice.
export Value.AsMap(self): Error![]MapEntry from self {
    tag := self.KindTag()
    return match self {
        .Map(entries) { entries }
        .ServerErr(kind, message) { fail ClassifyServerError(kind, message) }
        _ { fail UnexpectedReply(want: "map", got: KindNameOf(tag)) }
    }
}

/// Extracts self as map entries, accepting both RESP3 Map and RESP2 flat
/// even-length Array `[k0, v0, k1, v1, ...]`.
export Value.AsMapOrPairs(self into a, a: &Arena): Error![]MapEntry from a, self {
    tag := self.KindTag()
    return match self {
        .Map(entries) { entries }
        .Array(items) {
            if items.Len() % 2 != 0 {
                fail UnexpectedReply(want: "even-length array", got: "odd-length array")
            }
            n := items.Len() / 2
            var out := try List[MapEntry].WithCapacity(a, n)
            for i in 0..n {
                try out.Push(MapEntry(key: items[2 * i], value: items[2 * i + 1]))
            }
            out.Done()[..]
        }
        .ServerErr(kind, message) { fail ClassifyServerError(kind, message) }
        _ { fail UnexpectedReply(want: "map", got: KindNameOf(tag)) }
    }
}

// ParseRespDouble parses RESP3 doubles and Redis float bulk strings, including
// "inf", "+inf", "-inf", "infinity", "-infinity", and "nan" (any ASCII case).
ParseRespDouble(s: str): ParseError!f64 {
    if s.Len() == 0 {
        fail ParseError
    }
    return try s.ParseFloat()
}

// ---------------------------------------------------------------------------
// Binary-safe RESP request encoder (writes directly into reusable tx buffer)
// ---------------------------------------------------------------------------

// AppendAsciiI64 writes decimal ASCII for n into dst without allocating.
AppendAsciiI64(alloc: &Alloc, dst: mut HeapList[u8], n: i64): OutOfMemory!void {
    var tmp: [24]u8 = [0; 24]
    var i := 24
    var u := Trunc[u64](n)
    neg := n < 0
    if neg {
        u = 0 -% u
    }
    if u == 0 {
        i -= 1
        tmp[i] = b'0'
    } else {
        for u > 0 {
            i -= 1
            tmp[i] = b'0' + Trunc[u8](u % 10)
            u /= 10
        }
    }
    if neg {
        i -= 1
        tmp[i] = b'-'
    }
    try dst.Extend(alloc, tmp[i..24])
}

// AppendArrayHeader writes "*<count>\r\n" into dst.
AppendArrayHeader(alloc: &Alloc, dst: mut HeapList[u8], count: int): OutOfMemory!void {
    try dst.Push(alloc, b'*')
    try AppendAsciiI64(alloc, dst, i64(count))
    try dst.Extend(alloc, b"\r\n")
}

// AppendBulkBytes writes "$<len>\r\n<bytes>\r\n" verbatim (binary-safe).
AppendBulkBytes(alloc: &Alloc, dst: mut HeapList[u8], data: []u8): OutOfMemory!void {
    try dst.Push(alloc, b'$')
    try AppendAsciiI64(alloc, dst, i64(data.Len()))
    try dst.Extend(alloc, b"\r\n")
    try dst.Extend(alloc, data)
    try dst.Extend(alloc, b"\r\n")
}

// AppendBulkStr writes "$<len>\r\n<s>\r\n" verbatim.
AppendBulkStr(alloc: &Alloc, dst: mut HeapList[u8], s: str): OutOfMemory!void {
    try AppendBulkBytes(alloc, dst, s.AsBytes())
}

// AppendBulkI64 writes an integer argument as a RESP bulk string.
AppendBulkI64(alloc: &Alloc, dst: mut HeapList[u8], n: i64): OutOfMemory!void {
    var tmp: [24]u8 = [0; 24]
    var i := 24
    var u := Trunc[u64](n)
    neg := n < 0
    if neg {
        u = 0 -% u
    }
    if u == 0 {
        i -= 1
        tmp[i] = b'0'
    } else {
        for u > 0 {
            i -= 1
            tmp[i] = b'0' + Trunc[u8](u % 10)
            u /= 10
        }
    }
    if neg {
        i -= 1
        tmp[i] = b'-'
    }
    try AppendBulkBytes(alloc, dst, tmp[i..24])
}

// AppendBulkF64 formats f into a stack buffer (handling inf/-inf/nan cleanly)
// and appends it as a RESP bulk string without allocating.
AppendBulkF64(alloc: &Alloc, dst: mut HeapList[u8], f: f64): OutOfMemory!void {
    bits := f.Bits()
    abs_bits := bits & 0x7FFF_FFFF_FFFF_FFFF
    if abs_bits == 0x7FF0_0000_0000_0000 {
        if (bits >> 63) != 0 {
            try AppendBulkBytes(alloc, dst, b"-inf")
        } else {
            try AppendBulkBytes(alloc, dst, b"inf")
        }
        return
    }
    if abs_bits > 0x7FF0_0000_0000_0000 {
        try AppendBulkBytes(alloc, dst, b"nan")
        return
    }
    var buf: [64]u8 = [0; 64]
    var cap := text.Capped.New(mut buf)
    var w := cap.Writer()
    Print(mut w, "{f}", (f)) else {}
    try AppendBulkBytes(alloc, dst, cap.Bytes())
}

// AppendArg writes one Arg as a RESP bulk string.
AppendArg(alloc: &Alloc, dst: mut HeapList[u8], arg: Arg): OutOfMemory!void {
    match arg {
        .Str(s) { try AppendBulkStr(alloc, dst, s) }
        .Bytes(b) { try AppendBulkBytes(alloc, dst, b) }
        .Int(n) { try AppendBulkI64(alloc, dst, i64(n)) }
        .I64(n) { try AppendBulkI64(alloc, dst, n) }
        .F64(f) { try AppendBulkF64(alloc, dst, f) }
    }
}

/// Append a RESP array of typed arguments to dst in linear time.
/// On OutOfMemory the old bytes and length remain. Capacity may grow.
export EncodeCommand(alloc: &Alloc, dst: mut HeapList[u8], args: []Arg): OutOfMemory!void {
    mark := dst.Len()
    onerr dst.Truncate(mark)
    try AppendArrayHeader(alloc, dst, args.Len())
    for arg in args {
        try AppendArg(alloc, dst, arg)
    }
}

/// Append a RESP array of strings to dst in linear time.
/// On OutOfMemory the old bytes and length remain. Capacity may grow.
export EncodeStrCommand(alloc: &Alloc, dst: mut HeapList[u8], args: []str): OutOfMemory!void {
    mark := dst.Len()
    onerr dst.Truncate(mark)
    try AppendArrayHeader(alloc, dst, args.Len())
    for s in args {
        try AppendBulkStr(alloc, dst, s)
    }
}

// ---------------------------------------------------------------------------
// Transport abstraction (Plain net.Conn or TLS tls.Conn)
// ---------------------------------------------------------------------------

// RedisTransport unifies plaintext TCP/Unix connections and TLS connections
// while keeping exact tls.Error variants without extra boxing.
enum RedisTransport {
    Plain(conn: net.Conn)
    Tls(conn: tls.Conn)
}

// TransportRef borrows either a plain net.Conn or a tls.Conn so RespReader and
// handshake helpers operate identically on both owned and borrowed transports.
enum TransportRef {
    Plain(conn: &net.Conn)
    Tls(conn: &tls.Conn)
}

RedisTransport.Ref(&self): TransportRef from self {
    return match self {
        .Plain(conn) { TransportRef.Plain(conn) }
        .Tls(conn) { TransportRef.Tls(conn) }
    }
}

TransportRef.Read(&self, io: Io, buf: mut []u8): Error!int {
    return match self {
        .Plain(conn) { try (*conn).Read(io, buf) }
        .Tls(conn) { try (*conn).Read(io, buf) }
    }
}

TransportRef.WriteAll(&self, io: Io, data: []u8): Error!void {
    match self {
        .Plain(conn) { try (*conn).WriteAll(io, data) }
        .Tls(conn) { try (*conn).WriteAll(io, data) }
    }
}

RedisTransport.Read(&self, io: Io, buf: mut []u8): Error!int {
    return try self.Ref().Read(io, buf)
}

RedisTransport.WriteAll(&self, io: Io, data: []u8): Error!void {
    try self.Ref().WriteAll(io, data)
}

RedisTransport.Close(self, io: Io) {
    match self {
        .Plain(conn) {
            conn.Close(io) else {
                conn.Abandon()
            }
        }
        .Tls(conn) {
            conn.Close(io) else {
                conn.Abandon()
            }
        }
    }
}

RedisTransport.Abandon(self) {
    match self {
        .Plain(conn) { conn.Abandon() }
        .Tls(conn) { conn.Abandon() }
    }
}

// ---------------------------------------------------------------------------
// Streaming RESP2 + RESP3 reader over a reusable heap buffer
// ---------------------------------------------------------------------------

// RespReader reads complete RESP2/RESP3 frames from a RedisTransport using a
// single reusable heap buffer (zero per-command heap allocation).
linear view struct RespReader {
    buf: HeapList[u8]
    pos: int
    end: int
    limits: Limits
    // Bytes still allowed, UnlimitedReplies or AllowanceExceeded.
    left: int
}

RespReader.New(alloc: &Alloc, limits: Limits): OutOfMemory!RespReader {
    var buf := try HeapList[u8].WithCapacity(alloc, DefaultRxCap)
    onerr buf.Free(alloc)
    try buf.Resize(alloc, DefaultRxCap, 0)
    return RespReader(buf, pos: 0, end: 0, limits: NormalizeLimits(limits), left: UnlimitedReplies)
}

RespReader.Free(self, alloc: &Alloc) {
    RespReader(buf, ..) := self
    buf.Free(alloc)
}

// A small prefetched suffix need not pin an oversized buffer. Keep
// every unread byte, including a partial header from the following frame.
RespReader.ShrinkIfIdle(mut self, alloc: &Alloc) {
    left := self.end - self.pos
    if left == 0 {
        self.pos = 0
        self.end = 0
    }
    if self.buf.Cap() > MaxIdleBufCap && left <= MaxIdleBufCap {
        self.Compact()
        keep := if left > DefaultRxCap { left } else { DefaultRxCap }
        if self.buf.Len() > keep {
            self.buf.Truncate(keep)
        }
        self.buf.ShrinkToFit(alloc)
    }
}

// Compact moves unconsumed buffered bytes to index 0 when pos > 0.
RespReader.Compact(mut self) {
    avail := self.end - self.pos
    if avail == 0 {
        self.pos = 0
        self.end = 0
        return
    }
    if self.pos > 0 {
        items := self.buf.ItemsMut()
        for i in 0..avail {
            items[i] = items[self.pos + i]
        }
        self.pos = 0
        self.end = avail
    }
}

// FillOnce reads at least 1 more byte into buf, compacting and growing if needed.
// Fails with Closed on unexpected EOF.
RespReader.FillOnce(
    mut self,
    alloc: &Alloc,
    io: Io,
    tr: TransportRef,
    max_buf: int,
): Error!void {
    if self.end == self.buf.Len() {
        if self.pos > 0 {
            self.Compact()
        }
        if self.end == self.buf.Len() {
            if self.buf.Len() >= max_buf {
                fail FrameTooLarge
            }
            next := if self.buf.Len() <= max_buf / 2 { self.buf.Len() * 2 } else { max_buf }
            if next <= self.buf.Len() {
                fail FrameTooLarge
            }
            try self.buf.Resize(alloc, next, 0)
        }
    }
    n := try tr.Read(io, mut self.buf.ItemsMut()[self.end..])
    if n == 0 {
        fail Closed
    }
    self.end += n
}

// The two CRLF bytes count against representable storage even if the
// caller allows an arbitrarily long header or bulk payload.
const MaxPayload: int = 9223372036854775805

LineSpace(limit: int): int {
    if limit > MaxPayload {
        return MaxPayload + 2
    }
    return limit + 2
}

// PeekByte returns the next unread byte without consuming it. If no byte is
// buffered, fills once; a Canceled error before any byte is read leaves the
// stream position completely unchanged.
RespReader.PeekByte(mut self, alloc: &Alloc, io: Io, tr: TransportRef): Error!u8 {
    if self.pos == self.end {
        try self.FillOnce(alloc, io, tr, LineSpace(self.limits.max_line_bytes))
    }
    return self.buf.Items()[self.pos]
}

// ReadLineRange reads until "\r\n", enforces max_line_bytes, consumes the line
// and its CRLF, and returns the byte slice range `(start, end)` inside self.buf
// valid until the next FillOnce/Compact call.
RespReader.ReadLineRange(
    mut self,
    alloc: &Alloc,
    io: Io,
    tr: TransportRef,
): Error!(start: int, end: int) {
    line_cap := LineSpace(self.limits.max_line_bytes)
    capped := self.left >= 0 && self.left < line_cap
    max_raw := if capped { self.left } else { line_cap }
    if max_raw < 3 {
        fail self.ExceedAllowance()
    }
    var scan := self.pos
    for {
        bytes := self.buf.Items()
        if nl := bytes[scan..self.end].Index(&b'\n') {
            idx := scan + nl
            if idx == self.pos || bytes[idx - 1] != b'\r' {
                fail ProtocolError(detail: "bare LF without CR in RESP line")
            }
            line_start := self.pos
            line_end := idx - 1
            if line_end - line_start > self.limits.max_line_bytes {
                fail FrameTooLarge
            }
            try self.Charge(idx + 1 - line_start)
            self.pos = idx + 1
            return (start: line_start, end: line_end)
        }
        avail := self.end - self.pos
        if avail >= max_raw {
            if capped {
                fail self.ExceedAllowance()
            }
            fail FrameTooLarge
        }
        // Keep the last byte in scan range in case '\r' landed at end-1 and '\n' arrives next.
        scan = if self.end > self.pos { self.end - 1 } else { self.pos }
        before_pos := self.pos
        try self.FillOnce(alloc, io, tr, max_raw)
        if self.pos != before_pos {
            // Buffer was compacted; shift scan cursor by the compaction delta.
            scan -= before_pos - self.pos
        }
    }
}

// ReadExactInto fills dst completely from buffered bytes first, then directly
// from tr without extra copying.
RespReader.ReadExactInto(
    mut self,
    io: Io,
    tr: TransportRef,
    dst: mut []u8,
): Error!void {
    var filled := 0
    want := dst.Len()
    avail := self.end - self.pos
    if avail > 0 {
        take := if avail < want { avail } else { want }
        (mut dst[0..take]).CopyFrom(self.buf.Items()[self.pos..self.pos + take])
        self.pos += take
        filled = take
    }
    for filled < want {
        n := try tr.Read(io, mut dst[filled..want])
        if n == 0 {
            fail Closed
        }
        filled += n
    }
}

// ReadBulkPayload reads `len` bytes into a fresh arena slice followed by CRLF.
RespReader.ReadBulkPayload(
    mut self,
    alloc: &Alloc,
    a: &Arena,
    io: Io,
    tr: TransportRef,
    len: int,
): Error![]u8 from a {
    if len > MaxPayload || len > self.limits.max_bulk_bytes {
        fail FrameTooLarge
    }
    try self.Charge(len + 2)
    out := try a.BytesUninit(len)
    if len > 0 {
        try self.ReadExactInto(io, tr, mut out[..])
    }
    // Verify trailing "\r\n" from buffer (fast path) or transport.
    var crlf: [2]u8 = [0; 2]
    if self.end - self.pos >= 2 {
        items := self.buf.Items()
        crlf[0] = items[self.pos]
        crlf[1] = items[self.pos + 1]
        self.pos += 2
    } else {
        for self.end - self.pos < 2 {
            try self.FillOnce(alloc, io, tr, LineSpace(self.limits.max_line_bytes))
        }
        items := self.buf.Items()
        crlf[0] = items[self.pos]
        crlf[1] = items[self.pos + 1]
        self.pos += 2
    }
    if crlf[0] != b'\r' || crlf[1] != b'\n' {
        fail ProtocolError(detail: "missing CRLF after bulk payload")
    }
    return out[..]
}

// ParseHeaderInt parses a RESP header length or integer from ASCII bytes.
ParseHeaderInt(bytes: []u8): Error!i64 {
    s := str.From(bytes) else fail ProtocolError(detail: "non-UTF-8 integer header")
    return s.ParseInt() else fail ProtocolError(detail: "invalid RESP integer")
}

// ValidBigNum reports whether b is a valid RESP3 BigNum (optional sign + ASCII digits).
ValidBigNum(b: []u8): bool {
    if b.Len() == 0 {
        return false
    }
    var i := 0
    if b[0] == b'-' || b[0] == b'+' {
        i = 1
    }
    if i >= b.Len() {
        return false
    }
    for i < b.Len() {
        if b[i] < b'0' || b[i] > b'9' {
            return false
        }
        i += 1
    }
    return true
}

// DupUtf8 validates UTF-8 and copies b into a.
DupUtf8(a: &Arena, b: []u8): Error!str from a {
    s := str.From(b) else fail ProtocolError(detail: "invalid UTF-8 in RESP text frame")
    return try a.Dup(s)
}

// DecodeScalarFrame decodes a single-line RESP2/RESP3 frame (`+`, `-`, `:`,
// `_`, `#`, `,`, `(`) from its prefix and body bytes. Returns none for
// multi-line / container prefixes (`$`, `*`, `!`, `=`, `%`, `~`, `>`).
DecodeScalarFrame(a: &Arena, prefix: u8, body: []u8): Error!?Value from a {
    return match prefix {
        b'+' {
            some(Value.SimpleStr(s: try DupUtf8(a, body)))
        }
        b'-' {
            raw := try DupUtf8(a, body)
            parts := ParseServerErrorLine(raw)
            some(Value.ServerErr(kind: parts.kind, message: parts.message))
        }
        b':' {
            some(Value.Int(n: try ParseHeaderInt(body)))
        }
        b'_' {
            if body.Len() != 0 {
                fail ProtocolError(detail: "non-empty RESP3 null payload")
            }
            some(Value.Null)
        }
        b'#' {
            if body.Len() != 1 {
                fail ProtocolError(detail: "invalid RESP3 bool payload")
            }
            if body[0] == b't' {
                return some(Value.Bool(b: true))
            }
            if body[0] == b'f' {
                return some(Value.Bool(b: false))
            }
            fail ProtocolError(detail: "invalid RESP3 bool character")
        }
        b',' {
            s := str.From(body) else fail ProtocolError(detail: "invalid UTF-8 in double")
            f := ParseRespDouble(s) else fail ProtocolError(detail: "invalid RESP3 double")
            some(Value.Double(f))
        }
        b'(' {
            if !ValidBigNum(body) {
                fail ProtocolError(detail: "invalid RESP3 bignum")
            }
            some(Value.BigNum(s: try DupUtf8(a, body)))
        }
        _ { none }
    }
}

// DecodeBlobError parses a RESP3 `!` blob payload into Value.ServerErr.
DecodeBlobError(data: []u8): Error!Value from data {
    raw := str.From(data) else fail ProtocolError(detail: "invalid UTF-8 in blob error")
    parts := ParseServerErrorLine(raw)
    return Value.ServerErr(kind: parts.kind, message: parts.message)
}

// DecodeVerbatim parses a RESP3 `=` verbatim payload (`<3-byte fmt>:<data>`).
DecodeVerbatim(data: []u8): Error!Value from data {
    if data.Len() < 4 || data[3] != b':' {
        fail ProtocolError(detail: "verbatim string missing 'fmt:' prefix")
    }
    fmt: [3]u8 = [data[0], data[1], data[2]]
    return Value.Verbatim(fmt, data: data[4..])
}

// ReadValue reads one complete RESP2/RESP3 value into a, transparently skipping
// any RESP3 '|' attribute prefixes while enforcing all Limits.
RespReader.ReadValue(
    mut self,
    alloc: &Alloc,
    a: &Arena,
    io: Io,
    tr: TransportRef,
): Error!Value from a {
    return try self.ReadValueDepth(alloc, a, io, tr, 0)
}

RespReader.ReadValueDepth(
    mut self,
    alloc: &Alloc,
    a: &Arena,
    io: Io,
    tr: TransportRef,
    depth: int,
): Error!Value from a {
    line := try self.ReadHeader(alloc, a, io, tr, depth)
    return try self.ReadBody(alloc, a, io, tr, depth, line)
}

// Consume all attributes before choosing an arena for the actual value.
// In particular, an attributed push belongs in scratch just like a bare push.
RespReader.ReadHeader(
    mut self,
    alloc: &Alloc,
    a: &Arena,
    io: Io,
    tr: TransportRef,
    depth: int,
): Error!(start: int, end: int) {
    var attrs_seen := 0
    for {
        line := try self.ReadLineRange(alloc, io, tr)
        if line.end <= line.start {
            fail ProtocolError(detail: "empty RESP frame header")
        }
        prefix := self.buf.Items()[line.start]
        body_start := line.start + 1
        body_end := line.end

        if prefix == b'|' {
            attrs_seen += 1
            if attrs_seen > MaxConsecutiveAttrs {
                fail ProtocolError(detail: "too many consecutive RESP3 attribute frames")
            }
            if depth >= self.limits.max_depth {
                fail NestingTooDeep
            }
            n := try ParseHeaderInt(self.buf.Items()[body_start..body_end])
            if n < 0 {
                fail ProtocolError(detail: "negative RESP3 attribute length")
            }
            if n > i64(self.limits.max_collection_len) {
                fail FrameTooLarge
            }
            try self.CheckChildren(int(n), 6)
            var scratch := try a.Sub()
            defer scratch.Free()
            for _ in 0..int(n) {
                _ = try self.ReadValueDepth(alloc, &scratch, io, tr, depth + 1)
                _ = try self.ReadValueDepth(alloc, &scratch, io, tr, depth + 1)
            }
            continue
        }
        return line
    }
}

RespReader.ReadBody(
    mut self,
    alloc: &Alloc,
    a: &Arena,
    io: Io,
    tr: TransportRef,
    depth: int,
    line: (start: int, end: int),
): Error!Value from a {
    prefix := self.buf.Items()[line.start]
    body_start := line.start + 1
    body_end := line.end
    if v := try DecodeScalarFrame(a, prefix, self.buf.Items()[body_start..body_end]) {
        return v
    }
    if prefix != b'$' && prefix != b'!' && prefix != b'=' && prefix != b'*' && prefix != b'~' && prefix != b'>' && prefix != b'%' {
        fail ProtocolError(detail: "unknown RESP type prefix")
    }
    n := try ParseHeaderInt(self.buf.Items()[body_start..body_end])
    match prefix {
        b'$' {
            if n == -1 {
                return Value.Null
            }
            if n < -1 {
                fail ProtocolError(detail: "invalid negative bulk length")
            }
            if n > i64(self.limits.max_bulk_bytes) {
                fail FrameTooLarge
            }
            return Value.Bulk(b: try self.ReadBulkPayload(alloc, a, io, tr, int(n)))
        }
        b'!' {
            if n < 0 {
                fail ProtocolError(detail: "negative RESP3 blob error length")
            }
            if n > i64(self.limits.max_bulk_bytes) {
                fail FrameTooLarge
            }
            return try DecodeBlobError(try self.ReadBulkPayload(alloc, a, io, tr, int(n)))
        }
        b'=' {
            if n < 4 {
                fail ProtocolError(detail: "verbatim string shorter than 4 bytes")
            }
            if n > i64(self.limits.max_bulk_bytes) {
                fail FrameTooLarge
            }
            return try DecodeVerbatim(try self.ReadBulkPayload(alloc, a, io, tr, int(n)))
        }
        b'*' | b'~' | b'>' {
            if prefix == b'*' && n == -1 {
                return Value.Null
            }
            if n < 0 {
                fail ProtocolError(detail: "invalid negative collection length")
            }
            if n > i64(self.limits.max_collection_len) {
                fail FrameTooLarge
            }
            if depth >= self.limits.max_depth {
                fail NestingTooDeep
            }
            count := int(n)
            try self.CheckChildren(count, 3)
            var items := try List[Value].WithCapacity(a, BoundedInitCap(count, MaxInitListCap))
            for _ in 0..count {
                try items.Push(try self.ReadValueDepth(alloc, a, io, tr, depth + 1))
            }
            slice := items.Done()[..]
            if prefix == b'~' {
                return Value.Set(items: slice)
            }
            if prefix == b'>' {
                return Value.Push(items: slice)
            }
            return Value.Array(items: slice)
        }
        b'%' {
            if n < 0 {
                fail ProtocolError(detail: "negative RESP3 map length")
            }
            if n > i64(self.limits.max_collection_len) {
                fail FrameTooLarge
            }
            if depth >= self.limits.max_depth {
                fail NestingTooDeep
            }
            count := int(n)
            try self.CheckChildren(count, 6)
            var entries := try List[MapEntry].WithCapacity(
                a,
                BoundedInitCap(count, MaxInitListCap),
            )
            for _ in 0..count {
                k := try self.ReadValueDepth(alloc, a, io, tr, depth + 1)
                v := try self.ReadValueDepth(alloc, a, io, tr, depth + 1)
                try entries.Push(MapEntry(key: k, value: v))
            }
            return Value.Map(entries: entries.Done()[..])
        }
        _ {
            fail ProtocolError(detail: "unknown RESP type prefix")
        }
    }
}

// ---------------------------------------------------------------------------
// In-memory RESP slice decoder (handy for offline codec tests & tools)
// ---------------------------------------------------------------------------

struct SliceCursor {
    data: []u8
    pos: int
    limits: Limits
}

SliceCursor.ReadLine(mut self): Error!(start: int, end: int) {
    rem := self.data[self.pos..]
    nl := rem.Index(&b'\n') else fail ProtocolError(detail: "truncated RESP line")
    if nl == 0 || rem[nl - 1] != b'\r' {
        fail ProtocolError(detail: "bare LF without CR in RESP line")
    }
    line_len := nl - 1
    if line_len > self.limits.max_line_bytes {
        fail FrameTooLarge
    }
    start := self.pos
    self.pos += nl + 1
    return (start, end: start + line_len)
}

SliceCursor.ReadBulk(mut self, a: &Arena, len: int): Error![]u8 from a {
    if len > MaxPayload || len > self.limits.max_bulk_bytes {
        fail FrameTooLarge
    }
    if self.data.Len() - self.pos - 2 < len {
        fail ProtocolError(detail: "truncated RESP bulk payload")
    }
    if self.data[self.pos + len] != b'\r' || self.data[self.pos + len + 1] != b'\n' {
        fail ProtocolError(detail: "missing CRLF after bulk payload")
    }
    out := try a.BytesUninit(len)
    if len > 0 {
        out.CopyFrom(self.data[self.pos..self.pos + len])
    }
    self.pos += len + 2
    return out[..]
}

SliceCursor.DecodeDepth(mut self, a: &Arena, depth: int): Error!Value from a {
    var attrs_seen := 0
    for {
        line := try self.ReadLine()
        if line.end <= line.start {
            fail ProtocolError(detail: "empty RESP frame header")
        }
        prefix := self.data[line.start]
        body := self.data[line.start + 1..line.end]
        if prefix == b'|' {
            attrs_seen += 1
            if attrs_seen > MaxConsecutiveAttrs {
                fail ProtocolError(detail: "too many consecutive RESP3 attribute frames")
            }
            if depth >= self.limits.max_depth {
                fail NestingTooDeep
            }
            n := try ParseHeaderInt(body)
            if n < 0 {
                fail ProtocolError(detail: "negative RESP3 attribute length")
            }
            if n > i64(self.limits.max_collection_len) {
                fail FrameTooLarge
            }
            var scratch := try a.Sub()
            defer scratch.Free()
            for _ in 0..int(n) {
                _ = try self.DecodeDepth(&scratch, depth + 1)
                _ = try self.DecodeDepth(&scratch, depth + 1)
            }
            continue
        }
        if v := try DecodeScalarFrame(a, prefix, body) {
            return v
        }
        if prefix != b'$' && prefix != b'!' && prefix != b'=' && prefix != b'*' && prefix != b'~' && prefix != b'>' && prefix != b'%' {
            fail ProtocolError(detail: "unknown RESP type prefix")
        }
        n := try ParseHeaderInt(body)
        match prefix {
            b'$' {
                if n == -1 {
                    return Value.Null
                }
                if n < -1 {
                    fail ProtocolError(detail: "invalid negative bulk length")
                }
                if n > i64(self.limits.max_bulk_bytes) {
                    fail FrameTooLarge
                }
                return Value.Bulk(b: try self.ReadBulk(a, int(n)))
            }
            b'!' {
                if n < 0 {
                    fail ProtocolError(detail: "negative RESP3 blob error length")
                }
                if n > i64(self.limits.max_bulk_bytes) {
                    fail FrameTooLarge
                }
                return try DecodeBlobError(try self.ReadBulk(a, int(n)))
            }
            b'=' {
                if n < 4 {
                    fail ProtocolError(detail: "verbatim string shorter than 4 bytes")
                }
                if n > i64(self.limits.max_bulk_bytes) {
                    fail FrameTooLarge
                }
                return try DecodeVerbatim(try self.ReadBulk(a, int(n)))
            }
            b'*' | b'~' | b'>' {
                if prefix == b'*' && n == -1 {
                    return Value.Null
                }
                if n < 0 {
                    fail ProtocolError(detail: "invalid negative collection length")
                }
                if n > i64(self.limits.max_collection_len) {
                    fail FrameTooLarge
                }
                if depth >= self.limits.max_depth {
                    fail NestingTooDeep
                }
                count := int(n)
                rem_bound := (self.data.Len() - self.pos) / 2
                var items := try List[Value].WithCapacity(a, BoundedInitCap(count, rem_bound))
                for _ in 0..count {
                    try items.Push(try self.DecodeDepth(a, depth + 1))
                }
                slice := items.Done()[..]
                if prefix == b'~' {
                    return Value.Set(items: slice)
                }
                if prefix == b'>' {
                    return Value.Push(items: slice)
                }
                return Value.Array(items: slice)
            }
            b'%' {
                if n < 0 {
                    fail ProtocolError(detail: "negative RESP3 map length")
                }
                if n > i64(self.limits.max_collection_len) {
                    fail FrameTooLarge
                }
                if depth >= self.limits.max_depth {
                    fail NestingTooDeep
                }
                count := int(n)
                rem_bound := (self.data.Len() - self.pos) / 2
                var entries := try List[MapEntry].WithCapacity(a, BoundedInitCap(count, rem_bound))
                for _ in 0..count {
                    k := try self.DecodeDepth(a, depth + 1)
                    v := try self.DecodeDepth(a, depth + 1)
                    try entries.Push(MapEntry(key: k, value: v))
                }
                return Value.Map(entries: entries.Done()[..])
            }
            _ {
                fail ProtocolError(detail: "unknown RESP type prefix")
            }
        }
    }
}

/// Decodes a single RESP2/RESP3 frame from an in-memory byte slice into a,
/// returning the decoded Value and the number of bytes consumed.
export DecodeResp(
    a: &Arena,
    data: []u8,
    limits: Limits,
): Error!(value: Value, consumed: int) from a {
    var cur := SliceCursor(data, pos: 0, limits: NormalizeLimits(limits))
    v := try cur.DecodeDepth(a, 0)
    return (value: v, consumed: cur.pos)
}
