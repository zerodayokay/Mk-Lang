// Why: provide clean top-level convenience entry points for opening connection
// pools directly from Config or connection URLs alongside the full mssql API.
//
// What: OpenPool and OpenPoolUrl convenience constructors.
//
// How: thin zero-unsafe wrappers delegating to ParseUrl, DefaultPoolConfig,
// and Pool.Open.

/// Opens a bounded SQL Server connection pool configured by cfg.
export OpenPool(h: &Heap, a: &Arena, io: Io, cfg: &PoolConfig): Error!Pool from h {
    return try Pool.Open(h, a, io, cfg)
}

/// Parses a `sqlserver://` or `mssql://` URL and opens a Pool with default
/// pool settings (16 max connections, 5m idle timeout, 30m max lifetime).
export OpenPoolUrl(h: &Heap, a: &Arena, io: Io, url_str: str): Error!Pool from h {
    var sc := try a.Sub()
    defer sc.Free()
    cc := try ParseUrl(&sc, url_str)
    pc := DefaultPoolConfig(cc)
    return try Pool.Open(h, a, io, &pc)
}
