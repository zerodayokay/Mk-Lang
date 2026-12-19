// Why: metric declarations and captured samples need a public caller.
// What: a counter and report in caller-held storage.
// How: look up the counter once, capture and write without a runtime service.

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
