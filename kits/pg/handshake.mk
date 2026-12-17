// Why: PostgreSQL connection setup involves TCP/Unix dialing with connect
// timeouts, SSLRequest TLS upgrades across 5 SslModes, and StartupMessage
// authentication (Trust, Cleartext, MD5, SCRAM-SHA-256).
//
// What: DialTarget, SendSslRequest, BuildTlsConfig, Conn.{Connect, ConnectUrl,
// ConnectTransport, ConnectTls}, and the startup/authentication handshake loop.
//
// How: Connect dials locally and upgrades to std.tls.Client when requested;
// ConnectTransport and ConnectTls run the handshake through a shared borrow of
// the caller's transport and move it only on the final infallible return (E0411).

import std.net
import std.time
import std.tls
import std.x509

// DialTarget dials TCP or Unix domain socket for (host, port) within timeout.
DialTarget(a: &Arena, io: Io, host: str, port: u16, timeout: time.Duration): Error!net.Conn {
    var scratch := try a.Sub()
    defer scratch.Free()
    var addr: str = ""
    is_unix := host.StartsWith("/")
    if is_unix {
        if host.Has(".s.PGSQL.") {
            addr = host
        } else {
            addr = try scratch.Fmt("{h}/.s.PGSQL.{p}", (h: host, p: port))
        }
    } else if host.Has(":") && !host.StartsWith("[") {
        addr = try scratch.Fmt("[{h}]:{p}", (h: host, p: port))
    } else {
        addr = try scratch.Fmt("{h}:{p}", (h: host, p: port))
    }
    scope s := io.Scope() {
        s.CancelAfter(timeout)
        if is_unix {
            st := net.DialUnix(io, addr) else e {
                if IsCanceledNet(&e) && s.Expired() {
                    fail time.TimedOut
                }
                fail e
            }
            return st.Conn()
        }
        st := net.Dial(io, addr) else e {
            if IsCanceledNet(&e) && s.Expired() {
                fail time.TimedOut
            }
            fail e
        }
        st.SetNoDelay(true) else {}
        return st.Conn()
    }
}

IsCanceledNet(e: &net.Error): bool {
    return match e {
        Canceled { true }
        _ { false }
    }
}

// SendSslRequest sends PostgreSQL's 8-byte SSLRequest and reads the reply ('S' or 'N').
SendSslRequest(io: Io, conn: &net.Conn): Error!u8 {
    var req: [8]u8 = [0; 8]
    PutBe32(mut req[..], 0, 8)
    PutBe32(mut req[..], 4, PgSslRequestCode)
    try conn.WriteAll(io, &req)
    var resp: [1]u8 = [0; 1]
    n := try conn.Read(io, mut resp[..])
    if n == 0 {
        fail Closed
    }
    return resp[0]
}

// BuildTlsConfig constructs a std.tls.Config for ssl_mode and optional ca_pem.
BuildTlsConfig(
    a: &Arena into pool_slot,
    ssl_mode: SslMode,
    ca_pem: ?str,
    timeout: time.Duration,
    pool_slot: mut ?x509.Pool,
): Error!tls.Config from a, pool_slot {
    var tc := tls.DefaultConfig
    tc.min_version = tls.Version.Tls12
    tc.handshake = timeout
    if pem := ca_pem {
        certs := try x509.ParsePem(a, pem)
        *pool_slot = some(x509.Pool.New(certs.Done()[..]))
    }
    match &*pool_slot {
        some(p) { tc.roots = some(p) }
        none {}
    }
    match ssl_mode {
        .Prefer { tc.insecure_skip_verify = true }
        .Require { tc.insecure_skip_verify = true }
        .VerifyCa { tc.insecure_skip_hostname = true }
        .VerifyFull {}
        .Disable {}
    }
    return tc
}

