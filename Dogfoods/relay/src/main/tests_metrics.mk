// Why: a scrape is local traffic and must never change the next reading.
// What: opt-in routing, exact byte counts and sampled trace propagation.
// How: forward a real HTTP/2 request to a loopback HTTP/1 origin, then
// read both representations through the same client connection.

import std.http
import std.net
import std.quic
import std.time
import std.tls
import std.url
import telemetry

const RequestTrace = "00-0864a92ac1556cfe0000000000000000-fffffffffffffffe-01"

test "Relay metrics routes require an explicit serve option" {
    plain := ["serve", "h1", "h1", "0", "8091"]
    enabled := ["serve", "h1", "h1", "0", "8091", "--metrics"]
    tls := ["serve", "h3", "h2", "0", "8091", "fixtures", "--metrics"]
    missing := ["serve", "h3", "h2", "0", "8091", "--metrics"]
    twice := ["serve", "h1", "h1", "0", "8091", "--metrics", "--metrics"]
    origin := ["origin", "h1", "8091", "--metrics"]
    Assert(!ParseEndpoint(plain[..]).Must().metrics)
    Assert(ParseEndpoint(enabled[..]).Must().metrics)
    both := ParseEndpoint(tls[..]).Must()
    Assert(both.metrics && both.tls_dir == "fixtures")
    Assert(ParseEndpoint(missing[..]).IsNone())
    Assert(ParseEndpoint(twice[..]).IsNone())
    Assert(ParseEndpoint(origin[..]).IsNone())
}

test "Relay metrics skip invalid and repeated trace contexts" {
    lines := [
        http.Header(name: "Traceparent", value: RequestTrace),
        http.Header(name: "traceparent", value: "unknown"),
    ]
    Assert(Trace(lines[..1]).Must().Sampled())
    Assert(Trace(lines[..0]).IsNone())
    Assert(Trace(lines[..]).IsNone())
    Assert(Trace(lines[1..]).IsNone())
}

ReadMetrics(
    a: &Arena,
    io: Io,
    c: &http.Client,
    base: str,
    path: str,
    media: str,
): http.Error|url.Error!str from a {
    full := try a.Fmt("{base}{path}", (base, path))
    dest := try url.Parse(a, full, none)
    headers: [0]http.Header = []
    request := http.ClientRequest(method: "GET", url: &dest, headers: headers[..], body: b"")
    reply := try c.Fetch(a, io, &request)
    Assert(reply.status == 200 && HasField(reply.headers, "content-type", media))
    Assert(HasField(reply.headers, "cache-control", "no-store"))
    return str.From(reply.body).Must()
}

test "Relay metrics snapshot borrows no request bytes and excludes scrapes" (sys: &System) {
    io := sys.io
    a := sys.arena
    ingress := try net.Listen(io, "127.0.0.1:0")
    defer ingress.Close()
    backend := try net.Listen(io, "127.0.0.1:0")
    defer backend.Close()
    front := http.HttpVersion.Http2
    back := http.HttpVersion.Http11
    config := tls.DefaultConfig
    q := quic.DefaultConfig
    front_opts := ServeSettings(front, &config, &q)
    back_opts := ServeSettings(back, &config, &q)
    front_base := try Base(a, front, ingress.Port())
    back_base := try Base(a, back, backend.Port())
    upstream := http.Client.New(sys.heap, ClientSettings(back, &q))
    defer upstream.Close()
    client := http.Client.New(sys.heap, ClientSettings(front, &q))
    defer client.Close()
    relay := NewRelay(&upstream, back_base, front, back, false)
    labels := ProtocolLabels(&relay)
    series := Metrics(labels[..])
    registry := try telemetry.Registry.New(a, series[..], 5)
    measured := Measure(&relay, &registry, labels[..])
    scope network := io.Scope() {
        defer network.Cancel()
        network.CancelAfter(time.Seconds(10))
        network.go Serve(sys.heap, io, &backend, &back_opts, &OriginApp, Echo)
        network.go Serve(sys.heap, io, &ingress, &front_opts, &measured, ObservedProxy)
        {
            var scratch := try a.Sub()
            defer scratch.Free()
            target := try scratch.Fmt("{front_base}/echo", (front_base))
            dest := try url.Parse(&scratch, target, none)
            headers := [http.Header(name: "traceparent", value: RequestTrace)]
            req := http.ClientRequest(
                method: "POST",
                url: &dest,
                headers: headers[..],
                body: b"abc",
            )
            reply := try client.Fetch(&scratch, io, &req)
            Assert(reply.status == 200 && reply.body.Len() == 3)
        }
        plain := try ReadMetrics(a, io, &client, front_base, "/metrics", telemetry.PrometheusType)
        Assert(plain.Find("relay_requests_total{front=\"h2\",back=\"h1\"} 1\n").IsSome())
        Assert(plain.Find("relay_request_bytes_sum{front=\"h2\",back=\"h1\"} 3\n").IsSome())
        Assert(plain.Find("relay_active{front=\"h2\",back=\"h1\"} 0\n").IsSome())
        Assert(plain.Find(RequestTrace).IsNone())
        exact := try ReadMetrics(a, io, &client, front_base, "/metrics.json", "application/json")
        Assert(exact.Find(RequestTrace).IsSome())
        Assert(measured.requests.Value() == 1 && measured.failed.Value() == 0)
        Assert(measured.active.Value() == 0 && relay.seen.Load() == 1)
    }
}
