// Why: establishing a SQL Server TDS 7.4 or 8.0 session requires exact PRELOGIN
// option framing, TLS negotiation (TDS 8.0 direct TLS-first, TDS 7.4 full-session
// TLS via TdsBridgeTransport, or ENCRYPT_OFF login-only TLS with raw-socket
// reclaim), LOGIN7 binary framing with XOR-0xA5 password obfuscation, SSPI
// Negotiate/NTLM token exchange, and ENVCHANGE routing/state updates.
//
// What: ObfuscatePassword, EncodePrelogin, ParsePrelogin, EncodeLogin7,
// PerformHandshake, HandshakeOutcome, HandshakeResult, and PlainHandshakeOnRef.
//
// How: pure zero-unsafe Mk delegating only Windows SSPI calls to plat; uses
// std.tls.Connector (TLS 1.2+), std.x509.ParsePem, and TdsBridgeTransport.
// PerformHandshake returns a non-failing HandshakeOutcome so linear net.Conn
// ownership is cleanly consumed and released on every error path without E0411.

import plat
import std.net
import std.text
import std.tls
import std.x509

// PRELOGIN option tokens (MS-TDS 2.2.6.4).
const PlVersion: u8 = 0x00
const PlEncryption: u8 = 0x01
const PlInstOpt: u8 = 0x02
const PlThreadId: u8 = 0x03
const PlMars: u8 = 0x04
const PlTerminator: u8 = 0xFF

// PRELOGIN ENCRYPTION option values.
const EncOff: u8 = 0x00
const EncOn: u8 = 0x01
const EncNotSup: u8 = 0x02
const EncReq: u8 = 0x03

// TDS 7.4 and 8.0 version numbers written LE in LOGIN7.
const TdsVersion74: u32 = 0x7400_0004
const TdsVersion80: u32 = 0x0800_0000
const Login7FixedSize: int = 94

const EmptyCerts: [0]x509.Certificate = []

/// Parsed server PRELOGIN response.
struct PreloginResp {
    version: [6]u8
    encryption: u8
    mars: u8
}

/// Completed TDS login handshake result (strings copied inline so it borrows only h).
linear view struct HandshakeResult {
    conn: net.Conn
    packet_size: int
    db_buf: [128]u8
    db_len: u8
    srv_buf: [64]u8
    srv_len: u8
    server_version: [4]u8
    collation: [5]u8
    tds_version: u32
    encrypted: bool
    routed: bool
    routed_buf: [256]u8
    routed_len: u16
    routed_port: u16
}

MakeHandshakeResult(
    conn: net.Conn,
    st: &SessionState,
    ack: &LoginAckInfo,
    encrypted: bool,
): HandshakeResult from conn {
    var db_buf: [128]u8 = [0; 128]
    db_len := CopyUtf8Trunc(mut db_buf, st.new_database)
    var srv_buf: [64]u8 = [0; 64]
    srv_len := CopyUtf8Trunc(mut srv_buf, ack.prog_name)
    var routed_buf: [256]u8 = [0; 256]
    routed_len := CopyUtf8Trunc(mut routed_buf, st.routed_host)
    return HandshakeResult(
        conn,
        packet_size: st.packet_size,
        db_buf,
        db_len: Trunc[u8](db_len),
        srv_buf,
        srv_len: Trunc[u8](srv_len),
        server_version: ack.prog_version,
        collation: st.collation,
        tds_version: ack.tds_version,
        encrypted,
        routed: st.routed,
        routed_buf,
        routed_len: Trunc[u16](routed_len),
        routed_port: st.routed_port,
    )
}

/// Non-failing outcome of PerformHandshake (always consumes raw_conn cleanly).
enum HandshakeOutcome {
    Ok(res: HandshakeResult)
    Err(err: Error)
}

/// Metadata from a plaintext handshake performed over &net.Conn (no move of conn).
struct PlainHandshakeMeta {
    packet_size: int
    database: str
    server_name: str
    server_version: [4]u8
    collation: [5]u8
    tds_version: u32
}

/// Encodes a SQL Server LOGIN7 password: UTF-16LE bytes with each byte's high
/// and low nibbles swapped and XORed with 0xA5 (MS-TDS 2.2.6.4).
export ObfuscatePassword(a: &Arena, password: str): OutOfMemory![]u8 from a {
    if password.Len() == 0 {
        empty := try a.Slice[u8](0)
        return empty[..]
    }
    var sc := try a.Sub()
    defer sc.Free()
    units := try text.ToUtf16(&sc, password)
    out := try a.Slice[u8](units.Len() * 2)
    for i in 0..units.Len() {
        u := units[i]
        lo := Trunc[u8](u & 0xFF)
        hi := Trunc[u8]((u >> 8) & 0xFF)
        out[i * 2] = (((lo << 4) | (lo >> 4)) & 0xFF) ^ 0xA5
        out[i * 2 + 1] = (((hi << 4) | (hi >> 4)) & 0xFF) ^ 0xA5
    }
    return out[..]
}

