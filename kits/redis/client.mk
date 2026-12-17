// Why: a Redis client must manage connection setup (TCP/Unix/TLS), automatic
// RESP3 HELLO 3 negotiation with RESP2 fallback, transparent push-frame
// skipping, and taint tracking on cancellation or transport faults so callers
// and pools never desync on a half-read stream.
//
// What: Client (linear view struct), Connect, ConnectUrl, ConnectTransport,
// HELLO 3 / RESP2 handshake, Do, DoStr, DoRaw, Protocol, IsDirty, Close,
// Abandon, and internal send/receive helpers shared by commands, pipeline,
// transactions, and Pub/Sub.
//
// How: Client owns its RedisTransport, reusable RespReader (16 KiB heap buffer),
// and reusable tx HeapList[u8] (4 KiB heap buffer). Before sending any command
// Client sets dirty = true and clears it only after the full wire reply is
// decoded; any I/O error, cancel, or protocol error leaves dirty = true so
// later calls fail with DirtyConn and Pool.Release discards the connection.

import std.net
import std.time
import std.tls
import std.x509

// Maximum consecutive out-of-band RESP3 '>' push frames skipped while waiting
// for a single command reply.
const MaxConsecutivePushes: int = 1024

/// A single connected Redis client speaking RESP2 or RESP3 over TCP, Unix
/// sockets, or TLS. Linear: end with Close(io), Abandon(), or IntoPubSub().
/// Send (so Pool stores idle Clients inside a Mutex across tasks).
export linear view struct Client {
    heap: &Heap
    transport: RedisTransport
    rx: RespReader
    tx: HeapList[u8]
    protocol: Protocol
    dirty: bool
    db: int
}

// IsCanceledError reports whether e is the prelude Canceled error.
IsCanceledError(e: &Error): bool {
    return match *e {
        Canceled { true }
        _ { false }
    }
}

// StripBrackets removes surrounding '[' and ']' from an IPv6 literal for TLS SNI.
StripBrackets(host: str): str from host {
    if host.Len() >= 2 && host.Byte(0) == b'[' && host.Byte(host.Len() - 1) == b']' {
        return host[1..host.Len() - 1]
    }
    return host
}

// FormatDialAddr formats host and port as "host:port" or "[ipv6]:port" in a.
FormatDialAddr(a: &Arena, host: str, port: int): OutOfMemory!str from a {
    if host.Has(":") && !host.StartsWith("[") {
        return try a.Fmt("[{host}]:{port}", (host, port))
    }
    return try a.Fmt("{host}:{port}", (host, port))
}

// ShouldFallbackToResp2 reports whether a HELLO 3 server error indicates that
// the server does not support RESP3 / HELLO and Auto mode should fall back to
// RESP2 + AUTH. Auth failures (WRONGPASS/NOAUTH/NOPERM) return false.
ShouldFallbackToResp2(kind: str, message: str): bool {
    if kind == "NOPROTO" {
        return true
    }
    if kind == "ERR" {
        if message.Has("unknown command") || message.Has("UNKNOWN COMMAND") || message.Has("HELLO") || message.Has("hello") || message.Has("not supported") {
            return true
        }
    }
    return false
}

/// Connects to Redis according to cfg (TCP or Unix socket, optional TLS 1.2/1.3,
/// automatic RESP3 HELLO 3 negotiation with RESP2 fallback, ACL auth, client
/// name, and SELECT db). Bounded by cfg.connect_timeout.
export Connect(h: &Heap, a: &Arena, io: Io, cfg: &Config): Error!Client from h {
    c := NormalizeConfig(cfg)
    scope s := io.Scope() {
        s.CancelAfter(c.connect_timeout)
        client := ConnectInner(h, a, io, &c) else e {
            if s.Expired() && IsCanceledError(&e) {
                fail time.TimedOut
            }
            fail e
        }
        return client
    }
}

/// Parses url_str (`redis://`, `rediss://`, `unix://`) and connects to Redis.
export ConnectUrl(h: &Heap, a: &Arena, io: Io, url_str: str): Error!Client from h {
    var scratch := try a.Sub()
    defer scratch.Free()
    cfg := try ParseUrl(&scratch, url_str)
    return try Connect(h, &scratch, io, &cfg)
}

