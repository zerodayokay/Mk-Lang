// Why: SQL Server connections require rich transport, encryption, authentication,
// isolation, safety-limit, and pool settings, plus standard sqlserver:// URL
// parsing and zero-boilerplate local SQL Server Express configuration.
//
// What: TransportKind, EncryptMode, AuthMode, Isolation, Limits, Config,
// PoolConfig, DefaultLimits, DefaultConfig, DefaultPoolConfig, ParseUrl, and
// LocalExpressConfig.
//
// How: pure safe structs, enums, and URL parser using std.url with careful
// percent-decoding and validation against malformed hosts, ports, and flags.

import std.time
import std.url

/// Underlying stream transport used to reach SQL Server.
export enum TransportKind {
    /// Standard TCP/IP socket transport (host:port).
    Tcp
    /// Windows Named Pipe transport (e.g. `\\.\pipe\MSSQL$SQLEXPRESS\sql\query`).
    WinPipe
}

/// TDS encryption negotiation mode.
export enum EncryptMode {
    /// TDS 7.4 ENCRYPT_OFF: encrypt LOGIN7 credentials if server supports TLS,
    /// then continue plaintext unless server demands ENCRYPT_REQ.
    Optional
    /// TDS 7.4 ENCRYPT_NOT_SUP: do not use TLS; fails with TlsRequired if the
    /// server forces encryption. Default automatically for local WinPipe.
    Disable
    /// TDS 7.4 ENCRYPT_ON: full-session TLS negotiated inside PRELOGIN packets.
    Require
    /// TDS 8.0 strict mode: direct TLS handshake (alpn: ["tds/8.0"]) before
    /// sending PRELOGIN.
    Strict
}

/// Client authentication method sent in LOGIN7 / SSPI.
export enum AuthMode {
    /// Classic SQL Server username + obfuscated password login.
    Sql
    /// Windows Integrated Authentication using the current process identity.
    WindowsCurrent
    /// Windows Integrated Authentication using explicit domain/user/password.
    WindowsCreds
}

/// Transaction isolation level sent in TDS TM_BEGIN_XACT.
export enum Isolation {
    /// Keep the session's current isolation level.
    Default
    /// READ UNCOMMITTED (dirty reads allowed).
    ReadUncommitted
    /// READ COMMITTED (SQL Server default).
    ReadCommitted
    /// REPEATABLE READ.
    RepeatableRead
    /// SERIALIZABLE.
    Serializable
    /// SNAPSHOT isolation (row versioning).
    Snapshot
}

/// Defensive decoding bounds protecting against oversized hostile server frames.
export struct Limits {
    /// Maximum accepted TDS packet size in bytes (default 32,768).
    export max_packet_bytes: int
    /// Maximum reassembled TDS message or PLP payload in bytes (default 64 MiB).
    export max_message_bytes: int
    /// Maximum column count in COLMETADATA (default 4,096).
    export max_columns: int
}

/// Default safety bounds: 32 KiB packet, 64 MiB message, 4,096 columns.
export const DefaultLimits: Limits = Limits(
    max_packet_bytes: 32_768,
    max_message_bytes: 67_108_864,
    max_columns: 4096,
)

/// Connection settings for a SQL Server session.
export struct Config {
    /// Hostname or IP address for TCP connections (default "localhost").
    export host: str
    /// TCP port (default 1433).
    export port: u16
    /// Optional named instance sent in PRELOGIN INSTOPT (e.g. "SQLEXPRESS").
    export instance: str
    /// Optional Windows Named Pipe path; non-empty selects WinPipe transport.
    export pipe_name: str
    /// Transport selection (default Tcp; auto-WinPipe when pipe_name is set).
    export transport: TransportKind
    /// Authentication mode (default Sql).
    export auth: AuthMode
    /// Windows domain for AuthMode.WindowsCreds.
    export domain: str
    /// Username for AuthMode.Sql or AuthMode.WindowsCreds.
    export user: str
    /// Password for AuthMode.Sql or AuthMode.WindowsCreds.
    export password: str
    /// Initial database name (empty uses login default).
    export database: str
    /// Application name reported in LOGIN7 (default "mk-mssql").
    export app_name: str
    /// TLS encryption mode (default Optional; auto-Disable on WinPipe if unset).
    export encrypt: EncryptMode
    /// Skip TLS server certificate chain and hostname verification.
    export trust_server_certificate: bool
    /// Optional PEM-encoded trusted CA certificates for TLS verification.
    export ca_pem: str
    /// Requested TDS packet size in bytes (default 4096, valid 512..32768).
    export packet_size: u16
    /// Request read-only application intent in LOGIN7 TypeFlags.
    export read_only_intent: bool
    /// Maximum time allowed for dial, TLS, PRELOGIN, and LOGIN7 (default 10s).
    export connect_timeout: time.Duration
    /// Defensive wire framing and metadata limits.
    export limits: Limits
    encrypt_explicit: bool
}

