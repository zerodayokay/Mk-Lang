// Why: provide ergonomic top-level entry points (`pg.Connect`, `pg.ConnectUrl`,
// `pg.ConnectTransport`, `pg.ConnectTls`, `pg.NewPool`) matching other Mk kits.
//
// What: thin top-level forwarding entry points over Conn and Pool constructors.
//
// How: zero-overhead wrappers keeping both `pg.Connect(...)` and `pg.Conn.Connect(...)`
// idioms cleanly available.

import std.net
import std.tls

/// Dials PostgreSQL using cfg, negotiates TLS per ssl_mode, and authenticates.
export Connect(h: &Heap, a: &Arena, io: Io, cfg: &Config): Error!Conn from h {
    return try Conn.Connect(h, a, io, cfg)
}

/// Parses url_str (`postgres://` or `postgresql://`) and connects to PostgreSQL.
export ConnectUrl(h: &Heap, a: &Arena, io: Io, url_str: str): Error!Conn from h {
    return try Conn.ConnectUrl(h, a, io, url_str)
}

/// Runs the PostgreSQL v3.0 startup and authentication handshake over an existing net.Conn.
export ConnectTransport(
    h: &Heap,
    a: &Arena,
    io: Io,
    conn: net.Conn,
    cfg: &Config,
): Error!Conn from h, conn {
    return try Conn.ConnectTransport(h, a, io, conn, cfg)
}

/// Runs the PostgreSQL v3.0 startup and authentication handshake over an existing tls.Conn.
export ConnectTls(
    h: &Heap,
    a: &Arena,
    io: Io,
    conn: tls.Conn,
    cfg: &Config,
): Error!Conn from h, conn {
    return try Conn.ConnectTls(h, a, io, conn, cfg)
}

/// Creates a concurrent PostgreSQL connection pool from cfg.
export NewPool(h: &Heap, a: &Arena, io: Io, cfg: &PoolConfig): Error!Pool from h {
    return try Pool.New(h, a, io, cfg)
}

/// Parses url_str and creates a concurrent PostgreSQL connection pool with defaults.
export NewPoolUrl(h: &Heap, a: &Arena, io: Io, url_str: str): Error!Pool from h {
    return try Pool.NewUrl(h, a, io, url_str)
}