/// Dials PostgreSQL using cfg, negotiates TLS per ssl_mode, and authenticates.
export Conn.Connect(h: &Heap, a: &Arena, io: Io, cfg: &Config): Error!Conn from h {
    host := EffectiveHost(cfg.host)
    if host.Len() > 255 || HasNulByte(host) {
        fail Protocol(detail: "invalid host (exceeds 255 bytes or contains NUL)")
    }
    port := EffectivePort(cfg.port)
    timeout := EffectiveTimeout(cfg.connect_timeout)
    is_unix := host.StartsWith("/")

    var raw_conn := try DialTarget(a, io, host, port, timeout)

    want_ssl := match cfg.ssl_mode {
        .Disable { false }
        .Prefer { !is_unix }
        _ { true }
    }
    tr := if want_ssl {
        reply := SendSslRequest(io, &raw_conn) else e {
            raw_conn.Abandon()
            fail e
        }
        if reply == b'S' {
            var scratch := Arena.New(h) else {
                raw_conn.Abandon()
                fail OutOfMemory
            }
            defer scratch.Free()
            var pool_slot: ?x509.Pool = none
            tcfg := BuildTlsConfig(
                &scratch,
                cfg.ssl_mode,
                cfg.ca_pem,
                timeout,
                mut pool_slot,
            ) else e {
                raw_conn.Abandon()
                fail e
            }
            tconn := tls.Client(h, io, raw_conn, &tcfg, host) else e {
                raw_conn.Abandon()
                fail e
            }
            PgTransport.Tls(c: tconn)
        } else if reply == b'N' {
            if cfg.ssl_mode == SslMode.Prefer {
                PgTransport.Plain(c: raw_conn)
            } else {
                raw_conn.Abandon()
                fail SslRequired
            }
        } else {
            raw_conn.Abandon()
            fail Protocol(detail: "unexpected SSLRequest response byte")
        }
    } else {
        PgTransport.Plain(c: raw_conn)
    }

    var pg_conn := BuildConnShell(h, tr, host, port, cfg) else e {
        tr.Abandon()
        fail e
    }
    onerr pg_conn.Abandon()
    try pg_conn.RunStartupHandshake(a, io, cfg)
    return pg_conn
}

/// Parses url_str (`postgres://` or `postgresql://`) and connects to PostgreSQL.
export Conn.ConnectUrl(h: &Heap, a: &Arena, io: Io, url_str: str): Error!Conn from h {
    var scratch := try a.Sub()
    defer scratch.Free()
    cfg := try ParseUrl(&scratch, url_str)
    return try Conn.Connect(h, &scratch, io, &cfg)
}

/// Runs the PostgreSQL v3.0 startup and authentication handshake over an existing net.Conn.
/// On error, conn is left unconsumed for the caller to Close or Abandon.
export Conn.ConnectTransport(
    h: &Heap,
    a: &Arena,
    io: Io,
    conn: net.Conn,
    cfg: &Config,
): Error!Conn from h, conn {
    if cfg.ssl_mode != SslMode.Disable {
        reply := try SendSslRequest(io, &conn)
        if reply == b'N' {
            if cfg.ssl_mode != SslMode.Prefer {
                fail SslRequired
            }
        } else if reply == b'S' {
            fail AuthFailed(reason: "TLS upgrade requires Connect or ConnectTls")
        } else {
            fail Protocol(detail: "unexpected SSLRequest response byte")
        }
    }
    host := EffectiveHost(cfg.host)
    if host.Len() > 255 || HasNulByte(host) {
        fail Protocol(detail: "invalid host (exceeds 255 bytes or contains NUL)")
    }
    port := EffectivePort(cfg.port)
    limits := ResolveLimits(cfg.limits)
    alloc := h.Alloc()

    var wire := try Wire.New(alloc, limits.max_message_bytes)
    onerr wire.Free(alloc)
    var host_txt := HeapText.New(alloc)
    onerr host_txt.Free(alloc)
    try host_txt.Push(alloc, host)
    var stmt_cache := StmtCache.New(alloc, limits.max_prepared)
    onerr stmt_cache.Free(alloc)
    var notifs := HeapList[OwnedNotification].New(alloc)
    onerr FreeNotifList(notifs, alloc)
    var server_params := HeapList[OwnedServerParam].New(alloc)
    onerr FreeParamList(server_params, alloc)
    var pipe_ops := HeapList[PipeOp].New(alloc)
    onerr pipe_ops.Free(alloc)
    var pipe_evicted := HeapList[CachedStmt].New(alloc)
    onerr FreeCachedStmtList(pipe_evicted, alloc)

    var pid: i32 = 0
    var secret: i32 = 0
    var tx_status: u8 = b'I'
    try RunStartupBorrowed(
        a,
        alloc,
        io,
        some(&conn),
        none,
        mut wire,
        mut notifs,
        mut server_params,
        cfg,
        limits,
        mut pid,
        mut secret,
        mut tx_status,
    )
    return Conn(
        heap: h,
        transport: PgTransport.Plain(c: conn),
        wire,
        stmt_cache,
        host: host_txt,
        port,
        notifs,
        server_params,
        pipe_ops,
        pipe_evicted,
        backend_pid: pid,
        secret_key: secret,
        tx_status,
        tainted: false,
        limits,
        connect_timeout: EffectiveTimeout(cfg.connect_timeout),
        next_explicit_stmt: 1,
    )
}

