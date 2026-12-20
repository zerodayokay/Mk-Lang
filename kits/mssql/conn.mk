// Why: applications need a clean, linear SQL Server connection handle supporting
// TCP, TLS 7.4/8.0, Windows Named Pipes, Windows SSPI, SQL Auth, parameterized
// sp_executesql RPC queries, multi-result sets, stored procedures, ATTENTION
// cancellation, and zero-round-trip pool RESETCONNECTION reuse.
//
// What: Conn (linear view struct), Connect, ConnectUrl, ConnectTransport, Ping,
// ExecBatch, Exec, Query, QueryMulti, QueryOne, QueryOpt, CallProc, metadata
// getters, Close, and Abandon.
//
// How: pure zero-unsafe Mk over net.Conn / plat.DialPipe and PerformHandshake;
// keeps session metadata inline so Conn borrows only &Heap, and handles scope
// cancellation via TDS ATTENTION (0x06) + DONE_ATTN drain.

import plat
import std.net
import std.time

/// An active SQL Server TDS 7.4 / 8.0 session. Linear: end with Close or Abandon.
export linear view struct Conn {
    net: net.Conn
    packet_size: int
    tx_desc: u64
    in_tx: bool
    reset_pending: bool
    closed: bool
    broken: bool
    limits: Limits
    collation: [5]u8
    tds_version: u32
    server_version: [4]u8
    db_buf: [128]u8
    db_len: u8
    srv_buf: [64]u8
    srv_len: u8
    created_at: time.Instant
    last_used_at: time.Instant
}

// Formats host:port (wrapping bare IPv6 literals in brackets).
FormatTcpAddr(a: &Arena, host: str, port: u16): OutOfMemory!str from a {
    h := if host.Len() > 0 { host } else { "localhost" }
    p := if port == 0 { u16(1433) } else { port }
    if h.Has(":") && !(h.Byte(0) == b'[') {
        return try a.Fmt("[{h}]:{p}", (h, p))
    }
    return try a.Fmt("{h}:{p}", (h, p))
}

// Dials either TCP or Windows Named Pipe according to cfg.
DialRaw(h: &Heap, a: &Arena, io: Io, cfg: &Config): Error!DialedTransport from h {
    if EffectiveTransport(cfg) == TransportKind.WinPipe {
        c := try plat.DialPipe(h, io, cfg.pipe_name)
        return DialedTransport.Generic(c)
    }
    addr := try FormatTcpAddr(a, cfg.host, cfg.port)
    s := try net.Dial(io, addr)
    s.SetNoDelay(true) else {}
    return DialedTransport.Tcp(s)
}

// Builds a Conn from a completed HandshakeResult.
ConnFromHandshake(res: HandshakeResult, limits: Limits, now: time.Instant): Conn from res {
    HandshakeResult(
        conn,
        packet_size,
        db_buf,
        db_len,
        srv_buf,
        srv_len,
        server_version,
        collation,
        tds_version,
        ..
    ) := res
    return Conn(
        net: conn,
        packet_size,
        tx_desc: 0,
        in_tx: false,
        reset_pending: false,
        closed: false,
        broken: false,
        limits: EffectiveLimits(limits),
        collation,
        tds_version,
        server_version,
        db_buf,
        db_len,
        srv_buf,
        srv_len,
        created_at: now,
        last_used_at: now,
    )
}

ConnectOnce(h: &Heap, a: &Arena, io: Io, cfg: &Config): Error!HandshakeResult from h {
    raw := try DialRaw(h, a, io, cfg)
    out := PerformHandshake(h, a, io, raw, cfg)
    return match out {
        .Ok(res) { res }
        .Err(err) { fail err }
    }
}

