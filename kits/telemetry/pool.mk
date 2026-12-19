// Why: SQL and Redis pools report comparable levels and different totals.
// What: four gauges for a declared label set per pool.
// How: take values from one Stats call. The collecting application maps
// driver names and keeps driver-specific lifetime counters separately.

const PoolNames: []str = [
    "db_pool_max_connections",
    "db_pool_in_use",
    "db_pool_idle",
    "db_pool_closed",
]

/// Borrowed handles for one pool. The Kit never acquires, returns or holds
/// a connection. Share this handle with the caller responsible for polling.
export view struct PoolGauges {
    capacity: Gauge
    active: Gauge
    idle: Gauge
    closed: Gauge
}

/// Declare four gauges for each distinct label set. Each pool uses the
/// same ordered label keys. Store the declarations and readings in a.
/// At most 1024 pools. See Registry.New for validation and setup costs.
export PoolRegistry(
    a: &Arena, pools: [][]Label, capacity: int,
): Invalid|OutOfMemory!Registry from a, pools *pools into a {
    if capacity < 0 || capacity > MaxSeries / PoolNames.Len() {
        fail Invalid(index: 0, problem: Problem.Limit)
    }
    if pools.Len() > capacity { fail Invalid(index: capacity, problem: Problem.Limit) }
    var series := List[Series].New(a)
    try series.Reserve(pools.Len() * PoolNames.Len())
    for name in PoolNames {
        for labels in pools {
            try series.Push(Series(name, kind: Kind.Gauge, labels))
        }
    }
    return try Registry.New(a, series.Done()[..], capacity * PoolNames.Len())
}

/// Resolve the four declared gauges once, or none for an unknown pool.
/// No allocation. O(series) time.
export noalloc nosuspend Registry.Pool(&self, labels: []Label): ?PoolGauges from self {
    capacity := self.Gauge(PoolNames[0], labels) else return none
    active := self.Gauge(PoolNames[1], labels) else return none
    idle := self.Gauge(PoolNames[2], labels) else return none
    closed := self.Gauge(PoolNames[3], labels) else return none
    return some(PoolGauges(capacity, active, idle, closed))
}

/// Publish the latest levels, with 1 for closed and 0 for open. No
/// allocation. Four O(1) updates. Like the driver's own reads they are
/// independent, so a concurrent capture can see part of a poll.
export PoolGauges.Set(&self, capacity: int, active: int, idle: int, closed: bool) {
    self.capacity.Set(i64(capacity))
    self.active.Set(i64(active))
    self.idle.Set(i64(idle))
    self.closed.Set(if closed { 1 } else { 0 })
}