// Encodes a PRELOGIN payload with VERSION, ENCRYPTION, INSTOPT, THREADID, MARS.
EncodePrelogin(a: &Arena, enc_byte: u8, instance: str): Error![]u8 from a {
    inst_b := instance.AsBytes()
    inst_len := inst_b.Len() + 1
    // Total PRELOGIN packet (8B TDS header + 26B option headers + 12B fixed data + inst_len)
    // must fit below TdsMaxPacketHard and all u16 offsets/lengths must stay < 65536.
    if inst_len >= 65_536 || TdsHeaderSize + 38 + inst_len > TdsMaxPacketHard {
        fail Protocol(detail: "PRELOGIN instance name exceeds maximum length")
    }

    off_ver: u16 = 26
    off_enc: u16 = off_ver + 6
    off_inst: u16 = off_enc + 1
    off_tid: u16 = off_inst + Trunc[u16](inst_len)
    off_mars: u16 = off_tid + 4

    var buf := List[u8].New(a)
    try PushU8(mut buf, PlVersion)
    try PushU16BE(mut buf, off_ver)
    try PushU16BE(mut buf, 6)

    try PushU8(mut buf, PlEncryption)
    try PushU16BE(mut buf, off_enc)
    try PushU16BE(mut buf, 1)

    try PushU8(mut buf, PlInstOpt)
    try PushU16BE(mut buf, off_inst)
    try PushU16BE(mut buf, Trunc[u16](inst_len))

    try PushU8(mut buf, PlThreadId)
    try PushU16BE(mut buf, off_tid)
    try PushU16BE(mut buf, 4)

    try PushU8(mut buf, PlMars)
    try PushU16BE(mut buf, off_mars)
    try PushU16BE(mut buf, 1)

    try PushU8(mut buf, PlTerminator)

    ver_bytes: [6]u8 = [0x00, 0x0E, 0x00, 0x00, 0x00, 0x00]
    try PushBytes(mut buf, &ver_bytes)
    try PushU8(mut buf, enc_byte)
    try PushBytes(mut buf, inst_b)
    try PushU8(mut buf, 0)
    tid_bytes: [4]u8 = [0, 0, 0, 0]
    try PushBytes(mut buf, &tid_bytes)
    try PushU8(mut buf, 0)

    return buf.Done()[..]
}

// Parses server PRELOGIN response options.
ParsePrelogin(data: []u8): Error!PreloginResp {
    var resp := PreloginResp(version: [0; 6], encryption: EncNotSup, mars: 0)
    var pos := 0
    for {
        if pos >= data.Len() {
            fail Protocol(detail: "PRELOGIN response missing 0xFF terminator")
        }
        tok := data[pos]
        if tok == PlTerminator {
            break
        }
        if pos + 5 > data.Len() {
            fail Protocol(detail: "truncated PRELOGIN option header")
        }
        off := int(GetU16BE(data, pos + 1))
        olen := int(GetU16BE(data, pos + 3))
        pos += 5
        if off + olen > data.Len() {
            fail Protocol(detail: "PRELOGIN option offset+length out of bounds")
        }
        if tok == PlVersion && olen >= 6 {
            (mut resp.version[..]).CopyFrom(data[off..off + 6])
        } else if tok == PlEncryption && olen >= 1 {
            resp.encryption = data[off]
        } else if tok == PlMars && olen >= 1 {
            resp.mars = data[off]
        }
    }
    return resp
}

