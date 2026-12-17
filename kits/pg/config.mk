// Why: callers need structured, zero-valid connection and pool configuration
// plus standard postgres:// and postgresql:// URI parsing.
//
// What: SslMode, Isolation, Limits, Config, PoolConfig, DefaultLimits,
// DefaultConfig, DefaultPoolConfig, and ParseUrl.
//
// How: zero-valid field types (?str for optional strings, Prefer as SslMode
// discriminant 0, 0-means-default numeric limits and durations) allow both
// DefaultConfig() and Config(host: "...", user: "...", ..., ..zero).

import std.encoding
import std.time

/// TLS negotiation and certificate verification mode for a PostgreSQL connection.
/// Prefer is variant 0 so `..zero` defaults to SslMode.Prefer.
export enum SslMode {
    /// Try TLS first; fall back to plaintext if the server replies 'N'.
    Prefer
    /// Do not attempt TLS.
    Disable
    /// Require TLS, skipping certificate chain and hostname checks.
    Require
    /// Require TLS and verify certificate chain against roots/ca_pem, skipping hostname check.
    VerifyCa
    /// Require TLS and verify both certificate chain and server hostname.
    VerifyFull
}

/// SQL transaction isolation level for BeginOpts.
/// Default is variant 0 so `..zero` uses the server's default isolation level.
export enum Isolation {
    Default
    ReadUncommitted
    ReadCommitted
    RepeatableRead
    Serializable
}

/// Security and resource bounds enforced per PostgreSQL connection.
/// Any field <= 0 resolves to its documented default.
export struct Limits {
    /// Maximum single wire message body size in bytes (default: 64 MiB).
    export max_message_bytes: int
    /// Maximum columns permitted in a RowDescription or DataRow (default: 16384).
    export max_columns: int
    /// Minimum SCRAM-SHA-256 PBKDF2 iteration count accepted from server (default: 4096).
    export min_scram_iters: int
    /// Maximum SCRAM-SHA-256 PBKDF2 iteration count accepted from server (default: 1_000_000).
    export max_scram_iters: int
    /// Maximum cached prepared statements per connection (default: 128).
    export max_prepared: int
    /// Maximum queued async LISTEN/NOTIFY messages buffered per connection (default: 1024).
    export max_notifications: int
}

/// Default connection security and resource limits.
export DefaultLimits(): Limits {
    return Limits(
        max_message_bytes: 67_108_864,
        max_columns: 16384,
        min_scram_iters: 4096,
        max_scram_iters: 1_000_000,
        max_prepared: 128,
        max_notifications: 1024,
    )
}

// ResolveLimits replaces any non-positive field with its default bound.
ResolveLimits(l: Limits): Limits {
    d := DefaultLimits()
    return Limits(
        max_message_bytes: if l.max_message_bytes > 0 { l.max_message_bytes } else { d.max_message_bytes },
        max_columns: if l.max_columns > 0 { l.max_columns } else { d.max_columns },
        min_scram_iters: if l.min_scram_iters > 0 { l.min_scram_iters } else { d.min_scram_iters },
        max_scram_iters: if l.max_scram_iters > 0 { l.max_scram_iters } else { d.max_scram_iters },
        max_prepared: if l.max_prepared > 0 { l.max_prepared } else { d.max_prepared },
        max_notifications: if l.max_notifications > 0 { l.max_notifications } else { d.max_notifications },
    )
}

/// PostgreSQL client connection configuration.
/// Compatible with `Config(host: "127.0.0.1", user: "postgres", password: "...", database: "mydb", ..zero)`.
export struct Config {
    /// Hostname, IP address, or Unix socket directory/path (starting with '/').
    export host: str
    /// TCP port (0 defaults to 5432).
    export port: u16
    /// PostgreSQL role / username.
    export user: str
    /// Password for SCRAM-SHA-256, MD5, or cleartext authentication.
    export password: str
    /// Target database name (empty falls back to user).
    export database: str
    /// Optional application_name startup parameter.
    export app_name: ?str
    /// TLS mode (defaults to SslMode.Prefer).
    export ssl_mode: SslMode
    /// Optional PEM-encoded CA certificate bundle for VerifyCa / VerifyFull.
    export ca_pem: ?str
    /// Dial and handshake timeout (<= 0 defaults to 10s).
    export connect_timeout: time.Duration
    /// Per-connection DoS and resource limits (0 fields default to DefaultLimits()).
    export limits: Limits
}

/// Returns a Config with PostgreSQL standard defaults (127.0.0.1:5432, postgres, Prefer, 10s).
export DefaultConfig(): Config {
    return Config(
        host: "127.0.0.1",
        port: 5432,
        user: "postgres",
        password: "",
        database: "postgres",
        app_name: none,
        ssl_mode: SslMode.Prefer,
        ca_pem: none,
        connect_timeout: time.Seconds(10),
        limits: DefaultLimits(),
    )
}