/// Runs the PostgreSQL v3.0 startup and authentication handshake over an existing tls.Conn.
export Conn.ConnectTls(
    h: &Heap,
    a: &Arena,
    io: Io,
    conn: tls.Conn,
    cfg: &Config,
): Error!Conn from h, conn {
    host := EffectiveHost(cfg.host)
    if host.Len() > 255 || HasNulByte(host) {
        fail Protocol(detail: "invalid host (exceeds 255 bytes or contains NUL)")
    }
    port := EffectivePort(cfg.port)
    limits := ResolveLimits(cfg.limits)
    alloc := h.Alloc()

    var wire := try Wire.New(alloc, limits.max_message_bytes)
    onerr wire.Free(alloc)
    var host_txt := HeapText.New(alloc)
    onerr host_txt.Free(alloc)
    try host_txt.Push(alloc, host)
    var stmt_cache := StmtCache.New(alloc, limits.max_prepared)
    onerr stmt_cache.Free(alloc)
    var notifs := HeapList[OwnedNotification].New(alloc)
    onerr FreeNotifList(notifs, alloc)
    var server_params := HeapList[OwnedServerParam].New(alloc)
    onerr FreeParamList(server_params, alloc)
    var pipe_ops := HeapList[PipeOp].New(alloc)
    onerr pipe_ops.Free(alloc)
    var pipe_evicted := HeapList[CachedStmt].New(alloc)
    onerr FreeCachedStmtList(pipe_evicted, alloc)

    var pid: i32 = 0
    var secret: i32 = 0
    var tx_status: u8 = b'I'
    try RunStartupBorrowed(
        a,
        alloc,
        io,
        none,
        some(&conn),
        mut wire,
        mut notifs,
        mut server_params,
        cfg,
        limits,
        mut pid,
        mut secret,
        mut tx_status,
    )
    return Conn(
        heap: h,
        transport: PgTransport.Tls(c: conn),
        wire,
        stmt_cache,
        host: host_txt,
        port,
        notifs,
        server_params,
        pipe_ops,
        pipe_evicted,
        backend_pid: pid,
        secret_key: secret,
        tx_status,
        tainted: false,
        limits,
        connect_timeout: EffectiveTimeout(cfg.connect_timeout),
        next_explicit_stmt: 1,
    )
}

BuildConnShell(
    h: &Heap,
    tr: PgTransport,
    host: str,
    port: u16,
    cfg: &Config,
): OutOfMemory!Conn from h, tr {
    alloc := h.Alloc()
    limits := ResolveLimits(cfg.limits)
    var wire := try Wire.New(alloc, limits.max_message_bytes)
    onerr wire.Free(alloc)
    var host_txt := HeapText.New(alloc)
    onerr host_txt.Free(alloc)
    try host_txt.Push(alloc, host)
    return Conn(
        heap: h,
        transport: tr,
        wire,
        stmt_cache: StmtCache.New(alloc, limits.max_prepared),
        host: host_txt,
        port,
        notifs: HeapList[OwnedNotification].New(alloc),
        server_params: HeapList[OwnedServerParam].New(alloc),
        pipe_ops: HeapList[PipeOp].New(alloc),
        pipe_evicted: HeapList[CachedStmt].New(alloc),
        backend_pid: 0,
        secret_key: 0,
        tx_status: b'I',
        tainted: false,
        limits,
        connect_timeout: EffectiveTimeout(cfg.connect_timeout),
        next_explicit_stmt: 1,
    )
}