// Encodes a TDS 7.4 LOGIN7 payload (94-byte fixed header + UTF-16LE fields + SSPI).
EncodeLogin7(a: &Arena, cfg: &Config, packet_size: int, sspi_token: []u8): Error![]u8 from a {
    is_sspi := cfg.auth != AuthMode.Sql
    host_name := "mk-client"
    app_name := if cfg.app_name.Len() > 0 { cfg.app_name } else { "mk-mssql" }
    server_name := if cfg.host.Len() > 0 { cfg.host } else { "." }
    clt_int_name := "mk-mssql"
    user_name := if is_sspi { "" } else { cfg.user }
    pass_raw := if is_sspi { "" } else { cfg.password }

    var body := List[u8].New(a)

    ib_host := Login7FixedSize + body.Len()
    cch_host := try PushUtf16LE(a, mut body, host_name)

    ib_user := Login7FixedSize + body.Len()
    cch_user := try PushUtf16LE(a, mut body, user_name)

    ib_pass := Login7FixedSize + body.Len()
    obf_pass := try ObfuscatePassword(a, pass_raw)
    cch_pass := obf_pass.Len() / 2
    try PushBytes(mut body, obf_pass)

    ib_app := Login7FixedSize + body.Len()
    cch_app := try PushUtf16LE(a, mut body, app_name)

    ib_srv := Login7FixedSize + body.Len()
    cch_srv := try PushUtf16LE(a, mut body, server_name)

    ib_clt := Login7FixedSize + body.Len()
    cch_clt := try PushUtf16LE(a, mut body, clt_int_name)

    ib_lang := Login7FixedSize + body.Len()
    cch_lang := 0

    ib_db := Login7FixedSize + body.Len()
    cch_db := try PushUtf16LE(a, mut body, cfg.database)

    // Empty attach-db and change-password fields sit before SSPI so their u16
    // offsets stay < 65536 even when a large Kerberos token uses cbSSPILong.
    ib_atch := Login7FixedSize + body.Len()
    ib_chgpwd := Login7FixedSize + body.Len()

    ib_sspi := Login7FixedSize + body.Len()
    if ib_sspi >= 65_536 || cch_host >= 65_536 || cch_user >= 65_536 || cch_pass >= 65_536 || cch_app >= 65_536 || cch_srv >= 65_536 || cch_clt >= 65_536 || cch_db >= 65_536 {
        fail Protocol(detail: "LOGIN7 string fields exceed 65535-byte u16 offset limit")
    }
    lim := EffectiveLimits(cfg.limits)
    if sspi_token.Len() > lim.max_message_bytes || sspi_token.Len() > 0x7FFF_FFFF {
        fail Protocol(detail: "LOGIN7 SSPI token exceeds max_message_bytes")
    }
    try PushBytes(mut body, sspi_token)

    total_len := Login7FixedSize + body.Len()
    if total_len > lim.max_message_bytes || total_len > 0x7FFF_FFFF {
        fail Protocol(detail: "LOGIN7 message exceeds max_message_bytes")
    }
    var out := try a.Slice[u8](total_len)

    tds_ver := if EffectiveEncrypt(cfg) == EncryptMode.Strict { TdsVersion80 } else { TdsVersion74 }
    PutU32LE(mut out[..], 0, Trunc[u32](total_len))
    PutU32LE(mut out[..], 4, tds_ver)
    PutU32LE(mut out[..], 8, Trunc[u32](packet_size))
    PutU32LE(mut out[..], 12, 0x000E_0000)
    PutU32LE(mut out[..], 16, 1)
    PutU32LE(mut out[..], 20, 0)
    out[24] = 0xE0                                           // OptionFlags1: fUseDB | fInitDBFatal | fSetLang
    out[25] = if is_sspi { 0x82 } else { 0x02 }              // OptionFlags2: fODBC | (fIntSecurity if SSPI)
    out[26] = if cfg.read_only_intent { 0x20 } else { 0x00 } // TypeFlags
    out[27] = 0x00
    PutU32LE(mut out[..], 28, 0)
    PutU32LE(mut out[..], 32, 0x0000_0409) // ClientLCID (en-US)

    PutU16LE(mut out[..], 36, Trunc[u16](ib_host))
    PutU16LE(mut out[..], 38, Trunc[u16](cch_host))
    PutU16LE(mut out[..], 40, Trunc[u16](ib_user))
    PutU16LE(mut out[..], 42, Trunc[u16](cch_user))
    PutU16LE(mut out[..], 44, Trunc[u16](ib_pass))
    PutU16LE(mut out[..], 46, Trunc[u16](cch_pass))
    PutU16LE(mut out[..], 48, Trunc[u16](ib_app))
    PutU16LE(mut out[..], 50, Trunc[u16](cch_app))
    PutU16LE(mut out[..], 52, Trunc[u16](ib_srv))
    PutU16LE(mut out[..], 54, Trunc[u16](cch_srv))
    PutU16LE(mut out[..], 56, 0)
    PutU16LE(mut out[..], 58, 0)
    PutU16LE(mut out[..], 60, Trunc[u16](ib_clt))
    PutU16LE(mut out[..], 62, Trunc[u16](cch_clt))
    PutU16LE(mut out[..], 64, Trunc[u16](ib_lang))
    PutU16LE(mut out[..], 66, Trunc[u16](cch_lang))
    PutU16LE(mut out[..], 68, Trunc[u16](ib_db))
    PutU16LE(mut out[..], 70, Trunc[u16](cch_db))
    PutU16LE(mut out[..], 78, Trunc[u16](ib_sspi))
    if sspi_token.Len() < 65_535 {
        PutU16LE(mut out[..], 80, Trunc[u16](sspi_token.Len()))
        PutU32LE(mut out[..], 90, 0)
    } else {
        PutU16LE(mut out[..], 80, 0xFFFF)
        PutU32LE(mut out[..], 90, Trunc[u32](sspi_token.Len()))
    }
    PutU16LE(mut out[..], 82, Trunc[u16](ib_atch))
    PutU16LE(mut out[..], 84, 0)
    PutU16LE(mut out[..], 86, Trunc[u16](ib_chgpwd))
    PutU16LE(mut out[..], 88, 0)

    body_bytes := body.Done()
    (mut out[Login7FixedSize..total_len]).CopyFrom(body_bytes[..])
    return out[..]
}

