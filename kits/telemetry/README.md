# telemetry

Bounded service metrics, fixed-bucket histograms, sampled trace references and Prometheus and JSON snapshots.

Run `mk install --kit telemetry` or add `pkg.Dep(name: "telemetry", kit: "telemetry")` to your package. The Kit is pure Mk. The application owns the arena, chooses the series and supplies a writer. There is no running collector, network listener or dependency on a database driver.

## Count requests

The [offline client](../../tests/programs/kit_telemetry/tests_client.mk) declares one label set and holds a counter for repeated use. The array for the report can be reused after the last reader finishes.

```mk
import telemetry
import std.text

test "Telemetry client exports a fixed request counter" (sys: &System) {
    route := [telemetry.Label(name: "route", value: "orders")]
    table := [telemetry.Series(
        name: "requests_total",
        kind: telemetry.Kind.Counter,
        labels: route[..],
    )]
    registry := try telemetry.Registry.New(sys.arena, table[..], 1)
    calls := registry.Counter("requests_total", route[..]).Must()
    try calls.Add(2)

    var buffer: [1]telemetry.Sample = Zero()
    snapshot := try registry.Capture(mut buffer)
    var bytes: [128]u8 = Zero()
    var target := text.Capped.New(mut bytes)
    var out := target.Writer()
    try snapshot.WritePrometheus(mut out)
    try out.Flush()
    Assert(target.Dropped() == 0)
    Assert(str.From(target.Bytes()).Must().EndsWith("requests_total{route=\"orders\"} 2\n"))
}
```

## Choose the label budget

`Registry.New(a, series, capacity)` validates the complete table before allocating one cell per declared series. Its size is fixed. A miss never creates a new entry. Resolve `Counter`, `Gauge` and `Histogram` handles during setup and share references with workers. Lookups take O(series) time, allocate nothing and return `none` for the wrong kind or an unknown name or label set. `Len()` is the number of declared series.

| Input | Requirement |
| --- | --- |
| Capacity | 0 to 4,096 series including each distinct combination of label values |
| Metric and label names | 1 to 96 ASCII bytes. Start with a letter or underscore. Subsequent digits are allowed. A double leading underscore is reserved. |
| Metric names | Reserve the suffixes `_bucket`, `_sum` and `_count` for generated histogram samples. |
| Labels | At most eight per series, each value at most 256 UTF-8 bytes. The key `le` is reserved. Use `NoLabels` for none. |
| Families | Declare all series with the same metric name together. Give them the same kind, bounds and label keys in the same order. Look up labels in that order. |
| Histogram bounds | 1 to `MaxBounds` (16) strictly increasing unsigned integers. The last overflow bucket is implicit. |

Prefer finite operation names, routes and pool identifiers. Keep request paths, arbitrary user values and trace IDs out of the label set. For example, three endpoints with two declared methods each need six series for a request counter.

Setup takes O(series squared) time for duplicate and schema checks with bounded field sizes. Storage is O(series). `Invalid(index, problem)` reports the first affected position using a zero-based index. Problems are `Limit`, `Name`, `Label`, `Bounds`, `Duplicate` and `Family`. An invalid capacity reports index zero. Insufficient arena space gives `OutOfMemory`. As with other arena operations, release or reset the arena when done. The registry borrows the declaration table and its text, label slices and bounds. Handles keep the registry alive.

## Update a series

- `Counter.Add(n)` adds an unsigned amount. `Counter.Value()` reads the current total.
- `Gauge.Set(n)` replaces a signed level. `Gauge.Add(delta)` adjusts it and `Gauge.Value()` reads it.
- `Histogram.Observe(n)` accepts a nonnegative integer in a unit chosen by the caller. Equality belongs to the bucket ending at that bound. The count, sum and bucket change together.
- `Histogram.ObserveWith(n, context)` also records the latest sampled measurement as an exemplar. A missing or unsampled context leaves the earlier exemplar intact.

Checked additions return `Overflow` without changing any field. Each operation holds one per-series spin lock for constant work. A histogram scans its bounds before entering the lock. Updates make no allocator or writer calls. They can spin under contention. The Kit uses the compiler's `noalloc` and `nosuspend` guarantees on lookups. For updates through the lock, the backing allocator tests check the runtime behavior.