/// Dials SQL Server according to cfg, performs PRELOGIN, TLS (if enabled), and
/// LOGIN7/SSPI authentication (following one ENVCHANGE routing redirect if
/// returned), and returns a live Conn borrowing only h.
export Connect(h: &Heap, a: &Arena, io: Io, cfg: &Config): Error!Conn from h {
    var sc := try a.Sub()
    defer sc.Free()

    connect_timeout := EffectiveConnectTimeout(cfg.connect_timeout)
    scope s := io.Scope() {
        s.CancelAfter(connect_timeout)
        res := ConnectOnce(h, &sc, io, cfg) else e {
            is_cancel := match e {
                Canceled { true }
                _ { false }
            }
            if is_cancel && s.Expired() {
                fail time.TimedOut
            }
            fail e
        }
        if res.routed {
            if !res.encrypted {
                HandshakeResult(conn, ..) := res
                conn.Close(io) else {
                    conn.Abandon()
                }
                fail Protocol(detail: "ENVCHANGE routing redirect disallowed over unencrypted connection")
            }
            if EffectiveTransport(cfg) == TransportKind.Tcp {
                HandshakeResult(conn, routed_buf, routed_len, routed_port, ..) := res
                conn.Close(io) else {
                    conn.Abandon()
                }
                rhost := str.From(routed_buf[0..int(routed_len)]) else {
                    fail Protocol(detail: "invalid UTF-8 in ENVCHANGE routing hostname")
                }
                if rhost.Len() == 0 {
                    fail Protocol(detail: "empty ENVCHANGE routing hostname")
                }
                var rcfg := *cfg
                rcfg.host = rhost
                rcfg.port = routed_port
                res2 := ConnectOnce(h, &sc, io, &rcfg) else e {
                    is_cancel := match e {
                        Canceled { true }
                        _ { false }
                    }
                    if is_cancel && s.Expired() {
                        fail time.TimedOut
                    }
                    fail e
                }
                if res2.routed {
                    HandshakeResult(conn: c2, ..) := res2
                    c2.Close(io) else {
                        c2.Abandon()
                    }
                    fail Protocol(detail: "server returned chained ENVCHANGE routing redirect")
                }
                return ConnFromHandshake(res2, cfg.limits, time.Now(io))
            }
        }
        return ConnFromHandshake(res, cfg.limits, time.Now(io))
    }
}

/// Parses a `sqlserver://` or `mssql://` URL and connects to SQL Server.
export ConnectUrl(h: &Heap, a: &Arena, io: Io, url_str: str): Error!Conn from h {
    var sc := try a.Sub()
    defer sc.Free()
    cfg := try ParseUrl(&sc, url_str)
    return try Connect(h, a, io, &cfg)
}

/// Performs TDS PRELOGIN and LOGIN7 over an already-connected plaintext net.Conn
/// (ideal for deterministic std.sim or custom byte-stream transports).
/// Obeys E0411: on failure, conn stays untouched with the caller.
export ConnectTransport(
    h: &Heap,
    a: &Arena,
    io: Io,
    conn: net.Conn,
    cfg: &Config,
): Error!Conn from h, conn {
    _ = h
    var sc := try a.Sub()
    defer sc.Free()
    meta := try PlainHandshakeOnRef(&sc, &conn, io, cfg)
    var db_buf: [128]u8 = [0; 128]
    db_len := CopyUtf8Trunc(mut db_buf, meta.database)
    var srv_buf: [64]u8 = [0; 64]
    srv_len := CopyUtf8Trunc(mut srv_buf, meta.server_name)
    now := time.Now(io)
    return Conn(
        net: conn,
        packet_size: meta.packet_size,
        tx_desc: 0,
        in_tx: false,
        reset_pending: false,
        closed: false,
        broken: false,
        limits: EffectiveLimits(cfg.limits),
        collation: meta.collation,
        tds_version: meta.tds_version,
        server_version: meta.server_version,
        db_buf,
        db_len: Trunc[u8](db_len),
        srv_buf,
        srv_len: Trunc[u8](srv_len),
        created_at: now,
        last_used_at: now,
    )
}

// Apply the fields that survive this particular token buffer.
Conn.ApplySession(mut self, st: &SessionState) {
    self.packet_size = st.packet_size
    self.tx_desc = st.tx_desc
    self.collation = st.collation
    if st.database_changed {
        n := CopyUtf8Trunc(mut self.db_buf, st.new_database)
        self.db_len = Trunc[u8](n)
    }
}

// Sends ATTENTION (0x06) on a cancelled in-flight request and drains until the
// server acknowledges with DONE_ATTN (keeping the session synchronized if possible).
Conn.SendAttentionAndDrain(mut self, a: &Arena, io: Io, budget: int): bool {
    var lim := self.limits
    if budget < lim.max_message_bytes {
        lim.max_message_bytes = budget
    }
    var sc := a.Sub() else {
        self.broken = true
        return false
    }
    defer sc.Free()
    nc := io.NoCancel()
    scope s := nc.Scope() {
        s.CancelAfter(time.Seconds(2))
        WriteTdsMessage(&sc, &self.net, nc, PktAttention, 0, self.packet_size, b"") else {
            self.broken = true
            return false
        }
        var st := SessionState(
            packet_size: self.packet_size,
            tx_desc: self.tx_desc,
            collation: self.collation,
            database_changed: false,
            new_database: "",
            routed: false,
            routed_host: "",
            routed_port: 0,
        )
        for _ in 0..16 {
            msg := ReadTdsMessage(&sc, &self.net, nc, lim) else {
                self.broken = true
                return false
            }
            if msg.pkt_type != PktTabularResult {
                self.broken = true
                return false
            }
            dec := DecodeTokenStream(&sc, msg.data, lim, mut st) else {
                self.broken = true
                return false
            }
            self.ApplySession(&st)
            if dec.saw_done_attn {
                if !dec.saw_final_done {
                    self.broken = true
                    return false
                }
                return true
            }
        }
    }
    self.broken = true
    return false
}