BuildSspiSpn(a: &Arena, cfg: &Config): OutOfMemory!str from a {
    if EffectiveTransport(cfg) == TransportKind.WinPipe {
        return ""
    }
    h := cfg.host
    if h.Len() == 0 || h == "." || h == "localhost" || h == "127.0.0.1" || h == "::1" {
        return ""
    }
    port := if cfg.port == 0 { u16(1433) } else { cfg.port }
    return try a.Fmt("MSSQLSvc/{h}:{port}", (h, port))
}

MapSspiErr(e: plat.SspiError): Error {
    return match e {
        plat.SspiErr(status, step) { SspiFailed(status, step) }
        plat.SspiNotSupported { UnsupportedTransport }
        Canceled { Canceled }
        OutOfMemory { OutOfMemory }
    }
}

// Drives SSPI challenge/response exchange over conn until mutual auth completes
// and LOGINACK is verified. Rejects premature LOGINACK when !sspi_done.
RunSspiResponseLoop(
    a: &Arena into st,
    conn: &net.Conn,
    io: Io,
    spn: str,
    limits: Limits,
    st: mut SessionState,
    sess: mut plat.SspiSession,
    init_done: bool,
): Error!LoginAckInfo from a {
    var sspi_done := init_done
    for _ in 0..8 {
        msg := try ReadTdsMessage(a, conn, io, limits)
        if msg.pkt_type != PktTabularResult {
            fail Protocol(detail: "expected TABULAR_RESULT during SSPI login")
        }
        dec := try DecodeTokenStream(a, msg.data, limits, st)
        if err := dec.first_error {
            fail err
        }
        if srv_tok := dec.sspi_token {
            next := sess.Step(a, io, spn, srv_tok) else e fail MapSspiErr(e)
            sspi_done = next.done
            if next.token.Len() > 0 {
                try WriteTdsMessage(a, conn, io, PktSspi, 0, st.packet_size, next.token)
            }
            if ack := dec.login_ack {
                if !sspi_done {
                    fail LoginFailed(reason: "server sent LOGINACK before SSPI authentication completed")
                }
                return ack
            }
            continue
        }
        ack := dec.login_ack else fail LoginFailed(reason: "SSPI login completed without LOGINACK")
        if !sspi_done {
            fail LoginFailed(reason: "server sent LOGINACK without completing SSPI authentication")
        }
        return ack
    }
    fail LoginFailed(reason: "SSPI handshake exceeded maximum round-trips")
}

// Sends LOGIN7 (and handles SSPI 0xED/0x11 continuation loop if Windows auth)
// over `conn`, decoding LOGINACK, ENVCHANGE, and ERROR tokens.
RunLoginExchange(
    a: &Arena into st,
    conn: &net.Conn,
    io: Io,
    cfg: &Config,
    limits: Limits,
    st: mut SessionState,
): Error!LoginAckInfo from a {
    is_sspi := cfg.auth != AuthMode.Sql
    if !is_sspi {
        l7 := try EncodeLogin7(a, cfg, st.packet_size, b"")
        try WriteTdsMessage(a, conn, io, PktLogin7, 0, st.packet_size, l7)
        msg := try ReadTdsMessage(a, conn, io, limits)
        if msg.pkt_type != PktTabularResult {
            fail Protocol(detail: "expected TABULAR_RESULT after LOGIN7")
        }
        dec := try DecodeTokenStream(a, msg.data, limits, st)
        if err := dec.first_error {
            fail err
        }
        ack := dec.login_ack else fail LoginFailed(reason: "server did not send LOGINACK")
        return ack
    }

    spn := try BuildSspiSpn(a, cfg)
    use_creds := cfg.auth == AuthMode.WindowsCreds
    (session: init_sess, token: init_tok, done: init_done) := plat.SspiInit(
        a,
        io,
        spn,
        cfg.domain,
        cfg.user,
        cfg.password,
        use_creds,
    ) else e fail MapSspiErr(e)
    var sess := init_sess
    defer sess.Close(io)

    l7 := try EncodeLogin7(a, cfg, st.packet_size, init_tok)
    try WriteTdsMessage(a, conn, io, PktLogin7, 0, st.packet_size, l7)
    return try RunSspiResponseLoop(a, conn, io, spn, limits, st, mut sess, init_done)
}

// Runs TLS client handshake over `conn` via std.tls.Connector.
// Obeys E0411: on failure, `conn` stays untouched with the caller.
UpgradeTls(
    h: &Heap,
    a: &Arena,
    io: Io,
    conn: net.Conn,
    cfg: &Config,
    alpn: []str,
): Error!net.Conn from h, conn {
    var tls_cfg := tls.DefaultConfig
    tls_cfg.min_version = tls.Version.Tls12
    tls_cfg.insecure_skip_verify = cfg.trust_server_certificate
    tls_cfg.alpn = alpn
    tls_cfg.handshake = EffectiveConnectTimeout(cfg.connect_timeout)
    var ca_pool := x509.Pool.New(&EmptyCerts)
    if cfg.ca_pem.Len() > 0 {
        certs := try x509.ParsePem(a, cfg.ca_pem)
        ca_pool = x509.Pool.New(certs.Done()[..])
        tls_cfg.roots = some(&ca_pool)
    }
    tls_host := if cfg.host.Len() > 0 { cfg.host } else { "localhost" }
    secure := tls.Connector(&tls_cfg)
    return try secure.Connect(h, io, conn, tls_host)
}

