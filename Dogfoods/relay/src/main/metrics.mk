// Why: a running proxy needs observations without unbounded route labels.
// What: optional GET /metrics and GET /metrics.json and a measured handler.
// How: bind handles once, account for all exits and snapshot before writing.
// Only the two configured protocol names participate in the label set.

import std.http
import std.net
import telemetry

const ByteBuckets: []u64 = [0, 256, 1024, 4096, 16384, 65536]
const Nanos: []u64 = [100000, 1000000, 5000000, 10000000, 100000000, 1000000000]

struct Measured {
    relay: &Relay
    registry: &telemetry.Registry
    requests: telemetry.Counter
    failed: telemetry.Counter
    active: telemetry.Gauge
    sizes: telemetry.Histogram
    duration: telemetry.Histogram
}

ProtocolLabels(relay: &Relay): [2]telemetry.Label {
    return [
        telemetry.Label(name: "front", value: WireName(relay.front)),
        telemetry.Label(name: "back", value: WireName(relay.expected)),
    ]
}

Metrics(labels: []telemetry.Label): [5]telemetry.Series from labels {
    return [
        telemetry.Series(name: "relay_requests_total", kind: telemetry.Kind.Counter, labels),
        telemetry.Series(name: "relay_failures_total", kind: telemetry.Kind.Counter, labels),
        telemetry.Series(name: "relay_active", kind: telemetry.Kind.Gauge, labels),
        telemetry.Series(name: "relay_request_bytes", kind: telemetry.Kind.Histogram(bounds: ByteBuckets), labels),
        telemetry.Series(name: "relay_duration_nanoseconds", kind: telemetry.Kind.Histogram(bounds: Nanos), labels),
    ]
}

Measure(
    relay: &Relay, registry: &telemetry.Registry, labels: []telemetry.Label,
): Measured from relay, registry {
    return Measured(
        relay, registry,
        requests: registry.Counter("relay_requests_total", labels).Must(),
        failed: registry.Counter("relay_failures_total", labels).Must(),
        active: registry.Gauge("relay_active", labels).Must(),
        sizes: registry.Histogram("relay_request_bytes", labels).Must(),
        duration: registry.Histogram("relay_duration_nanoseconds", labels).Must(),
    )
}

ServeMeasured(
    sys: &System, io: Io, l: &net.Listener, opts: &http.ServerOptions, relay: &Relay,
): http.Error!void {
    labels := ProtocolLabels(relay)
    series := Metrics(labels[..])
    registry := telemetry.Registry.New(sys.arena, series[..], series.Len()) else e {
        match e {
            OutOfMemory { fail OutOfMemory }
            _ { fail http.Status(code: 500) }
        }
    }
    measured := Measure(relay, &registry, labels[..])
    try Announce(sys, relay.front, l.Port())
    try http.ServeOn(sys.heap, io, l, opts, &measured, ObservedProxy)
}

Trace(headers: []http.Header): ?telemetry.TraceParent {
    var lines := http.Values(headers, "traceparent")
    line := lines.Next() else return none
    if lines.Next().IsSome() { return none }
    return telemetry.TraceParent.Parse(line)
}

ObservedProxy(
    c: &Measured, a: &Arena, io: Io, req: &http.Request, res: mut http.Response, link: &http.Link,
): http.Error!void {
    if req.method == "GET" && (req.path == "/metrics" || req.path == "/metrics.json") {
        try Scrape(c.registry, a, res, req.path == "/metrics.json")
        return
    }
    // A metric reaching its arithmetic limit must not fail the request.
    c.requests.Add(1) else {}
    c.sizes.Observe(Cast[u64](req.body.Len())) else {}
    c.active.Add(1).Must()
    defer Leave(&c.active)
    timer := c.duration.Start(io, Trace(req.headers))
    defer ObserveTime(timer)
    Proxy(c.relay, a, io, req, res, link) else e {
        c.failed.Add(1) else {}
        fail e
    }
}

Leave(active: &telemetry.Gauge) {
    active.Add(-1).Must()
}

ObserveTime(timer: telemetry.Timer) {
    _ = timer.Stop()
}

Scrape(r: &telemetry.Registry, a: &Arena, res: mut http.Response, as_json: bool): http.Error!void {
    var cells: [5]telemetry.Sample = Zero()
    snapshot := r.Capture(mut cells).Must()
    var output := Text.New(a)
    {
        var writer := output.Writer()
        if as_json {
            try snapshot.WriteJson(mut writer)
        } else {
            try snapshot.WritePrometheus(mut writer)
        }
        try writer.Flush()
    }
    try res.Header("cache-control", "no-store")
    try res.Header(
        "content-type",
        if as_json { "application/json" } else { telemetry.PrometheusType },
    )
    try res.Body(output.Str().AsBytes())
}