/// Wraps an already-connected net.Conn (for example a std.sim simulated stream
/// or custom net.Transport) and runs the Redis HELLO/AUTH/SELECT handshake.
/// On failure, conn stays unmoved with the caller so the caller can close or
/// abandon it (matching std.tls.Client).
export ConnectTransport(
    h: &Heap,
    a: &Arena,
    io: Io,
    conn: net.Conn,
    cfg: &Config,
): Error!Client from h, conn {
    c := NormalizeConfig(cfg)
    alloc := h.Alloc()
    var rx := try RespReader.New(alloc, c.limits)
    onerr rx.Free(alloc)
    var tx := try HeapList[u8].WithCapacity(alloc, DefaultTxCap)
    onerr tx.Free(alloc)
    res := try HandshakeOverPlain(h, a, io, &conn, mut rx, mut tx, &c)
    return Client(
        heap: h,
        transport: RedisTransport.Plain(conn),
        rx,
        tx,
        protocol: res.protocol,
        dirty: false,
        db: res.db,
    )
}

// DialConn opens the underlying TCP or Unix-domain socket as a net.Conn.
DialConn(a: &Arena, io: Io, c: &Config): Error!net.Conn {
    if up := c.unix_path {
        if up.Len() > 0 {
            stream := try net.DialUnix(io, up)
            return stream.Conn()
        }
    }
    addr := try FormatDialAddr(a, c.host, c.port)
    stream := try net.Dial(io, addr)
    stream.SetNoDelay(true) else {}
    return stream.Conn()
}

// ConnectInner dials the raw TCP or Unix socket, optionally upgrades to TLS,
// and performs the Redis protocol handshake.
ConnectInner(h: &Heap, a: &Arena, io: Io, c: &Config): Error!Client from h {
    var scratch := try a.Sub()
    defer scratch.Free()
    conn := try DialConn(&scratch, io, c)
    if c.tls {
        tls_conn := UpgradeTls(h, &scratch, io, conn, c) else e {
            conn.Abandon()
            fail e
        }
        return ConnectTlsTransport(h, &scratch, io, tls_conn, c) else e {
            tls_conn.Abandon()
            fail e
        }
    }
    return ConnectTransport(h, &scratch, io, conn, c) else e {
        conn.Abandon()
        fail e
    }
}

// ConnectTlsTransport initializes a Client over an already-handshaken tls.Conn.
// On failure, tls_conn stays unmoved with the caller.
ConnectTlsTransport(
    h: &Heap,
    a: &Arena,
    io: Io,
    tls_conn: tls.Conn,
    c: &Config,
): Error!Client from h, tls_conn {
    alloc := h.Alloc()
    var rx := try RespReader.New(alloc, c.limits)
    onerr rx.Free(alloc)
    var tx := try HeapList[u8].WithCapacity(alloc, DefaultTxCap)
    onerr tx.Free(alloc)
    res := try HandshakeOverTls(h, a, io, &tls_conn, mut rx, mut tx, c)
    return Client(
        heap: h,
        transport: RedisTransport.Tls(conn: tls_conn),
        rx,
        tx,
        protocol: res.protocol,
        dirty: false,
        db: res.db,
    )
}

// UpgradeTls configures std.tls (TLS 1.2+, optional custom CA PEM, optional
// skip-verify) and performs the TLS handshake over conn. On failure conn stays
// unmoved with the caller.
UpgradeTls(
    h: &Heap,
    a: &Arena,
    io: Io,
    conn: net.Conn,
    c: &Config,
): Error!tls.Conn from h, conn {
    var tls_cfg := tls.DefaultConfig
    tls_cfg.min_version = tls.Version.Tls12
    tls_cfg.handshake = c.connect_timeout
    tls_cfg.insecure_skip_verify = c.tls_skip_verify
    sni_opt := OptStrText(c.tls_server_name)
    sni := if sni_opt.Len() > 0 { sni_opt } else { StripBrackets(c.host) }
    ca_pem := OptStrText(c.tls_ca_pem)
    if ca_pem.Len() > 0 {
        certs := try x509.ParsePem(a, ca_pem)
        pool := x509.Pool.New(certs.Done()[..])
        tls_cfg.roots = some(&pool)
        return try tls.Client(h, io, conn, &tls_cfg, sni)
    }
    return try tls.Client(h, io, conn, &tls_cfg, sni)
}