// Performs PRELOGIN + LOGIN7 on an already-connected plaintext &net.Conn
// (never moves conn, so ConnectTransport obeys E0411 cleanly).
PlainHandshakeOnRef(
    a: &Arena,
    conn: &net.Conn,
    io: Io,
    cfg: &Config,
): Error!PlainHandshakeMeta from a {
    lim := EffectiveLimits(cfg.limits)
    enc_mode := EffectiveEncrypt(cfg)
    if enc_mode == EncryptMode.Strict || enc_mode == EncryptMode.Require {
        fail TlsRequired
    }
    init_db := try a.Dup(cfg.database)
    var st := SessionState(
        packet_size: EffectivePacketSize(cfg),
        tx_desc: 0,
        collation: DefaultCollation,
        database_changed: false,
        new_database: init_db,
        routed: false,
        routed_host: "",
        routed_port: 0,
    )
    req_enc := if enc_mode == EncryptMode.Disable { EncNotSup } else { EncOff }
    pl := try EncodePrelogin(a, req_enc, cfg.instance)
    try WriteTdsMessage(a, conn, io, PktPrelogin, 0, st.packet_size, pl)
    pl_msg := try ReadTdsMessage(a, conn, io, lim)
    if pl_msg.pkt_type != PktTabularResult {
        fail Protocol(detail: "expected TABULAR_RESULT for PRELOGIN")
    }
    pl_resp := try ParsePrelogin(pl_msg.data)
    if pl_resp.encryption != EncNotSup {
        fail TlsRequired
    }
    ack := try RunLoginExchange(a, conn, io, cfg, lim, mut st)
    return PlainHandshakeMeta(
        packet_size: st.packet_size,
        database: st.new_database,
        server_name: ack.prog_name,
        server_version: ack.prog_version,
        collation: st.collation,
        tds_version: ack.tds_version,
    )
}

// Transport input to PerformHandshake: either a raw TCP net.Stream (supporting
// ENCRYPT_OFF login-only TLS reclaim!) or a generic boxed net.Conn (e.g. WinPipe).
enum DialedTransport {
    Tcp(s: net.Stream)
    Generic(c: net.Conn)
}

DialedTransport.IntoConn(self): net.Conn from self {
    return match self {
        .Tcp(s) { s.Conn() }
        .Generic(c) { c }
    }
}

DialedTransport.Abandon(self) {
    match self {
        .Tcp(s) { s.Close() }
        .Generic(c) { c.Abandon() }
    }
}

// Executes the complete PRELOGIN -> TLS -> LOGIN7 (+ optional SSPI) handshake
// on a dialed transport. Always consumes raw (abandoning it on Err).
PerformHandshake(
    h: &Heap,
    a: &Arena,
    io: Io,
    raw: DialedTransport,
    cfg: &Config,
): HandshakeOutcome from h, raw {
    lim := EffectiveLimits(cfg.limits)
    enc_mode := EffectiveEncrypt(cfg)
    init_db := a.Dup(cfg.database) else e {
        raw.Abandon()
        return HandshakeOutcome.Err(err: e)
    }
    var st := SessionState(
        packet_size: EffectivePacketSize(cfg),
        tx_desc: 0,
        collation: DefaultCollation,
        database_changed: false,
        new_database: init_db,
        routed: false,
        routed_host: "",
        routed_port: 0,
    )

    // Case 1: TDS 8.0 Strict — direct TLS handshake with ALPN "tds/8.0" BEFORE PRELOGIN!
    if enc_mode == EncryptMode.Strict {
        raw_conn := raw.IntoConn()
        alpn_tds8: [1]str = ["tds/8.0"]
        conn := UpgradeTls(h, a, io, raw_conn, cfg, &alpn_tds8) else e {
            raw_conn.Abandon()
            return HandshakeOutcome.Err(err: e)
        }
        pl := EncodePrelogin(a, EncOn, cfg.instance) else e {
            conn.Abandon()
            return HandshakeOutcome.Err(err: e)
        }
        WriteTdsMessage(a, &conn, io, PktPrelogin, 0, st.packet_size, pl) else e {
            conn.Abandon()
            return HandshakeOutcome.Err(err: e)
        }
        pl_msg := ReadTdsMessage(a, &conn, io, lim) else e {
            conn.Abandon()
            return HandshakeOutcome.Err(err: e)
        }
        if pl_msg.pkt_type != PktTabularResult {
            conn.Abandon()
            return HandshakeOutcome.Err(err: Protocol(detail: "expected TABULAR_RESULT for TDS 8.0 PRELOGIN"))
        }
        _ = ParsePrelogin(pl_msg.data) else e {
            conn.Abandon()
            return HandshakeOutcome.Err(err: e)
        }
        ack := RunLoginExchange(a, &conn, io, cfg, lim, mut st) else e {
            conn.Abandon()
            return HandshakeOutcome.Err(err: e)
        }
        return HandshakeOutcome.Ok(res: MakeHandshakeResult(conn, &st, &ack, true))
    }

    // Case 2: TDS 7.4 — send PRELOGIN first.
    req_enc := match enc_mode {
        .Disable { EncNotSup }
        .Require { EncOn }
        .Optional { EncOff }
        .Strict { EncNotSup }
    }
    pl := EncodePrelogin(a, req_enc, cfg.instance) else e {
        raw.Abandon()
        return HandshakeOutcome.Err(err: e)
    }

    // Sub-dispatch on TCP stream vs generic Conn so ENCRYPT_OFF can keep net.Stream unboxed for reclaim!
    match raw {
        .Tcp(s: stream) {
            return PerformTcpHandshake74(h, a, io, stream, cfg, lim, enc_mode, pl)
        }
        .Generic(c: raw_conn) {
            return PerformConnHandshake74(h, a, io, raw_conn, cfg, lim, enc_mode, pl)
        }
    }
}