/// Default connection configuration (TCP localhost:1433, SQL auth, Optional TLS).
export DefaultConfig(): Config {
    return Config(
        host: "localhost",
        port: 1433,
        instance: "",
        pipe_name: "",
        transport: TransportKind.Tcp,
        auth: AuthMode.Sql,
        domain: "",
        user: "",
        password: "",
        database: "",
        app_name: "mk-mssql",
        encrypt: EncryptMode.Optional,
        trust_server_certificate: false,
        ca_pem: "",
        packet_size: 4096,
        read_only_intent: false,
        connect_timeout: time.Seconds(10),
        limits: DefaultLimits,
        encrypt_explicit: false,
    )
}

/// Ready-to-use configuration for local SQL Server Express over Windows Named
/// Pipe with Windows Integrated Authentication (current user) and Disable TLS.
export LocalExpressConfig(database: str): Config {
    var cfg := DefaultConfig()
    cfg.host = "."
    cfg.instance = "SQLEXPRESS"
    cfg.pipe_name = "\\\\.\\pipe\\MSSQL$SQLEXPRESS\\sql\\query"
    cfg.transport = TransportKind.WinPipe
    cfg.auth = AuthMode.WindowsCurrent
    cfg.database = database
    cfg.encrypt = EncryptMode.Disable
    cfg.encrypt_explicit = true
    return cfg
}

/// Bounded connection pool configuration.
export struct PoolConfig {
    /// Base connection configuration used to dial new sessions.
    export conn: Config
    /// Maximum concurrent open connections (default 16).
    export max_conns: int
    /// Minimum idle connections kept warm when possible (default 0).
    export min_idle: int
    /// Maximum time an idle connection stays in the pool before closing (default 5m).
    export idle_timeout: time.Duration
    /// Maximum total age of a pooled connection before retiring (default 30m).
    export max_lifetime: time.Duration
    /// Interval after which an idle connection is pinged before reuse (default 1m).
    export health_check_interval: time.Duration
}

/// Default pool configuration over conn (16 max connections, 5m idle, 30m max life).
export DefaultPoolConfig(conn: Config): PoolConfig {
    return PoolConfig(
        conn,
        max_conns: 16,
        min_idle: 0,
        idle_timeout: time.Minutes(5),
        max_lifetime: time.Minutes(30),
        health_check_interval: time.Minutes(1),
    )
}

// EffectiveTransport resolves auto-WinPipe when pipe_name is non-empty.
EffectiveTransport(cfg: &Config): TransportKind {
    if cfg.pipe_name.Len() > 0 {
        return TransportKind.WinPipe
    }
    return cfg.transport
}

// EffectiveEncrypt resolves auto-Disable on WinPipe unless explicitly configured.
EffectiveEncrypt(cfg: &Config): EncryptMode {
    if EffectiveTransport(cfg) == TransportKind.WinPipe && !cfg.encrypt_explicit && cfg.encrypt == EncryptMode.Optional {
        return EncryptMode.Disable
    }
    return cfg.encrypt
}

// EffectiveLimits fills zeroed Limit fields with DefaultLimits values.
EffectiveLimits(l: Limits): Limits {
    return Limits(
        max_packet_bytes: if l.max_packet_bytes > 0 { l.max_packet_bytes } else { DefaultLimits.max_packet_bytes },
        max_message_bytes: if l.max_message_bytes > 0 { l.max_message_bytes } else { DefaultLimits.max_message_bytes },
        max_columns: if l.max_columns > 0 { l.max_columns } else { DefaultLimits.max_columns },
    )
}

// EffectiveConnectTimeout defaults non-positive timeouts to 10s so zeroed Configs stay bounded.
EffectiveConnectTimeout(d: time.Duration): time.Duration {
    return if d.Nanos() > 0 { d } else { time.Seconds(10) }
}

// EffectivePacketSize clamps requested packet_size into TDS 7.4 bounds (512..32768).
EffectivePacketSize(cfg: &Config): int {
    lim := EffectiveLimits(cfg.limits)
    var sz := int(cfg.packet_size)
    if sz == 0 {
        sz = 4096
    }
    if sz < 512 {
        sz = 512
    }
    if sz > lim.max_packet_bytes {
        sz = lim.max_packet_bytes
    }
    if sz > 32_768 {
        sz = 32_768
    }
    return sz
}

