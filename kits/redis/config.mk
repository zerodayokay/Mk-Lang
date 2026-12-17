// Why: Redis clients and pools need zero-valid configuration structs with safe
// defaults, bounded DoS limits, and standard redis:///rediss:///unix:// URL
// parsing with percent-decoded credentials and query options.
//
// What: Protocol, Limits, Config, PoolConfig, DefaultLimits, DefaultConfig,
// DefaultPoolConfig, and ParseUrl.
//
// How: zero-valued fields in Config, Limits, and PoolConfig resolve to safe
// defaults via Normalize* helpers so both DefaultConfig() and
// Config(host: "127.0.0.1", ..zero) behave identically. ParseUrl uses std.url
// and std.encoding.PercentDecode and allocates every returned string in a.

import std.encoding
import std.time
import std.url

/// Default maximum bulk string / blob error / verbatim size (64 MiB).
export const DefaultMaxBulkBytes: int = 67_108_864

/// Default maximum element count for arrays, maps, sets, and push frames (1,048,576).
export const DefaultMaxCollectionLen: int = 1_048_576

/// Default maximum nesting depth for recursive RESP containers (32).
export const DefaultMaxDepth: int = 32

/// Default maximum CRLF-terminated header/simple line length (64 KiB).
export const DefaultMaxLineBytes: int = 65_536

/// Default Redis TCP port.
export const DefaultPort: int = 6379

/// RESP wire protocol preference. Zero value is Auto (tries HELLO 3 and falls
/// back gracefully to RESP2 + AUTH on older servers).
export enum Protocol {
    Auto
    Resp2
    Resp3
}

/// Bounds enforced by the streaming RESP decoder before allocating in the
/// caller's arena, protecting against oversized or deeply nested untrusted frames.
export struct Limits {
    /// Maximum byte length of a single bulk string, blob error, or verbatim frame.
    export max_bulk_bytes: int
    /// Maximum element or pair count of a single array, map, set, push, or attribute frame.
    export max_collection_len: int
    /// Maximum container nesting depth.
    export max_depth: int
    /// Maximum byte length of a CRLF-terminated status, error, integer, or header line.
    export max_line_bytes: int
}

/// Returns the default decoder bounds (64 MiB bulk, 1M items, depth 32, 64 KiB line).
export DefaultLimits(): Limits {
    return Limits(
        max_bulk_bytes: DefaultMaxBulkBytes,
        max_collection_len: DefaultMaxCollectionLen,
        max_depth: DefaultMaxDepth,
        max_line_bytes: DefaultMaxLineBytes,
    )
}

// NormalizeLimits replaces non-positive fields with their safe defaults so
// zero-initialized Limits structs remain bounded.
NormalizeLimits(l: Limits): Limits {
    return Limits(
        max_bulk_bytes: if l.max_bulk_bytes > 0 { l.max_bulk_bytes } else { DefaultMaxBulkBytes },
        max_collection_len: if l.max_collection_len > 0 { l.max_collection_len } else { DefaultMaxCollectionLen },
        max_depth: if l.max_depth > 0 { l.max_depth } else { DefaultMaxDepth },
        max_line_bytes: if l.max_line_bytes > 0 { l.max_line_bytes } else { DefaultMaxLineBytes },
    )
}

/// Connection settings for a Redis client. Zero-valid for every optional field:
/// `redis.Config(host: "127.0.0.1", ..zero)` automatically defaults port to
/// 6379, protocol to Auto, connect_timeout to 10s, and limits to DefaultLimits().
export struct Config {
    /// Hostname or IP address (default "127.0.0.1" when unix_path is none).
    export host: str
    /// TCP port (default 6379 when <= 0 and unix_path is none).
    export port: int
    /// Optional Unix domain socket path; when set, dials Unix instead of TCP.
    export unix_path: ?str
    /// Optional Redis ACL username (none uses default user on AUTH/HELLO).
    export username: ?str
    /// Optional password for HELLO AUTH / AUTH.
    export password: ?str
    /// Logical database index selected via SELECT when > 0.
    export db: int
    /// Optional connection name set via HELLO SETNAME / CLIENT SETNAME.
    export client_name: ?str
    /// Wire protocol mode: Auto (default), Resp2, or Resp3.
    export protocol: Protocol
    /// Enable TLS (TLS 1.2 / 1.3 via std.tls).
    export tls: bool
    /// Optional TLS SNI / hostname override; defaults to host when none.
    export tls_server_name: ?str
    /// Optional PEM-encoded custom CA certificate bundle; none uses system roots.
    export tls_ca_pem: ?str
    /// Skip TLS certificate and hostname verification (testing/self-signed only).
    export tls_skip_verify: bool
    /// Dial, TLS handshake, and initial HELLO/AUTH/SELECT timeout (default 10s).
    export connect_timeout: time.Duration
    /// Streaming RESP decoder safety bounds.
    export limits: Limits
}

