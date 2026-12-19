// Why: drivers name occupied and idle connections differently.
// What: one poll for each kind of connection pool.
// How: use one Stats call per driver. No pool object or connection
// enters the telemetry registry. Driver-specific totals stay separate.

import mssql
import pg
import redis
import telemetry

const Orders: []telemetry.Label = [telemetry.Label(name: "pool", value: "orders")]
const Report: []telemetry.Label = [telemetry.Label(name: "pool", value: "report")]
const Cache: []telemetry.Label = [telemetry.Label(name: "pool", value: "cache")]
const Pools: [][]telemetry.Label = [Orders, Report, Cache]

PollOrders(io: Io, p: &pg.Pool, gauges: &telemetry.PoolGauges) {
    s := p.Stats(io)
    gauges.Set(s.max_conns, s.active_conns, s.idle_conns, s.closed)
}

PollReport(io: Io, p: &mssql.Pool, gauges: &telemetry.PoolGauges) {
    s := p.Stats(io)
    gauges.Set(s.max_conns, s.in_use, s.idle_conns, s.closed)
}

PollCache(io: Io, p: &redis.Pool, gauges: &telemetry.PoolGauges) {
    s := p.Stats(io)
    gauges.Set(s.max_conns, s.in_use, s.idle, s.closed)
}