// IsolationByte maps Isolation to TDS TM_BEGIN_XACT isolation level code.
IsolationByte(iso: Isolation): u8 {
    return match iso {
        .Default { 0x00 }
        .ReadUncommitted { 0x01 }
        .ReadCommitted { 0x02 }
        .RepeatableRead { 0x03 }
        .Serializable { 0x04 }
        .Snapshot { 0x05 }
    }
}

/// Parses a `sqlserver://` or `mssql://` connection URL into a Config allocated
/// in a. Supports `user:pass@host:port/instance`, `DOMAIN\user`, and query
/// parameters (`database`, `encrypt`, `trustServerCertificate`,
/// `integratedSecurity`, `pipe`, `appName`, `packetSize`, `readOnlyIntent`,
/// `connectionTimeout`, `domain`).
export ParseUrl(a: &Arena, url_str: str): Error!Config from a {
    if !url_str.StartsWith("sqlserver://") && !url_str.StartsWith("mssql://") {
        fail InvalidUrl(detail: "scheme must be sqlserver:// or mssql://")
    }
    var scratch := try a.Sub()
    defer scratch.Free()
    url_copy := try scratch.Dup(url_str)
    u := url.Parse(&scratch, url_copy, none) else {
        fail InvalidUrl(detail: "malformed URL syntax")
    }
    var cfg := DefaultConfig()
    raw_host := u.Hostname()
    if raw_host.Len() > 0 {
        // Strip IPv6 brackets when storing host for TLS SNI / Dial formatting.
        if raw_host.Len() >= 2 && raw_host.Byte(0) == b'[' && raw_host.Byte(raw_host.Len() - 1) == b']' {
            cfg.host = try a.Dup(raw_host[1..raw_host.Len() - 1])
        } else {
            cfg.host = try a.Dup(raw_host)
        }
    }
    if p := u.Port() {
        cfg.port = p
    }
    raw_user := u.Username()
    if raw_user.Len() > 0 {
        dec_user := try PercentDecodeStr(a, raw_user)
        if parts := dec_user.SplitOnce("\\") {
            cfg.domain = parts.before
            cfg.user = parts.after
        } else {
            cfg.user = dec_user
        }
    }
    raw_pass := u.Password()
    if raw_pass.Len() > 0 {
        cfg.password = try PercentDecodeStr(a, raw_pass)
    }
    path := u.Path()
    if path.Len() > 1 && path.Byte(0) == b'/' {
        inst := path[1..]
        if inst.Has("/") {
            fail InvalidUrl(detail: "unexpected extra path segments after instance name")
        }
        cfg.instance = try PercentDecodeStr(a, inst)
    }

    var integrated := false
    var q := u.Query()
    for q.Len() > 0 {
        var seg: str = ""
        if split := q.SplitOnce("&") {
            seg = split.before
            q = split.after
        } else {
            seg = q
            q = ""
        }
        if seg.Len() == 0 {
            continue
        }
        var raw_k := seg
        var raw_v := ""
        if kv := seg.SplitOnce("=") {
            raw_k = kv.before
            raw_v = kv.after
        }
        // Preserve '+' literally in query values (do not use form-urlencoded ParseQuery).
        dec_k := try PercentDecodeStr(&scratch, raw_k)
        key := try AsciiLower(&scratch, dec_k)
        val := try PercentDecodeStr(a, raw_v)
        if key == "database" || key == "initial catalog" {
            cfg.database = val
        } else if key == "encrypt" {
            lv := try AsciiLower(&scratch, val)
            cfg.encrypt_explicit = true
            if lv == "true" || lv == "1" || lv == "yes" || lv == "require" || lv == "mandatory" {
                cfg.encrypt = EncryptMode.Require
            } else if lv == "false" || lv == "0" || lv == "no" || lv == "optional" {
                cfg.encrypt = EncryptMode.Optional
            } else if lv == "disable" {
                cfg.encrypt = EncryptMode.Disable
            } else if lv == "strict" {
                cfg.encrypt = EncryptMode.Strict
            } else {
                fail InvalidUrl(detail: "invalid encrypt value")
            }
        } else if key == "trustservercertificate" {
            cfg.trust_server_certificate = try ParseBoolFlag(val)
        } else if key == "integratedsecurity" || key == "trusted_connection" {
            lv := try AsciiLower(&scratch, val)
            if lv == "sspi" {
                integrated = true
            } else {
                integrated = try ParseBoolFlag(val)
            }
        } else if key == "pipe" || key == "pipename" {
            cfg.pipe_name = val
            cfg.transport = TransportKind.WinPipe
        } else if key == "appname" || key == "application name" {
            cfg.app_name = val
        } else if key == "domain" {
            cfg.domain = val
        } else if key == "readonlyintent" || key == "applicationintent" {
            lv := try AsciiLower(&scratch, val)
            if lv == "readonly" {
                cfg.read_only_intent = true
            } else if lv == "readwrite" {
                cfg.read_only_intent = false
            } else {
                cfg.read_only_intent = try ParseBoolFlag(val)
            }
        } else if key == "packetsize" {
            n := val.ParseInt() else fail InvalidUrl(detail: "invalid packetSize")
            if n < 512 || n > 32_768 {
                fail InvalidUrl(detail: "packetSize out of range 512..32768")
            }
            cfg.packet_size = Trunc[u16](n)
        } else if key == "connectiontimeout" || key == "connecttimeout" {
            secs := val.ParseInt() else fail InvalidUrl(detail: "invalid connectionTimeout")
            if secs < 0 || secs > 86_400 {
                fail InvalidUrl(detail: "connectionTimeout out of range")
            }
            cfg.connect_timeout = time.Seconds(secs)
        }
    }

    if integrated {
        if cfg.user.Len() > 0 {
            cfg.auth = AuthMode.WindowsCreds
        } else {
            cfg.auth = AuthMode.WindowsCurrent
        }
    } else if cfg.domain.Len() > 0 {
        cfg.auth = AuthMode.WindowsCreds
    } else if cfg.user.Len() == 0 && cfg.pipe_name.Len() > 0 {
        cfg.auth = AuthMode.WindowsCurrent
    }

    if cfg.pipe_name.Len() > 0 {
        cfg.transport = TransportKind.WinPipe
        if !cfg.encrypt_explicit {
            cfg.encrypt = EncryptMode.Disable
        }
    }

    return cfg
}