/// Configuration for a concurrent PostgreSQL connection Pool.
export struct PoolConfig {
    /// Connection parameters used to dial new backend connections.
    export conn: Config
    /// Maximum concurrent open connections (<= 0 defaults to 16).
    export max_conns: int
    /// Target minimum idle connections (default: 0).
    export min_idle: int
    /// Close idle connections unused longer than this duration (<= 0 defaults to 5m).
    export idle_timeout: time.Duration
    /// Maximum lifetime of any connection before recycling (<= 0 defaults to 30m).
    export max_lifetime: time.Duration
    /// Ping idle connections older than this since last use (<= 0 defaults to 30s).
    export health_check_interval: time.Duration
}

/// Returns a PoolConfig with standard defaults for the given connection Config.
export DefaultPoolConfig(conn: Config): PoolConfig {
    return PoolConfig(
        conn,
        max_conns: 16,
        min_idle: 0,
        idle_timeout: time.Minutes(5),
        max_lifetime: time.Minutes(30),
        health_check_interval: time.Seconds(30),
    )
}

// EffectivePort returns cfg.port or 5432 when zero.
EffectivePort(port: u16): u16 {
    return if port == 0 { 5432 } else { port }
}

// EffectiveTimeout returns d or 10 seconds when non-positive.
EffectiveTimeout(d: time.Duration): time.Duration {
    return if d.Nanos() > 0 { d } else { time.Seconds(10) }
}

// EffectiveHost returns host or "127.0.0.1" when empty.
EffectiveHost(host: str): str {
    return if host.Len() > 0 { host } else { "127.0.0.1" }
}

// EffectiveDatabase returns database or user when database is empty.
EffectiveDatabase(database: str, user: str): str {
    return if database.Len() > 0 { database } else { user }
}

// ParseSslMode parses libpq sslmode query values.
ParseSslMode(v: str): InvalidUrl!SslMode {
    if v == "disable" {
        return SslMode.Disable
    }
    if v == "prefer" || v == "allow" {
        return SslMode.Prefer
    }
    if v == "require" {
        return SslMode.Require
    }
    if v == "verify-ca" {
        return SslMode.VerifyCa
    }
    if v == "verify-full" {
        return SslMode.VerifyFull
    }
    fail InvalidUrl(detail: "unsupported sslmode value")
}

// ParsePortStr parses a decimal TCP port in 1..=65535.
ParsePortStr(s: str): InvalidUrl!u16 {
    if s.Len() == 0 {
        fail InvalidUrl(detail: "empty port")
    }
    v := s.ParseInt() else fail InvalidUrl(detail: "invalid port number")
    if v < 1 || v > 65535 {
        fail InvalidUrl(detail: "port out of range 1..65535")
    }
    return Trunc[u16](v)
}

// ParseConnectTimeout parses connect_timeout as libpq integer seconds or a Duration (e.g. "5s").
ParseConnectTimeout(s: str): InvalidUrl!time.Duration {
    if s.Len() == 0 {
        fail InvalidUrl(detail: "empty connect_timeout")
    }
    match s.ParseInt() {
        ok(secs) {
            if secs < 0 {
                fail InvalidUrl(detail: "negative connect_timeout")
            }
            return time.Seconds(secs)
        }
        err(_) {}
    }
    d := time.ParseDuration(s) else fail InvalidUrl(detail: "invalid connect_timeout")
    if d.Nanos() < 0 {
        fail InvalidUrl(detail: "negative connect_timeout")
    }
    return d
}

// DecodePercentUtf8 percent-decodes s into a, validates UTF-8, and rejects NUL bytes.
DecodePercentUtf8(a: &Arena, s: str): Error!str from a {
    raw := try encoding.PercentDecode(a, s)
    out := str.From(raw) else fail InvalidUrl(detail: "invalid UTF-8 in percent-encoded URI component")
    if HasNulByte(out) {
        fail InvalidUrl(detail: "NUL byte in URI component")
    }
    return out
}

// HasSchemePrefix checks ASCII case-insensitive prefix match for "postgres://" or "postgresql://".
StripPgScheme(s: str): ?str from s {
    b := s.AsBytes()
    if b.Len() >= 11 && EqAsciiLower(b[0..11], "postgres://") {
        return some(s[11..])
    }
    if b.Len() >= 13 && EqAsciiLower(b[0..13], "postgresql://") {
        return some(s[13..])
    }
    return none
}