/// Returns the default connection configuration targeting 127.0.0.1:6379 over
/// RESP Auto with a 10-second connect timeout and default DoS limits.
export DefaultConfig(): Config {
    return Config(
        host: "127.0.0.1",
        port: DefaultPort,
        unix_path: none,
        username: none,
        password: none,
        db: 0,
        client_name: none,
        protocol: Protocol.Auto,
        tls: false,
        tls_server_name: none,
        tls_ca_pem: none,
        tls_skip_verify: false,
        connect_timeout: time.Seconds(10),
        limits: DefaultLimits(),
    )
}

// OptStrText unwraps an optional string, returning "" when none.
OptStrText(s: ?str): str from s {
    return s else { "" }
}

// OptStrNonEmpty returns some(s) when s is non-empty, else none.
OptStrNonEmpty(s: str): ?str from s {
    return if s.Len() > 0 { some(s) } else { none }
}

// NormalizeConfig fills zero/empty fields with safe defaults without allocating.
NormalizeConfig(cfg: &Config): Config from cfg {
    var out := *cfg
    if OptStrText(out.unix_path).Len() == 0 {
        out.unix_path = none
        if out.host.Len() == 0 {
            out.host = "127.0.0.1"
        }
        if out.port <= 0 {
            out.port = DefaultPort
        }
    }
    if out.connect_timeout.Nanos() <= 0 {
        out.connect_timeout = time.Seconds(10)
    }
    out.limits = NormalizeLimits(out.limits)
    return out
}

/// Settings for a bounded concurrent Redis connection Pool.
export struct PoolConfig {
    /// Underlying connection configuration for newly dialed clients.
    export conn: Config
    /// Maximum total concurrent connections (default 16).
    export max_conns: int
    /// Number of idle connections pre-warmed on Pool.New (default 0).
    export min_idle: int
    /// Idle connections older than this are discarded on Acquire (default 5m).
    export idle_timeout: time.Duration
    /// Connections older than this are retired and replaced (default 30m).
    export max_lifetime: time.Duration
    /// Idle connections untouched for at least this long are verified with PING
    /// before being handed out (default 30s).
    export health_check_interval: time.Duration
}

/// Returns the default pool configuration wrapping conn (max 16 conns, 5m idle
/// timeout, 30m max lifetime, 30s PING health check interval).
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

// NormalizePoolConfig fills zero/non-positive pool fields with safe defaults.
NormalizePoolConfig(cfg: &PoolConfig): PoolConfig from cfg {
    var out := *cfg
    out.conn = NormalizeConfig(&cfg.conn)
    if out.max_conns <= 0 {
        out.max_conns = 16
    }
    if out.min_idle < 0 {
        out.min_idle = 0
    }
    if out.min_idle > out.max_conns {
        out.min_idle = out.max_conns
    }
    if out.idle_timeout.Nanos() <= 0 {
        out.idle_timeout = time.Minutes(5)
    }
    if out.max_lifetime.Nanos() <= 0 {
        out.max_lifetime = time.Minutes(30)
    }
    if out.health_check_interval.Nanos() <= 0 {
        out.health_check_interval = time.Seconds(30)
    }
    return out
}

// DecodeUrlComponent percent-decodes s into a and verifies valid UTF-8.
DecodeUrlComponent(a: &Arena, s: str): Error!str from a {
    if s.Len() == 0 {
        return ""
    }
    raw := try encoding.PercentDecode(a, s)
    text := str.From(raw) else fail InvalidUrl(detail: "invalid UTF-8 in percent-encoded URL component")
    return text
}

// ParseBoolParam parses standard boolean query values ("true", "1", "false", "0").
ParseBoolParam(v: str): Error!bool {
    return match v {
        "true" | "1" | "yes" { true }
        "false" | "0" | "no" { false }
        _ { fail InvalidUrl(detail: "invalid boolean query parameter") }
    }
}

// ParseDbNumber validates a non-negative Redis database index.
ParseDbNumber(s: str): Error!int {
    n := s.ParseInt() else fail InvalidUrl(detail: "invalid database number")
    if n < 0 || n > 1_000_000 {
        fail InvalidUrl(detail: "database number out of range")
    }
    return int(n)
}

// ParseProtocolParam parses protocol=2|3|auto query parameters.
ParseProtocolParam(v: str): Error!Protocol {
    return match v {
        "2" | "resp2" { Protocol.Resp2 }
        "3" | "resp3" { Protocol.Resp3 }
        "auto" { Protocol.Auto }
        _ { fail InvalidUrl(detail: "unsupported protocol query parameter") }
    }
}