// ParseBoolFlag accepts true/false, 1/0, yes/no (ASCII case-insensitive).
ParseBoolFlag(s: str): Error!bool {
    b := s.AsBytes()
    if b.Len() == 1 {
        if b[0] == b'1' {
            return true
        }
        if b[0] == b'0' {
            return false
        }
    }
    if EqAsciiFold(s, "true") || EqAsciiFold(s, "yes") {
        return true
    }
    if EqAsciiFold(s, "false") || EqAsciiFold(s, "no") {
        return false
    }
    fail InvalidUrl(detail: "invalid boolean query parameter")
}

// EqAsciiFold compares two ASCII strings case-insensitively without allocation.
EqAsciiFold(a: str, b: str): bool {
    if a.Len() != b.Len() {
        return false
    }
    ab := a.AsBytes()
    bb := b.AsBytes()
    for i in 0..ab.Len() {
        var ca := ab[i]
        var cb := bb[i]
        if ca >= b'A' && ca <= b'Z' {
            ca += 32
        }
        if cb >= b'A' && cb <= b'Z' {
            cb += 32
        }
        if ca != cb {
            return false
        }
    }
    return true
}

// AsciiLower returns an ASCII-lowercased copy of s in a.
AsciiLower(a: &Arena, s: str): OutOfMemory!str from a {
    b := s.AsBytes()
    out := try a.Slice[u8](b.Len())
    for i in 0..b.Len() {
        c := b[i]
        out[i] = if c >= b'A' && c <= b'Z' { c + 32 } else { c }
    }
    return str.From(out[..]) else return try a.Dup(s)
}

// HexVal returns 0..15 for an ASCII hex digit, or -1.
HexVal(c: u8): int {
    if c >= b'0' && c <= b'9' {
        return int(c - b'0')
    }
    if c >= b'a' && c <= b'f' {
        return int(c - b'a') + 10
    }
    if c >= b'A' && c <= b'F' {
        return int(c - b'A') + 10
    }
    return -1
}

// PercentDecodeStr decodes %XX escapes into a valid UTF-8 string in a.
PercentDecodeStr(a: &Arena, s: str): Error!str from a {
    b := s.AsBytes()
    var out := try a.Slice[u8](b.Len())
    var i := 0
    var o := 0
    for i < b.Len() {
        if b[i] == b'%' && i + 2 < b.Len() {
            hi := HexVal(b[i + 1])
            lo := HexVal(b[i + 2])
            if hi >= 0 && lo >= 0 {
                out[o] = Trunc[u8]((hi << 4) | lo)
                o += 1
                i += 3
                continue
            }
        }
        out[o] = b[i]
        o += 1
        i += 1
    }
    return str.From(out[0..o]) else fail InvalidUrl(detail: "percent-decoded text is not valid UTF-8")
}