HandshakeSendRaw(
    h: &Heap,
    a: &Arena,
    io: Io,
    tr: TransportRef,
    rx: mut RespReader,
    tx: mut HeapList[u8],
): Error!Value from a {
    tr.WriteAll(io, tx.Items()) else e {
        tx.Clear()
        fail e
    }
    tx.Clear()
    return try ReadNonPushOverRef(h.Alloc(), a, io, tr, rx)
}

ReadNonPushOverRef(
    alloc: &Alloc,
    a: &Arena,
    io: Io,
    tr: TransportRef,
    rx: mut RespReader,
): Error!Value from a {
    for _ in 0..MaxConsecutivePushes {
        first := try rx.PeekByte(alloc, io, tr)
        if first == b'>' {
            var scratch := try a.Sub()
            defer scratch.Free()
            _ = try rx.ReadValue(alloc, &scratch, io, tr)
            continue
        }
        v := try rx.ReadValue(alloc, a, io, tr)
        match v {
            .Push(..) { continue }
            _ { return v }
        }
    }
    fail ProtocolError(detail: "too many consecutive RESP3 push frames")
}

HandshakeOverPlain(
    h: &Heap,
    a: &Arena,
    io: Io,
    conn: &net.Conn,
    rx: mut RespReader,
    tx: mut HeapList[u8],
    c: &Config,
): Error!(protocol: Protocol, db: int) {
    return try RunHandshake(h, a, io, TransportRef.Plain(conn), rx, tx, c)
}

HandshakeOverTls(
    h: &Heap,
    a: &Arena,
    io: Io,
    conn: &tls.Conn,
    rx: mut RespReader,
    tx: mut HeapList[u8],
    c: &Config,
): Error!(protocol: Protocol, db: int) {
    return try RunHandshake(h, a, io, TransportRef.Tls(conn), rx, tx, c)
}

// RunHandshake negotiates RESP3 via HELLO 3 (falling back cleanly to RESP2 +
// AUTH in Auto mode) and selects c.db when non-zero.
RunHandshake(
    h: &Heap,
    a: &Arena,
    io: Io,
    tr: TransportRef,
    rx: mut RespReader,
    tx: mut HeapList[u8],
    c: &Config,
): Error!(protocol: Protocol, db: int) {
    var scratch := try a.Sub()
    defer scratch.Free()
    alloc := h.Alloc()
    var negotiated := Protocol.Resp2

    if c.protocol == Protocol.Auto || c.protocol == Protocol.Resp3 {
        tx.Clear()
        pass := OptStrText(c.password)
        uname := OptStrText(c.username)
        cname := OptStrText(c.client_name)
        has_auth := pass.Len() > 0
        has_name := cname.Len() > 0
        argc := 2 + (if has_auth { 3 } else { 0 }) + (if has_name { 2 } else { 0 })
        try AppendArrayHeader(alloc, tx, argc)
        try AppendBulkStr(alloc, tx, "HELLO")
        try AppendBulkStr(alloc, tx, "3")
        if has_auth {
            user := if uname.Len() > 0 { uname } else { "default" }
            try AppendBulkStr(alloc, tx, "AUTH")
            try AppendBulkStr(alloc, tx, user)
            try AppendBulkStr(alloc, tx, pass)
        }
        if has_name {
            try AppendBulkStr(alloc, tx, "SETNAME")
            try AppendBulkStr(alloc, tx, cname)
        }
        reply := try HandshakeSendRaw(h, &scratch, io, tr, rx, tx)
        match reply {
            .ServerErr(kind, message) {
                if c.protocol == Protocol.Auto && ShouldFallbackToResp2(kind, message) {
                    try RunHandshakeResp2(h, &scratch, io, tr, rx, tx, c)
                    negotiated = Protocol.Resp2
                } else {
                    fail ClassifyServerError(kind, message)
                }
            }
            _ {
                negotiated = Protocol.Resp3
            }
        }
    } else {
        try RunHandshakeResp2(h, &scratch, io, tr, rx, tx, c)
        negotiated = Protocol.Resp2
    }

    var selected_db := 0
    if c.db > 0 {
        tx.Clear()
        try AppendArrayHeader(alloc, tx, 2)
        try AppendBulkStr(alloc, tx, "SELECT")
        try AppendBulkI64(alloc, tx, i64(c.db))
        reply := try HandshakeSendRaw(h, &scratch, io, tr, rx, tx)
        try reply.Check()
        if !reply.IsOk() {
            fail UnexpectedReply(want: "OK", got: KindNameOf(reply.KindTag()))
        }
        selected_db = c.db
    }
    return (protocol: negotiated, db: selected_db)
}