// TDS 7.4 handshake over a TCP net.Stream (supports Disable, Optional login-only TLS reclaim, Require).
PerformTcpHandshake74(
    h: &Heap,
    a: &Arena,
    io: Io,
    stream: net.Stream,
    cfg: &Config,
    lim: Limits,
    enc_mode: EncryptMode,
    pl: []u8,
): HandshakeOutcome from h {
    init_db := a.Dup(cfg.database) else e {
        stream.Close()
        return HandshakeOutcome.Err(err: e)
    }
    var st := SessionState(
        packet_size: EffectivePacketSize(cfg),
        tx_desc: 0,
        collation: DefaultCollation,
        database_changed: false,
        new_database: init_db,
        routed: false,
        routed_host: "",
        routed_port: 0,
    )
    // Write PRELOGIN packet and read PRELOGIN response over stream.
    var pl_pkt := List[u8].New(a)
    pl_total := TdsHeaderSize + pl.Len()
    PushU8(mut pl_pkt, PktPrelogin) else e {
        stream.Close()
        return HandshakeOutcome.Err(err: e)
    }
    PushU8(mut pl_pkt, StatusEom) else e {
        stream.Close()
        return HandshakeOutcome.Err(err: e)
    }
    PushU16BE(mut pl_pkt, Trunc[u16](pl_total)) else e {
        stream.Close()
        return HandshakeOutcome.Err(err: e)
    }
    PushU16BE(mut pl_pkt, 0) else e {
        stream.Close()
        return HandshakeOutcome.Err(err: e)
    }
    PushU8(mut pl_pkt, 1) else e {
        stream.Close()
        return HandshakeOutcome.Err(err: e)
    }
    PushU8(mut pl_pkt, 0) else e {
        stream.Close()
        return HandshakeOutcome.Err(err: e)
    }
    PushBytes(mut pl_pkt, pl) else e {
        stream.Close()
        return HandshakeOutcome.Err(err: e)
    }
    stream.WriteAll(io, pl_pkt.Done()[..]) else e {
        stream.Close()
        return HandshakeOutcome.Err(err: e)
    }

    var hdr: [8]u8 = [0; 8]
    got_h := ReadExactStream(&stream, io, mut hdr) else e {
        stream.Close()
        return HandshakeOutcome.Err(err: e)
    }
    if got_h < 8 || hdr[0] != PktTabularResult {
        stream.Close()
        return HandshakeOutcome.Err(err: Protocol(detail: "expected TABULAR_RESULT for PRELOGIN"))
    }
    plen := int(GetU16BE(&hdr, 2))
    if plen < TdsHeaderSize || plen > lim.max_packet_bytes {
        stream.Close()
        return HandshakeOutcome.Err(err: Protocol(detail: "invalid PRELOGIN response length"))
    }
    body_len := plen - TdsHeaderSize
    pl_body := a.Slice[u8](body_len) else e {
        stream.Close()
        return HandshakeOutcome.Err(err: e)
    }
    if body_len > 0 {
        got_b := ReadExactStream(&stream, io, mut pl_body[..]) else e {
            stream.Close()
            return HandshakeOutcome.Err(err: e)
        }
        if got_b < body_len {
            stream.Close()
            return HandshakeOutcome.Err(err: net.Reset)
        }
    }
    pl_resp := ParsePrelogin(pl_body[..]) else e {
        stream.Close()
        return HandshakeOutcome.Err(err: e)
    }

    var use_tls := false
    var login_only_tls := false
    match enc_mode {
        .Disable {
            if pl_resp.encryption != EncNotSup {
                stream.Close()
                return HandshakeOutcome.Err(err: TlsRequired)
            }
            use_tls = false
        }
        .Require {
            if pl_resp.encryption == EncNotSup {
                stream.Close()
                return HandshakeOutcome.Err(err: TlsRequired)
            }
            use_tls = true
            login_only_tls = false
        }
        .Optional {
            if pl_resp.encryption == EncNotSup {
                use_tls = false
            } else if pl_resp.encryption == EncOff {
                use_tls = true
                login_only_tls = true
            } else {
                use_tls = true
                login_only_tls = false
            }
        }
        .Strict {}
    }

    if !use_tls {
        raw_conn := stream.Conn()
        ack := RunLoginExchange(a, &raw_conn, io, cfg, lim, mut st) else e {
            raw_conn.Abandon()
            return HandshakeOutcome.Err(err: e)
        }
        return HandshakeOutcome.Ok(res: MakeHandshakeResult(raw_conn, &st, &ack, false))
    }

    if !login_only_tls {
        raw_conn := stream.Conn()
        (conn: bridge_conn, flags: b_flags) := NewBridgeConn(h, raw_conn, st.packet_size) else e {
            raw_conn.Abandon()
            return HandshakeOutcome.Err(err: e)
        }
        alpn_empty: [0]str = []
        conn := UpgradeTls(h, a, io, bridge_conn, cfg, &alpn_empty) else e {
            bridge_conn.Abandon()
            b_flags.Free(h)
            return HandshakeOutcome.Err(err: e)
        }
        b_flags.Ref().hs_done.Store(true)
        b_flags.Free(h)
        ack := RunLoginExchange(a, &conn, io, cfg, lim, mut st) else e {
            conn.Abandon()
            return HandshakeOutcome.Err(err: e)
        }
        return HandshakeOutcome.Ok(res: MakeHandshakeResult(conn, &st, &ack, true))
    }

    // ENCRYPT_OFF login-only TLS (MS-TDS 2.2.6.4): ONLY the LOGIN7 packet is
    // sent over TLS; immediately after flushing LOGIN7, reclaim the raw TCP
    // net.Stream via the stack-local Chan and read LOGINACK (and any SSPI
    // continuations) in plaintext.
    ch := Chan[net.Stream].New(h.Alloc(), 1) else e {
        stream.Close()
        return HandshakeOutcome.Err(err: e)
    }
    defer ch.FreeEach(h.Alloc(), fn(s: net.Stream) { s.Close() })
    (
        conn: bridge_conn,
        flags: b_flags,
    ) := NewLoginBridgeConn(h, stream, st.packet_size, &ch) else e {
        stream.Close()
        return HandshakeOutcome.Err(err: e)
    }
    alpn_empty: [0]str = []
    tls_net := UpgradeTls(h, a, io, bridge_conn, cfg, &alpn_empty) else e {
        bridge_conn.Abandon()
        b_flags.Free(h)
        return HandshakeOutcome.Err(err: e)
    }
    b_flags.Ref().hs_done.Store(true)

    is_sspi := cfg.auth != AuthMode.Sql
    if !is_sspi {
        l7 := EncodeLogin7(a, cfg, st.packet_size, b"") else e {
            tls_net.Abandon()
            b_flags.Free(h)
            return HandshakeOutcome.Err(err: e)
        }
        WriteTdsMessage(a, &tls_net, io, PktLogin7, 0, st.packet_size, l7) else e {
            tls_net.Abandon()
            b_flags.Free(h)
            return HandshakeOutcome.Err(err: e)
        }
        b_flags.Ref().reclaim.Store(true)
        tls_net.Abandon()
        b_flags.Free(h)
        plain_stream := ch.Recv(io.NoCancel()) else {
            return HandshakeOutcome.Err(err: Protocol(detail: "failed to reclaim TCP stream after login-only TLS"))
        }
        plain_conn := plain_stream.Conn()
        msg := ReadTdsMessage(a, &plain_conn, io, lim) else e {
            plain_conn.Abandon()
            return HandshakeOutcome.Err(err: e)
        }
        if msg.pkt_type != PktTabularResult {
            plain_conn.Abandon()
            return HandshakeOutcome.Err(err: Protocol(detail: "expected TABULAR_RESULT after LOGIN7"))
        }
        dec := DecodeTokenStream(a, msg.data, lim, mut st) else e {
            plain_conn.Abandon()
            return HandshakeOutcome.Err(err: e)
        }
        if err := dec.first_error {
            plain_conn.Abandon()
            return HandshakeOutcome.Err(err: err)
        }
        ack := dec.login_ack else {
            plain_conn.Abandon()
            return HandshakeOutcome.Err(err: LoginFailed(reason: "server did not send LOGINACK"))
        }
        return HandshakeOutcome.Ok(res: MakeHandshakeResult(plain_conn, &st, &ack, false))
    }

    spn := BuildSspiSpn(a, cfg) else e {
        tls_net.Abandon()
        b_flags.Free(h)
        return HandshakeOutcome.Err(err: e)
    }
    use_creds := cfg.auth == AuthMode.WindowsCreds
    (session: init_sess, token: init_tok, done: init_done) := plat.SspiInit(
        a,
        io,
        spn,
        cfg.domain,
        cfg.user,
        cfg.password,
        use_creds,
    ) else e {
        tls_net.Abandon()
        b_flags.Free(h)
        return HandshakeOutcome.Err(err: MapSspiErr(e))
    }
    var sess := init_sess
    defer sess.Close(io)

    l7 := EncodeLogin7(a, cfg, st.packet_size, init_tok) else e {
        tls_net.Abandon()
        b_flags.Free(h)
        return HandshakeOutcome.Err(err: e)
    }
    WriteTdsMessage(a, &tls_net, io, PktLogin7, 0, st.packet_size, l7) else e {
        tls_net.Abandon()
        b_flags.Free(h)
        return HandshakeOutcome.Err(err: e)
    }
    b_flags.Ref().reclaim.Store(true)
    tls_net.Abandon()
    b_flags.Free(h)
    plain_stream := ch.Recv(io.NoCancel()) else {
        return HandshakeOutcome.Err(err: Protocol(detail: "failed to reclaim TCP stream after login-only TLS"))
    }
    plain_conn := plain_stream.Conn()
    ack := RunSspiResponseLoop(a, &plain_conn, io, spn, lim, mut st, mut sess, init_done) else e {
        plain_conn.Abandon()
        return HandshakeOutcome.Err(err: e)
    }
    return HandshakeOutcome.Ok(res: MakeHandshakeResult(plain_conn, &st, &ack, false))
}