// ParseUnixUrl parses `unix://[user][:pass]@/path/to/socket[?query]` directly
// because the WHATWG URL Standard forbids credentials with an empty host.
ParseUnixUrl(a: &Arena, scratch: &Arena, rest: str): Error!Config from a {
    var cfg := DefaultConfig()
    cfg.host = ""
    cfg.port = 0
    cfg.tls = false

    // Strip optional fragment and split query.
    no_frag := if parts := rest.SplitOnce("#") { parts.before } else { rest }
    var path_and_auth := no_frag
    var query := ""
    if parts := no_frag.SplitOnce("?") {
        path_and_auth = parts.before
        query = parts.after
    }
    if path_and_auth.Len() == 0 {
        fail InvalidUrl(detail: "unix:// URL missing socket path")
    }
    var raw_path := path_and_auth
    if !path_and_auth.StartsWith("/") {
        if parts := path_and_auth.SplitOnce("@") {
            auth := parts.before
            raw_path = parts.after
            if cred := auth.SplitOnce(":") {
                cfg.username = OptStrNonEmpty(try DecodeUrlComponent(a, cred.before))
                cfg.password = OptStrNonEmpty(try DecodeUrlComponent(a, cred.after))
            } else {
                cfg.username = OptStrNonEmpty(try DecodeUrlComponent(a, auth))
            }
        }
    }
    if raw_path.Len() == 0 {
        fail InvalidUrl(detail: "unix:// URL missing socket path")
    }
    cfg.unix_path = some(try DecodeUrlComponent(a, raw_path))
    if query.Len() > 0 {
        try ApplyUrlQuery(a, scratch, query, mut cfg)
    }
    return cfg
}

// ApplyUrlQuery applies Redis URL query parameters into cfg, decoding %XX
// escapes while preserving literal '+' characters in query values.
ApplyUrlQuery(a: &Arena into cfg, scratch: &Arena, q: str, cfg: mut Config): Error!void {
    var rem := q
    for rem.Len() > 0 {
        var seg: str = ""
        if split := rem.SplitOnce("&") {
            seg = split.before
            rem = split.after
        } else {
            seg = rem
            rem = ""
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
        name := try DecodeUrlComponent(scratch, raw_k)
        value := try DecodeUrlComponent(scratch, raw_v)
        match name {
            "protocol" {
                cfg.protocol = try ParseProtocolParam(value)
            }
            "db" {
                cfg.db = try ParseDbNumber(value)
            }
            "client_name" {
                cfg.client_name = OptStrNonEmpty(try a.Dup(value))
            }
            "tls_skip_verify" {
                cfg.tls_skip_verify = try ParseBoolParam(value)
            }
            "tls_server_name" {
                cfg.tls_server_name = OptStrNonEmpty(try a.Dup(value))
            }
            "connect_timeout" {
                d := time.ParseDuration(value) else fail InvalidUrl(detail: "invalid connect_timeout duration")
                if d.Nanos() <= 0 {
                    fail InvalidUrl(detail: "connect_timeout must be positive")
                }
                cfg.connect_timeout = d
            }
            _ {
                // Ignore unknown vendor query keys for forward compatibility.
            }
        }
    }
}

/// Parses a Redis connection URL into a Config allocated in a.
///
/// Supported schemes:
/// - `redis://[user][:pass]@host[:port][/db][?query]`
/// - `rediss://[user][:pass]@host[:port][/db][?query]` (enables TLS)
/// - `unix://[user][:pass]@/path/to/redis.sock[?query]`
///
/// Supported query parameters: `db`, `protocol` (`2`, `3`, `auto`),
/// `client_name`, `tls_skip_verify`, `tls_server_name`, `connect_timeout`.
export ParseUrl(a: &Arena, url_str: str): Error!Config from a {
    if url_str.Len() == 0 {
        fail InvalidUrl(detail: "empty Redis URL")
    }
    var scratch := try a.Sub()
    defer scratch.Free()
    if url_str.StartsWith("unix://") {
        return try ParseUnixUrl(a, &scratch, url_str[7..])
    }
    u := url.Parse(&scratch, url_str, none) else e {
        match e {
            OutOfMemory { fail OutOfMemory }
            _ { fail InvalidUrl(detail: "malformed URL syntax") }
        }
    }
    var cfg := DefaultConfig()
    scheme := u.Scheme()
    match scheme {
        "redis" {
            cfg.tls = false
        }
        "rediss" {
            cfg.tls = true
        }
        _ {
            fail InvalidUrl(detail: "scheme must be redis, rediss, or unix")
        }
    }

    if u.Username().Len() > 0 {
        cfg.username = some(try DecodeUrlComponent(a, u.Username()))
    }
    if u.Password().Len() > 0 {
        cfg.password = some(try DecodeUrlComponent(a, u.Password()))
    }

    hn := u.Hostname()
    if hn.Len() == 0 {
        fail InvalidUrl(detail: "missing host in Redis URL")
    }
    cfg.host = try a.Dup(hn)
    if p := u.Port() {
        if p == 0 {
            fail InvalidUrl(detail: "port 0 is invalid in Redis URL")
        }
        cfg.port = int(p)
    } else {
        cfg.port = DefaultPort
    }
    path := u.Path()
    if path.Len() > 0 && path != "/" {
        db_text := if path.StartsWith("/") { path[1..] } else { path }
        if db_text.Has("/") {
            fail InvalidUrl(detail: "unexpected extra path segment in Redis URL")
        }
        cfg.db = try ParseDbNumber(db_text)
    }

    q := u.Query()
    if q.Len() > 0 {
        try ApplyUrlQuery(a, &scratch, q, mut cfg)
    }
    return cfg
}