// RunHandshakeResp2 authenticates via AUTH and sets client_name via CLIENT SETNAME.
RunHandshakeResp2(
    h: &Heap,
    a: &Arena,
    io: Io,
    tr: TransportRef,
    rx: mut RespReader,
    tx: mut HeapList[u8],
    c: &Config,
): Error!void {
    alloc := h.Alloc()
    pass := OptStrText(c.password)
    uname := OptStrText(c.username)
    cname := OptStrText(c.client_name)
    if pass.Len() > 0 {
        tx.Clear()
        if uname.Len() > 0 {
            args: [3]str = ["AUTH", uname, pass]
            try EncodeStrCommand(alloc, tx, &args)
        } else {
            args: [2]str = ["AUTH", pass]
            try EncodeStrCommand(alloc, tx, &args)
        }
        reply := try HandshakeSendRaw(h, a, io, tr, rx, tx)
        try reply.Check()
    }
    if cname.Len() > 0 {
        tx.Clear()
        args: [3]str = ["CLIENT", "SETNAME", cname]
        try EncodeStrCommand(alloc, tx, &args)
        reply := try HandshakeSendRaw(h, a, io, tr, rx, tx)
        try reply.Check()
    }
}

/// Returns the effective wire protocol negotiated for this connection
/// (Protocol.Resp2 or Protocol.Resp3). O(1).
export Client.Protocol(&self): Protocol {
    return self.protocol
}

/// Reports whether this connection was tainted by a mid-flight I/O error,
/// cancellation, or protocol violation and must be closed or discarded. O(1).
export Client.IsDirty(&self): bool {
    return self.dirty
}

/// Returns the logical database currently selected on this connection. O(1).
export Client.Db(&self): int {
    return self.db
}

// ReadNonPushReply reads the next reply frame, transparently skipping any
// interleaved RESP3 '>' push frames without allocating them in a.
Client.ReadNonPushReply(mut self, a: &Arena, io: Io): Error!Value from a {
    return try ReadNonPushOverRef(self.heap.Alloc(), a, io, self.transport.Ref(), mut self.rx)
}

// ShrinkIdleBuffers releases oversized (> 256 KiB) idle wire buffers back to
// their default capacities (DefaultTxCap / DefaultRxCap).
Client.ShrinkIdleBuffers(mut self) {
    alloc := self.heap.Alloc()
    if self.tx.Len() == 0 && self.tx.Cap() > MaxIdleBufCap {
        self.tx.ShrinkToFit(alloc)
        self.tx.Reserve(alloc, DefaultTxCap) else {}
    }
    self.rx.ShrinkIfIdle(alloc)
}

// SendAndReadRaw flushes self.tx, reads one non-push reply into a, and manages
// taint tracking. Preserves Value.ServerErr without failing so callers like
// HELLO fallback or pipelines can inspect server error frames directly.
Client.SendAndReadRaw(mut self, a: &Arena, io: Io): Error!Value from a {
    if self.dirty {
        self.tx.Clear()
        fail DirtyConn
    }
    self.dirty = true
    self.transport.WriteAll(io, self.tx.Items()) else e {
        self.tx.Clear()
        fail e
    }
    self.tx.Clear()
    val := try self.ReadNonPushReply(a, io)
    self.dirty = false
    self.ShrinkIdleBuffers()
    return val
}

