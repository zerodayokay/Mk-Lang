// Why: the registry must work with real driver pools in an offline build.
// What: gauge names, pool identities and available live transitions.
// How: open each pool without connecting, then separately opt into one
// checked-out and one returned connection on a configured test server.

import mssql
import pg
import redis
import telemetry

Read(r: &telemetry.Registry, labels: []telemetry.Label, limit: i64, active: i64, idle: i64) {
    Assert(r.Gauge("db_pool_max_connections", labels).Must().Value() == limit)
    Assert(r.Gauge("db_pool_in_use", labels).Must().Value() == active)
    Assert(r.Gauge("db_pool_idle", labels).Must().Value() == idle)
    Assert(r.Gauge("db_pool_closed", labels).Must().Value() == 0)
}

test "Telemetry pools report the three driver configurations offline" (sys: &System) {
    a := sys.arena
    io := sys.io
    h := sys.heap
    r := try telemetry.PoolRegistry(a, Pools, 3)
    Assert(r.Len() == 12 && r.Pool(telemetry.NoLabels).IsNone())
    var pc := pg.DefaultPoolConfig(pg.DefaultConfig())
    pc.max_conns = 2
    p := try pg.Pool.New(h, a, io, &pc)
    defer p.Close(io)
    var mc := mssql.DefaultPoolConfig(mssql.DefaultConfig())
    mc.max_conns = 4
    m := try mssql.Pool.Open(h, a, io, &mc)
    defer m.Close(io)
    var rc := redis.DefaultPoolConfig(redis.DefaultConfig())
    rc.max_conns = 7
    c := try redis.Pool.New(h, io, &rc)
    defer c.Close(io)

    orders := r.Pool(Orders).Must()
    report := r.Pool(Report).Must()
    cache := r.Pool(Cache).Must()
    PollOrders(io, &p, &orders)
    PollReport(io, &m, &report)
    PollCache(io, &c, &cache)
    Read(&r, Orders, 2, 0, 0)
    Read(&r, Report, 4, 0, 0)
    Read(&r, Cache, 7, 0, 0)
    snapshot := try r.Snapshot(a)
    Assert(snapshot.Len() == 12)
}

test "Telemetry live pg checkout and release" (sys: &System) {
    url := sys.Env("MK_TELEMETRY_PG_URL") else return
    a := sys.arena
    io := sys.io
    r := try telemetry.PoolRegistry(a, Pools, 3)
    orders := r.Pool(Orders).Must()
    var pc := pg.DefaultPoolConfig(try pg.ParseUrl(a, url))
    pc.max_conns = 2
    p := try pg.Pool.New(sys.heap, a, io, &pc)
    defer p.Close(io)
    c := try p.Acquire(a, io)
    PollOrders(io, &p, &orders)
    Read(&r, Orders, 2, 1, 0)
    c.Release(io)
    PollOrders(io, &p, &orders)
    Read(&r, Orders, 2, 0, 1)
    try sys.Print("pg checked out and returned\n")
}

test "Telemetry live redis checkout and release" (sys: &System) {
    url := sys.Env("MK_TELEMETRY_REDIS_URL") else return
    a := sys.arena
    io := sys.io
    r := try telemetry.PoolRegistry(a, Pools, 3)
    cache := r.Pool(Cache).Must()
    var rc := redis.DefaultPoolConfig(try redis.ParseUrl(a, url))
    rc.max_conns = 7
    p := try redis.Pool.New(sys.heap, io, &rc)
    defer p.Close(io)
    c := try p.Acquire(io)
    PollCache(io, &p, &cache)
    Read(&r, Cache, 7, 1, 0)
    c.Release(io)
    PollCache(io, &p, &cache)
    Read(&r, Cache, 7, 0, 1)
    try sys.Print("redis checked out and returned\n")
}

test "Telemetry live mssql checkout and release" (sys: &System) {
    url := sys.Env("MK_TELEMETRY_MSSQL_URL") else return
    a := sys.arena
    io := sys.io
    r := try telemetry.PoolRegistry(a, Pools, 3)
    report := r.Pool(Report).Must()
    conn := if url == "local-express" {
        mssql.LocalExpressConfig("master")
    } else {
        try mssql.ParseUrl(a, url)
    }
    var mc := mssql.DefaultPoolConfig(conn)
    mc.max_conns = 4
    p := try mssql.Pool.Open(sys.heap, a, io, &mc)
    defer p.Close(io)
    c := try p.Acquire(a, io)
    PollReport(io, &p, &report)
    Read(&r, Report, 4, 1, 0)
    c.Release(io)
    PollReport(io, &p, &report)
    Read(&r, Report, 4, 0, 1)
    try sys.Print("mssql checked out and returned\n")
}