// AuthState enforces strict startup authentication transitions and SCRAM mutual auth.
struct AuthState {
    auth_ok: bool
    scram_started: bool
    scram_verified: bool
}

WipeScramOpt(scram_opt: mut ?ScramState) {
    match mut *scram_opt {
        some(st) { st.Wipe() }
        none {}
    }
}

// Conn.RunStartupHandshake drives StartupMessage and authentication over self.transport.
Conn.RunStartupHandshake(mut self, a: &Arena, io: Io, cfg: &Config): Error!void {
    alloc := self.heap.Alloc()
    db := EffectiveDatabase(cfg.database, cfg.user)
    self.wire.ClearTx()
    try self.wire.WriteStartup(alloc, cfg.user, db, cfg.app_name)
    try self.wire.Flush(io, &self.transport)

    var scratch := try a.Sub()
    defer scratch.Free()
    var scram_opt: ?ScramState = none
    defer WipeScramOpt(mut scram_opt)
    var auth := AuthState(auth_ok: false, scram_started: false, scram_verified: false)

    limits := self.limits
    for {
        (tag, body) := try self.NextMsg(io)
        if tag == b'E' {
            fail ParseServerError(body)
        }
        if tag == b'K' {
            if body.Len() != 8 {
                fail Protocol(detail: "invalid BackendKeyData length")
            }
            p := GetBeI32(body, 0)
            sk := GetBeI32(body, 4)
            self.backend_pid = p
            self.secret_key = sk
            continue
        }
        if tag == b'Z' {
            if body.Len() != 1 {
                fail Protocol(detail: "invalid ReadyForQuery length")
            }
            if auth.scram_started && !auth.scram_verified {
                fail ScramFailed
            }
            if !auth.auth_ok {
                fail AuthFailed(reason: "ReadyForQuery received before AuthenticationOk")
            }
            status := body[0]
            self.tx_status = status
            return
        }
        if tag == b'R' {
            auth_copy := try scratch.BytesUninit(body.Len())
            auth_copy.CopyFrom(body)
            try HandleAuthStep(
                &scratch,
                alloc,
                io,
                auth_copy[..],
                cfg,
                limits,
                mut self.wire,
                mut scram_opt,
                mut auth,
            )
            try self.wire.Flush(io, &self.transport)
            continue
        }
        fail Protocol(detail: "unexpected message during startup handshake")
    }
}