// SendAndRead flushes self.tx, reads one non-push reply into a, and fails with
// the classified redis.Error if the server returned an error frame.
Client.SendAndRead(mut self, a: &Arena, io: Io): Error!Value from a {
    val := try self.SendAndReadRaw(a, io)
    try val.Check()
    return val
}

// SendAndExpectOk flushes self.tx, reads the reply into a scratch arena, and
// verifies it is +OK.
Client.SendAndExpectOk(mut self, io: Io): Error!void {
    var scratch := try Arena.New(self.heap)
    defer scratch.Free()
    val := try self.SendAndRead(&scratch, io)
    if !val.IsOk() {
        fail UnexpectedReply(want: "OK", got: KindNameOf(val.KindTag()))
    }
}

// SendAndExpectInt flushes self.tx and decodes an integer reply.
Client.SendAndExpectInt(mut self, io: Io): Error!i64 {
    var scratch := try Arena.New(self.heap)
    defer scratch.Free()
    val := try self.SendAndRead(&scratch, io)
    return try val.AsInt()
}

// SendAndExpectBool flushes self.tx and decodes a boolean (RESP3 bool or 0/1 int) reply.
Client.SendAndExpectBool(mut self, io: Io): Error!bool {
    var scratch := try Arena.New(self.heap)
    defer scratch.Free()
    val := try self.SendAndRead(&scratch, io)
    return try val.AsBool()
}

// SendAndExpectF64 flushes self.tx and decodes a float/double reply.
Client.SendAndExpectF64(mut self, io: Io): Error!f64 {
    var scratch := try Arena.New(self.heap)
    defer scratch.Free()
    val := try self.SendAndRead(&scratch, io)
    return try val.AsF64()
}

/// Executes an arbitrary Redis command with typed, binary-safe Arg parameters
/// and returns the decoded RESP Value in a. Fails with a classified redis.Error
/// if Redis replies with an error frame.
export Client.Do(mut self, a: &Arena, io: Io, args: []Arg): Error!Value from a {
    if args.Len() == 0 {
        fail ProtocolError(detail: "empty Redis command")
    }
    if self.dirty {
        fail DirtyConn
    }
    self.tx.Clear()
    try EncodeCommand(self.heap.Alloc(), mut self.tx, args)
    return try self.SendAndRead(a, io)
}

/// Executes an arbitrary Redis command with string arguments and returns the
/// decoded RESP Value in a.
export Client.DoStr(mut self, a: &Arena, io: Io, args: []str): Error!Value from a {
    if args.Len() == 0 {
        fail ProtocolError(detail: "empty Redis command")
    }
    if self.dirty {
        fail DirtyConn
    }
    self.tx.Clear()
    try EncodeStrCommand(self.heap.Alloc(), mut self.tx, args)
    return try self.SendAndRead(a, io)
}

/// Executes an arbitrary Redis command and returns the raw RESP Value including
/// Value.ServerErr without converting server errors into a failed Error.
export Client.DoRaw(mut self, a: &Arena, io: Io, args: []Arg): Error!Value from a {
    if args.Len() == 0 {
        fail ProtocolError(detail: "empty Redis command")
    }
    if self.dirty {
        fail DirtyConn
    }
    self.tx.Clear()
    try EncodeCommand(self.heap.Alloc(), mut self.tx, args)
    return try self.SendAndReadRaw(a, io)
}

/// Gracefully closes the underlying TCP/Unix/TLS transport (bounded by 2s on a
/// shielded scope so close_notify never hangs on a dead peer) and releases all
/// heap buffers. Infallible so `defer client.Close(io)` works cleanly.
export Client.Close(self, io: Io) {
    Client(heap, transport, rx, tx, ..) := self
    alloc := heap.Alloc()
    q := io.NoCancel()
    scope cs := q.Scope() {
        cs.CancelAfter(time.Seconds(2))
        transport.Close(q)
    }
    rx.Free(alloc)
    tx.Free(alloc)
}

/// Immediately drops the underlying transport without waiting for TLS close
/// handshake and releases all heap buffers. Never blocks or fails.
export Client.Abandon(self) {
    Client(heap, transport, rx, tx, ..) := self
    alloc := heap.Alloc()
    transport.Abandon()
    rx.Free(alloc)
    tx.Free(alloc)
}
