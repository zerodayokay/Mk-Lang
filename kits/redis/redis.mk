// Why: provide high-level top-level convenience entry points for opening
// connection pools alongside Connect, ConnectUrl, ConnectTransport, and
// ConnectPubSub so callers can import redis and get started in two lines.
//
// What: OpenPool and OpenPoolUrl convenience wrappers over Pool.New and ParseUrl.
//
// How: thin pure-safe wrappers over config.mk and pool.mk with zero unsafe blocks.

/// Opens a bounded concurrent Redis connection Pool from cfg.
export OpenPool(h: &Heap, io: Io, cfg: &PoolConfig): Error!Pool from h {
    return try Pool.New(h, io, cfg)
}

/// Parses url_str (`redis://`, `rediss://`, `unix://`) and opens a bounded
/// concurrent Redis connection Pool with default pool settings (max 16 conns).
export OpenPoolUrl(h: &Heap, a: &Arena, io: Io, url_str: str): Error!Pool from h {
    var scratch := try a.Sub()
    defer scratch.Free()
    conn_cfg := try ParseUrl(&scratch, url_str)
    pool_cfg := DefaultPoolConfig(conn_cfg)
    return try Pool.New(h, io, &pool_cfg)
}