// TDS 7.4 handshake over a generic net.Conn (e.g. Windows Named Pipe).
PerformConnHandshake74(
    h: &Heap,
    a: &Arena,
    io: Io,
    raw_conn: net.Conn,
    cfg: &Config,
    lim: Limits,
    enc_mode: EncryptMode,
    pl: []u8,
): HandshakeOutcome from h, raw_conn {
    init_db := a.Dup(cfg.database) else e {
        raw_conn.Abandon()
        return HandshakeOutcome.Err(err: e)
    }
    var st := SessionState(
        packet_size: EffectivePacketSize(cfg),
        tx_desc: 0,
        collation: DefaultCollation,
        database_changed: false,
        new_database: init_db,
        routed: false,
        routed_host: "",
        routed_port: 0,
    )
    WriteTdsMessage(a, &raw_conn, io, PktPrelogin, 0, st.packet_size, pl) else e {
        raw_conn.Abandon()
        return HandshakeOutcome.Err(err: e)
    }
    pl_msg := ReadTdsMessage(a, &raw_conn, io, lim) else e {
        raw_conn.Abandon()
        return HandshakeOutcome.Err(err: e)
    }
    if pl_msg.pkt_type != PktTabularResult {
        raw_conn.Abandon()
        return HandshakeOutcome.Err(err: Protocol(detail: "expected TABULAR_RESULT for PRELOGIN"))
    }
    pl_resp := ParsePrelogin(pl_msg.data) else e {
        raw_conn.Abandon()
        return HandshakeOutcome.Err(err: e)
    }

    var use_tls := false
    match enc_mode {
        .Disable {
            if pl_resp.encryption != EncNotSup {
                raw_conn.Abandon()
                return HandshakeOutcome.Err(err: TlsRequired)
            }
            use_tls = false
        }
        .Require {
            if pl_resp.encryption == EncNotSup {
                raw_conn.Abandon()
                return HandshakeOutcome.Err(err: TlsRequired)
            }
            use_tls = true
        }
        .Optional {
            use_tls = pl_resp.encryption != EncNotSup
        }
        .Strict {}
    }

    if !use_tls {
        ack := RunLoginExchange(a, &raw_conn, io, cfg, lim, mut st) else e {
            raw_conn.Abandon()
            return HandshakeOutcome.Err(err: e)
        }
        return HandshakeOutcome.Ok(res: MakeHandshakeResult(raw_conn, &st, &ack, false))
    }

    (conn: bridge_conn, flags: b_flags) := NewBridgeConn(h, raw_conn, st.packet_size) else e {
        raw_conn.Abandon()
        return HandshakeOutcome.Err(err: e)
    }
    alpn_empty: [0]str = []
    conn := UpgradeTls(h, a, io, bridge_conn, cfg, &alpn_empty) else e {
        bridge_conn.Abandon()
        b_flags.Free(h)
        return HandshakeOutcome.Err(err: e)
    }
    b_flags.Ref().hs_done.Store(true)
    b_flags.Free(h)
    ack := RunLoginExchange(a, &conn, io, cfg, lim, mut st) else e {
        conn.Abandon()
        return HandshakeOutcome.Err(err: e)
    }
    return HandshakeOutcome.Ok(res: MakeHandshakeResult(conn, &st, &ack, true))
}