## Read and export a snapshot

`Registry.Capture(mut buffer)` copies one reading at a time into caller storage in declaration order. Fewer than `Len()` slots gives `Short(need)` and leaves the buffer unchanged. `Registry.Snapshot(a)` allocates that storage in an arena, returning `OutOfMemory` on failure. Both take O(series plus buckets) time. Each reading is consistent. Two series can reflect different instants during concurrent updates.

`Snapshot.Len()` and `At(i)` take constant time. The latter returns `none` for an invalid index, otherwise the series and a `Value` with the counter total, gauge level or histogram count, sum and **cumulative** buckets. The final bucket includes every observation. Reading a captured value cannot change the registry. Keep the registry and sample buffer alive until the last use of their borrowed data.

Both writers stream O(output bytes) without holding any locks. Use a buffered writer, then flush it yourself. A `WriteError` can leave a prefix. Retry the same snapshot with a fresh destination.

- `WritePrometheus(mut writer)` emits [Prometheus text 0.0.4](https://prometheus.io/docs/instrumenting/exposition_formats/) with one type line per family and a final `le="+Inf"` bucket for histograms. Send `PrometheusType` as the content type. The numeric text is decimal. Collectors that store floating-point values may round large integers.
- `WriteJson(mut writer)` emits an array followed by a newline. Each object has `name`, `kind` and `labels`. Counters and gauges add `value`. Histograms add `bounds`, `buckets`, `sum`, `count` and an optional `exemplar` with `value` and `traceparent`. Use an integer-preserving JSON reader when exact values matter.

[Relay](../../Dogfoods/relay/README.md#read-a-running-proxys-metrics) serves both formats behind an explicit option.

## Relate a measurement to a trace

`TraceParent.Parse(line)` accepts one unpadded version 00 [W3C traceparent](https://www.w3.org/TR/trace-context/) field. It returns `none` for other versions, bad separators, non-lowercase hexadecimal syntax or a zero trace ID or parent ID. Parsing retains only the numeric IDs and flags. `Sampled()` reads bit zero. `Child(span)` uses your tracer's new 64-bit span ID and preserves the sampling decision. It clears reserved flags and rejects zero or the current parent ID. It cannot check global uniqueness.

`TraceParent.Write(mut writer)` writes the header value without a newline. It returns false without writing for a zero-initialized context. A writer error can leave a prefix. The Kit does not generate IDs, choose a sampling policy or propagate `tracestate`.

For a nanosecond histogram, call `h.Start(io, context)` and consume the returned linear timer exactly once with `timer.Stop()`. Use `none` without a trace. Both reads use the same monotonic clock. Stop returns elapsed nanoseconds or `none` on a negative interval or overflow. Use a helper in a `defer` when recording all exits. `Snapshot.Exemplar(i)` returns the most recent sampled observation or `none`. Only the JSON exporter includes these identifiers.

## Monitor database pools

`PoolRegistry(a, pools, capacity)` takes a slice of label sets and a limit of up to 1,024 pools. It builds four series per pool in the arena and borrows the labels. It has the same validation and allocation errors as `Registry.New`. `Registry.Pool(labels)` resolves all four gauges once or returns `none`. Call `Set(capacity, active, idle, closed)` on that handle with values from a single driver poll. Each gauge update is independent.

The [pool client](../../tests/programs/telemetry_pools/pools.mk) maps `pg.PoolStats.active_conns`, `mssql.PoolStats.in_use` and `redis.PoolStats.in_use` to `db_pool_in_use`. The other gauges are `db_pool_max_connections`, `db_pool_idle` and `db_pool_closed` (0 or 1). Lifetime counts remain driver-specific. The registry holds no leases or credentials.

From the repository root run `mk test --run "Telemetry pools" tests/programs/telemetry_pools` to poll all three pools offline. The optional checkout tests use `MK_TELEMETRY_PG_URL`, `MK_TELEMETRY_REDIS_URL` or `MK_TELEMETRY_MSSQL_URL` with `--run "Telemetry live"`. For Windows SQL Server Express, set the last variable to `local-express`. An unset variable skips the connection in that test. A live run prints a separate confirmation after checkout and release.