// Keep a pending pool reset until the request reaches the transport.
Conn.SendRequest(mut self, a: &Arena, io: Io, kind: u8, payload: []u8): Error!void {
    extra: u8 = if self.reset_pending { StatusResetConnection } else { 0 }
    try io.Sleep(time.Nanos(0))
    var started := false
    WriteTracked(a, &self.net, io, kind, extra, self.packet_size, payload, mut started) else e {
        self.broken = started
        fail e
    }
    self.reset_pending = false
}

// Executes one TDS request/response round-trip, updating session state and
// handling scope cancellation via ATTENTION (0x06).
Conn.RoundTrip(
    mut self,
    a: &Arena,
    io: Io,
    pkt_type: u8,
    payload: []u8,
): Error!DecodedResponse from a {
    if self.closed || self.broken {
        fail Closed
    }
    try self.SendRequest(a, io, pkt_type, payload)

    var partial_read := false
    msg := ReadTdsMessageTracked(a, &self.net, io, self.limits, mut partial_read) else e {
        is_cancel := match e {
            Canceled { true }
            _ { false }
        }
        if is_cancel && !partial_read {
            if self.SendAttentionAndDrain(a, io, self.limits.max_message_bytes) {
                fail CanceledByAttn
            }
            self.broken = true
            fail Canceled
        }
        self.broken = true
        fail e
    }
    if msg.pkt_type != PktTabularResult {
        self.broken = true
        fail Protocol(detail: "expected TABULAR_RESULT from SQL Server")
    }

    var st := SessionState(
        packet_size: self.packet_size,
        tx_desc: self.tx_desc,
        collation: self.collation,
        database_changed: false,
        new_database: "",
        routed: false,
        routed_host: "",
        routed_port: 0,
    )
    dec := DecodeTokenStream(a, msg.data, self.limits, mut st) else e {
        self.broken = true
        fail e
    }
    self.ApplySession(&st)
    self.last_used_at = time.Now(io)

    if !dec.saw_final_done {
        self.broken = true
        if err := dec.first_error {
            fail err
        }
        fail Protocol(detail: "TDS response missing final DONE/DONEPROC token")
    }
    if err := dec.first_error {
        fail err
    }
    if dec.saw_done_attn {
        fail CanceledByAttn
    }
    if dec.saw_done_error {
        self.broken = true
        fail Protocol(detail: "SQL Server reported failure without an error token")
    }
    return dec
}

/// Verifies the connection is alive by executing a lightweight `SELECT 1`.
export Conn.Ping(mut self, a: &Arena, io: Io): Error!void {
    var sc := try a.Sub()
    defer sc.Free()
    batch := try EncodeSqlBatch(&sc, self.tx_desc, "SELECT 1", self.limits)
    _ = try self.RoundTrip(&sc, io, PktSqlBatch, batch)
}

/// Executes a raw T-SQL batch via TDS SQL_BATCH (0x01) with ALL_HEADERS.
export Conn.ExecBatch(mut self, a: &Arena, io: Io, sql: str): Error!ExecResult from a {
    var sc := try a.Sub()
    defer sc.Free()
    batch := try EncodeSqlBatch(&sc, self.tx_desc, sql, self.limits)
    dec := try self.RoundTrip(a, io, PktSqlBatch, batch)
    return ExecResult(rows_affected: dec.rows_affected, info: dec.info)
}

/// Executes a SQL statement with optional typed parameters (`@p1 .. @pN`).
/// Uses SQL_BATCH when params is empty, or parameterized sp_executesql RPC
/// (ProcID=10) when params is non-empty for complete SQL-injection safety.
export Conn.Exec(mut self, a: &Arena, io: Io, sql: str, params: []Param): Error!ExecResult from a {
    if params.Len() == 0 {
        return try self.ExecBatch(a, io, sql)
    }
    var sc := try a.Sub()
    defer sc.Free()
    rpc := try EncodeSpExecuteSql(&sc, self.tx_desc, sql, params, self.limits)
    dec := try self.RoundTrip(a, io, PktRpcRequest, rpc)
    return ExecResult(rows_affected: dec.rows_affected, info: dec.info)
}