// RunStartupBorrowed drives StartupMessage and authentication over either a borrowed
// &net.Conn or &tls.Conn without taking ownership before completion.
RunStartupBorrowed(
    a: &Arena,
    alloc: &Alloc,
    io: Io,
    plain: ?&net.Conn,
    secure: ?&tls.Conn,
    wire: mut Wire,
    notifs: mut HeapList[OwnedNotification],
    server_params: mut HeapList[OwnedServerParam],
    cfg: &Config,
    limits: Limits,
    pid: mut i32,
    secret: mut i32,
    tx_status: mut u8,
): Error!void {
    db := EffectiveDatabase(cfg.database, cfg.user)
    wire.ClearTx()
    try wire.WriteStartup(alloc, cfg.user, db, cfg.app_name)
    try FlushBorrowed(io, plain, secure, wire)

    var scratch := try a.Sub()
    defer scratch.Free()
    var scram_opt: ?ScramState = none
    defer WipeScramOpt(mut scram_opt)
    var auth := AuthState(auth_ok: false, scram_started: false, scram_verified: false)
    for {
        (tag, body) := try ReadMsgBorrowed(alloc, io, plain, secure, wire)
        if tag == b'N' {
            continue
        }
        if tag == b'S' {
            var pos := 0
            k := try ReadCStr(body, mut pos)
            v := try ReadCStr(body, mut pos)
            try StoreServerParam(server_params, alloc, k, v)
            continue
        }
        if tag == b'A' {
            if body.Len() < 4 {
                fail Protocol(detail: "truncated NotificationResponse")
            }
            npid := GetBeI32(body, 0)
            var pos := 4
            ch := try ReadCStr(body, mut pos)
            pl := try ReadCStr(body, mut pos)
            try StoreNotification(notifs, alloc, limits.max_notifications, npid, ch, pl)
            continue
        }
        if tag == b'E' {
            fail ParseServerError(body)
        }
        if tag == b'K' {
            if body.Len() != 8 {
                fail Protocol(detail: "invalid BackendKeyData length")
            }
            *pid = GetBeI32(body, 0)
            *secret = GetBeI32(body, 4)
            continue
        }
        if tag == b'Z' {
            if body.Len() != 1 {
                fail Protocol(detail: "invalid ReadyForQuery length")
            }
            if auth.scram_started && !auth.scram_verified {
                fail ScramFailed
            }
            if !auth.auth_ok {
                fail AuthFailed(reason: "ReadyForQuery received before AuthenticationOk")
            }
            *tx_status = body[0]
            return
        }
        if tag == b'R' {
            auth_copy := try scratch.BytesUninit(body.Len())
            auth_copy.CopyFrom(body)
            try HandleAuthStep(
                &scratch,
                alloc,
                io,
                auth_copy[..],
                cfg,
                limits,
                wire,
                mut scram_opt,
                mut auth,
            )
            try FlushBorrowed(io, plain, secure, wire)
            continue
        }
        fail Protocol(detail: "unexpected message during startup handshake")
    }
}

HandleAuthStep(
    a: &Arena into scram_opt,
    alloc: &Alloc,
    io: Io,
    body: []u8,
    cfg: &Config,
    limits: Limits,
    wire: mut Wire,
    scram_opt: mut ?ScramState,
    auth: mut AuthState,
): Error!void {
    if body.Len() < 4 {
        fail Protocol(detail: "truncated Authentication message")
    }
    auth_type := GetBeI32(body, 0)
    if auth_type == 0 {
        if body.Len() != 4 {
            fail Protocol(detail: "invalid AuthenticationOk length")
        }
        if auth.scram_started && !auth.scram_verified {
            fail ScramFailed
        }
        auth.auth_ok = true
        return
    }
    if auth_type == 3 {
        if auth.scram_started {
            fail ScramFailed
        }
        if auth.auth_ok {
            fail Protocol(detail: "unexpected authentication request after AuthenticationOk")
        }
        try wire.WritePassword(alloc, cfg.password)
        return
    }
    if auth_type == 5 {
        if auth.scram_started {
            fail ScramFailed
        }
        if auth.auth_ok {
            fail Protocol(detail: "unexpected authentication request after AuthenticationOk")
        }
        if body.Len() != 8 {
            fail Protocol(detail: "invalid MD5 salt length")
        }
        resp := try PgMd5Password(a, cfg.user, cfg.password, body[4..8])
        try wire.WritePassword(alloc, resp)
        return
    }
    if auth_type == 10 {
        if auth.scram_started || auth.auth_ok {
            fail ScramFailed
        }
        var pos := 4
        var has_scram := false
        for pos < body.Len() {
            mech := try ReadCStr(body, mut pos)
            if mech.Len() == 0 {
                break
            }
            if mech == "SCRAM-SHA-256" {
                has_scram = true
            }
        }
        if !has_scram {
            fail AuthFailed(reason: "server offered no supported SASL mechanism")
        }
        (state: st, client_first: first_msg) := try ScramBegin(a, io, cfg.user)
        *scram_opt = some(st)
        auth.scram_started = true
        try wire.WriteSaslInitial(alloc, "SCRAM-SHA-256", first_msg.AsBytes())
        return
    }
    if auth_type == 11 {
        if !auth.scram_started || auth.scram_verified || auth.auth_ok {
            fail ScramFailed
        }
        server_first := str.From(body[4..]) else fail ScramFailed
        client_final := match mut *scram_opt {
            some(st) {
                if st.has_expected_sig {
                    fail ScramFailed
                }
                try ScramProcessServerFirst(
                    a,
                    st,
                    cfg.password,
                    server_first,
                    limits.min_scram_iters,
                    limits.max_scram_iters,
                )
            }
            none {
                fail ScramFailed
            }
        }
        try wire.WriteSaslResponse(alloc, client_final.AsBytes())
        return
    }
    if auth_type == 12 {
        if !auth.scram_started || auth.scram_verified || auth.auth_ok {
            fail ScramFailed
        }
        server_final := str.From(body[4..]) else fail ScramFailed
        match mut *scram_opt {
            some(st) {
                try ScramVerifyServerFinal(a, st, server_final)
            }
            none {
                fail ScramFailed
            }
        }
        auth.scram_verified = true
        return
    }
    fail AuthFailed(reason: "unsupported PostgreSQL authentication method")
}