// EqAsciiLower reports whether b equals lower-case ASCII literal target ignoring ASCII case.
EqAsciiLower(b: []u8, target: str): bool {
    t := target.AsBytes()
    if b.Len() != t.Len() {
        return false
    }
    for i in 0..b.Len() {
        var c := b[i]
        if c >= b'A' && c <= b'Z' {
            c += 32
        }
        if c != t[i] {
            return false
        }
    }
    return true
}

/// Parses a PostgreSQL connection URI (`postgres://` or `postgresql://`) into Config.
/// Supports percent-decoded user/password, IPv4/IPv6/hostname, port, database path,
/// Unix socket `host=/path`, and query parameters (`sslmode`, `application_name`,
/// `connect_timeout`, `host`, `port`, `user`, `password`, `dbname`).
export ParseUrl(a: &Arena, url_str: str): Error!Config from a {
    if HasNulByte(url_str) {
        fail InvalidUrl(detail: "NUL byte in URI")
    }
    rest := StripPgScheme(url_str) else fail InvalidUrl(detail: "URI must start with postgres:// or postgresql://")
    var cfg := DefaultConfig()
    cfg.host = ""
    cfg.user = ""
    cfg.database = ""

    // Strip optional #fragment.
    no_frag := if p := rest.Find("#") { rest[0..p] } else { rest }

    // Split optional ?query.
    var main_part := no_frag
    var query_part: str = ""
    if q := no_frag.Find("?") {
        main_part = no_frag[0..q]
        query_part = no_frag[q + 1..]
    }

    // Split authority and /database path.
    var authority := main_part
    var path_part: str = ""
    if sl := main_part.Find("/") {
        authority = main_part[0..sl]
        path_part = main_part[sl + 1..]
    }

    // Parse optional user[:password]@ using the last '@' in authority.
    var hostport := authority
    var last_at := -1
    ab := authority.AsBytes()
    for i in 0..ab.Len() {
        if ab[i] == b'@' {
            last_at = i
        }
    }
    if last_at >= 0 {
        userinfo := authority[0..last_at]
        hostport = authority[last_at + 1..]
        if colon := userinfo.Find(":") {
            cfg.user = try DecodePercentUtf8(a, userinfo[0..colon])
            cfg.password = try DecodePercentUtf8(a, userinfo[colon + 1..])
        } else {
            cfg.user = try DecodePercentUtf8(a, userinfo)
        }
    }

    // Parse host[:port], supporting bracketed IPv6 [::1]:5432.
    if hostport.Len() > 0 {
        if hostport.StartsWith("[") {
            close := hostport.Find("]") else fail InvalidUrl(detail: "unterminated IPv6 host bracket")
            cfg.host = try DecodePercentUtf8(a, hostport[1..close])
            after := hostport[close + 1..]
            if after.Len() > 0 {
                if !after.StartsWith(":") {
                    fail InvalidUrl(detail: "unexpected characters after IPv6 host")
                }
                cfg.port = try ParsePortStr(after[1..])
            }
        } else if colon := hostport.Find(":") {
            cfg.host = try DecodePercentUtf8(a, hostport[0..colon])
            cfg.port = try ParsePortStr(hostport[colon + 1..])
        } else {
            cfg.host = try DecodePercentUtf8(a, hostport)
        }
    }

    if path_part.Len() > 0 {
        cfg.database = try DecodePercentUtf8(a, path_part)
    }

    // Parse query parameters with RFC 3986 percent-decoding (preserving '+' literally).
    if query_part.Len() > 0 {
        for raw_pair in query_part.Split("&") {
            if raw_pair.Len() == 0 {
                continue
            }
            var raw_k := raw_pair
            var raw_v: str = ""
            if eq := raw_pair.Find("=") {
                raw_k = raw_pair[0..eq]
                raw_v = raw_pair[eq + 1..]
            }
            k := try DecodePercentUtf8(a, raw_k)
            v := try DecodePercentUtf8(a, raw_v)
            if k == "sslmode" {
                cfg.ssl_mode = try ParseSslMode(v)
            } else if k == "application_name" {
                cfg.app_name = some(v)
            } else if k == "connect_timeout" {
                cfg.connect_timeout = try ParseConnectTimeout(v)
            } else if k == "host" {
                cfg.host = v
            } else if k == "port" {
                cfg.port = try ParsePortStr(v)
            } else if k == "user" {
                cfg.user = v
            } else if k == "password" {
                cfg.password = v
            } else if k == "dbname" {
                cfg.database = v
            }
        }
    }

    if cfg.host.Len() == 0 {
        cfg.host = "127.0.0.1"
    }
    if cfg.user.Len() == 0 {
        cfg.user = "postgres"
    }
    if cfg.database.Len() == 0 {
        cfg.database = cfg.user
    }
    return cfg
}