/// Queries SQL Server and returns a Rows cursor supporting one or more result sets.
export Conn.Query(mut self, a: &Arena, io: Io, sql: str, params: []Param): Error!Rows from a {
    var sc := try a.Sub()
    defer sc.Free()
    dec := if params.Len() == 0 {
        batch := try EncodeSqlBatch(&sc, self.tx_desc, sql, self.limits)
        try self.RoundTrip(a, io, PktSqlBatch, batch)
    } else {
        rpc := try EncodeSpExecuteSql(&sc, self.tx_desc, sql, params, self.limits)
        try self.RoundTrip(a, io, PktRpcRequest, rpc)
    }
    return Rows(
        results: dec.results,
        set_idx: 0,
        row_idx: 0,
        total_affected: dec.rows_affected,
        info: dec.info,
    )
}

/// Queries SQL Server and returns all result sets directly as []ResultSet.
export Conn.QueryMulti(
    mut self,
    a: &Arena,
    io: Io,
    sql: str,
    params: []Param,
): Error![]ResultSet from a {
    rows := try self.Query(a, io, sql, params)
    return rows.results
}

/// Queries SQL Server expecting exactly one row; fails NoRows on 0 rows or
/// TooManyRows on > 1 row.
export Conn.QueryOne(mut self, a: &Arena, io: Io, sql: str, params: []Param): Error!Row from a {
    rows := try self.Query(a, io, sql, params)
    all := rows.All()
    if all.Len() == 0 {
        fail NoRows
    }
    if all.Len() > 1 {
        fail TooManyRows
    }
    return all[0]
}

/// Queries SQL Server expecting at most one row; returns none on 0 rows,
/// some(row) on 1 row, or fails TooManyRows on > 1 row.
export Conn.QueryOpt(mut self, a: &Arena, io: Io, sql: str, params: []Param): Error!?Row from a {
    rows := try self.Query(a, io, sql, params)
    all := rows.All()
    if all.Len() == 0 {
        return none
    }
    if all.Len() > 1 {
        fail TooManyRows
    }
    return some(all[0])
}

/// Invokes a named stored procedure via TDS RPC_REQUEST (0x03), capturing
/// RETURNSTATUS, RETURNVALUE output parameters, and any result sets.
export Conn.CallProc(
    mut self,
    a: &Arena,
    io: Io,
    proc_name: str,
    params: []NamedParam,
): Error!ProcResult from a {
    var sc := try a.Sub()
    defer sc.Free()
    rpc := try EncodeCallProc(&sc, self.tx_desc, proc_name, params, self.limits)
    dec := try self.RoundTrip(a, io, PktRpcRequest, rpc)
    rows := Rows(
        results: dec.results,
        set_idx: 0,
        row_idx: 0,
        total_affected: dec.rows_affected,
        info: dec.info,
    )
    return ProcResult(
        return_status: dec.return_status,
        output_params: dec.return_params,
        rows,
        rows_affected: dec.rows_affected,
        info: dec.info,
    )
}

/// Returns the current database name reported by LOGIN7 / ENVCHANGE.
export Conn.Database(&self): str from self {
    return str.From(self.db_buf[0..int(self.db_len)]) else { "" }
}

/// Returns the SQL Server program name reported by LOGINACK.
export Conn.ServerName(&self): str from self {
    return str.From(self.srv_buf[0..int(self.srv_len)]) else { "" }
}

/// Returns the active negotiated TDS packet size in bytes.
export Conn.PacketSize(&self): int {
    return self.packet_size
}

/// Reports whether a transaction is currently active on this connection.
export Conn.InTransaction(&self): bool {
    return self.in_tx || self.tx_desc != 0
}

/// Reports whether the connection is open and its TDS stream is synchronized.
export Conn.IsHealthy(&self): bool {
    return !self.closed && !self.broken
}

/// Reports whether the connection's TDS stream is broken/desynchronized and
/// must be discarded rather than reused.
export Conn.IsBroken(&self): bool {
    return self.broken
}

/// Gracefully closes the underlying transport (sending TLS close_notify if TLS),
/// always releasing the connection cleanly.
export Conn.Close(self, io: Io) {
    Conn(net: n, ..) := self
    n.Close(io) else {
        n.Abandon()
    }
}

/// Immediately releases the underlying transport without waiting for peer I/O.
export Conn.Abandon(self) {
    Conn(net: n, ..) := self
    n.Abandon()
}