FlushBorrowed(io: Io, plain: ?&net.Conn, secure: ?&tls.Conn, w: mut Wire): Error!void {
    if w.tx_buf.Len() == 0 {
        return
    }
    defer w.tx_buf.Clear()
    if c := plain {
        try c.WriteAll(io, w.tx_buf.Items())
        return
    }
    if c := secure {
        try c.WriteAll(io, w.tx_buf.Items())
        return
    }
    fail Closed
}

ReadSomeBorrowed(io: Io, plain: ?&net.Conn, secure: ?&tls.Conn, buf: mut []u8): Error!int {
    if c := plain {
        return try c.Read(io, buf)
    }
    if c := secure {
        return try c.Read(io, buf)
    }
    fail Closed
}

EnsureRxBorrowed(
    a: &Alloc,
    io: Io,
    plain: ?&net.Conn,
    secure: ?&tls.Conn,
    w: mut Wire,
    need: int,
): Error!void {
    if w.rx_end - w.rx_pos >= need {
        return
    }
    avail := w.rx_end - w.rx_pos
    if w.rx_pos > 0 {
        if avail > 0 {
            items := w.rx_buf.ItemsMut()
            for i in 0..avail {
                items[i] = items[w.rx_pos + i]
            }
        }
        w.rx_pos = 0
        w.rx_end = avail
    }
    if w.rx_buf.Len() < need {
        max_cap := w.max_message_bytes + 5
        var new_cap := w.rx_buf.Len()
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
        try w.rx_buf.Resize(a, new_cap, 0)
    }
    for w.rx_end - w.rx_pos < need {
        buf := w.rx_buf.ItemsMut()
        n := try ReadSomeBorrowed(io, plain, secure, mut buf[w.rx_end..])
        if n == 0 {
            fail Closed
        }
        w.rx_end += n
    }
}

ReadMsgBorrowed(
    a: &Alloc,
    io: Io,
    plain: ?&net.Conn,
    secure: ?&tls.Conn,
    w: mut Wire,
): Error!(tag: u8, body: []u8) from w {
    try EnsureRxBorrowed(a, io, plain, secure, w, 5)
    hdr := w.rx_buf.Items()[w.rx_pos..w.rx_pos + 5]
    tag := hdr[0]
    raw_len := GetBeI32(hdr, 1)
    if raw_len < 4 {
        fail Protocol(detail: "wire message length below 4")
    }
    body_len := int(raw_len) - 4
    if body_len > w.max_message_bytes {
        fail Protocol(detail: "wire message exceeds max_message_bytes")
    }
    total := 5 + body_len
    try EnsureRxBorrowed(a, io, plain, secure, w, total)
    start := w.rx_pos + 5
    w.rx_pos += total
    return (tag, body: w.rx_buf.Items()[start..start + body_len])
}
