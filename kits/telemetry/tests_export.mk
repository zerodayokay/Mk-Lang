// Why: exporters must agree on counts and cannot turn IDs into labels.
// What: ordered output, escapes, precise numbers and interrupted writes.
// How: check complete wire text and stop each writer at every byte.

import std.text

const RouteLabels: []Label = [
    Label(name: "route", value: "line\n\"α\\"),
    Label(name: "path", value: ""),
]
const ExportSeries: []Series = [
    Series(name: "jobs_total", kind: .Counter, labels: TestFast),
    Series(name: "jobs_total", kind: .Counter, labels: TestSlow),
    Series(name: "active", kind: .Gauge, labels: NoLabels),
    Series(name: "size", kind: .Histogram(bounds: TestCuts), labels: RouteLabels),
]

const Scrape = """
    # TYPE jobs_total counter
    jobs_total{route="fast"} 18446744073709551615
    jobs_total{route="slow"} 0
    # TYPE active gauge
    active -10
    # TYPE size histogram
    size_bucket{route="line\\n\\"α\\\\",path="",le="0"} 1
    size_bucket{route="line\\n\\"α\\\\",path="",le="3"} 2
    size_bucket{route="line\\n\\"α\\\\",path="",le="7"} 2
    size_bucket{route="line\\n\\"α\\\\",path="",le="+Inf"} 3
    size_sum{route="line\\n\\"α\\\\",path=""} 11
    size_count{route="line\\n\\"α\\\\",path=""} 3
    """

const Report = """
    [{"name":"jobs_total","kind":"counter","labels":{"route":"fast"},"value":18446744073709551615},{"name":"jobs_total","kind":"counter","labels":{"route":"slow"},"value":0},{"name":"active","kind":"gauge","labels":{},"value":-10},{"name":"size","kind":"histogram","labels":{"route":"line\\n\\"α\\\\","path":""},"count":3,"sum":11,"bounds":[0,3,7],"buckets":[1,2,2,3],"exemplar":{"value":8,"traceparent":"00-1234567890abcdef0000000000000000-000000001234abcd-01"}}]
    """

struct Stops {
    left: int
}

WritePart(s: mut Stops, data: []u8): WriteError!void {
    if s.left < data.Len() { fail WriteError }
    s.left -= data.Len()
}

const Fails = text.Sink[Stops].New(WritePart)

RunWriter(s: &Snapshot, w: mut Writer, as_json: bool): WriteError!void {
    if as_json { try s.WriteJson(w) } else { try s.WritePrometheus(w) }
    try w.Flush()
}

test "Telemetry export writes exact decimal values and escapes labels" (sys: &System) {
    r := try Registry.New(sys.arena, ExportSeries, 4)
    all := r.Counter("jobs_total", TestFast).Must()
    try all.Add(Max)
    level := r.Gauge("active", NoLabels).Must()
    level.Set(-10)
    h := r.Histogram("size", RouteLabels).Must()
    try {
        h.ObserveWith(8, TraceParent.Parse(Parent))
        h.Observe(0)
        h.Observe(3)
    }
    snapshot := try r.Snapshot(sys.arena)
    for as_json in [false, true] {
        expected := if as_json { Report } else { Scrape }
        var target := Text.New(sys.arena)
        {
            var writer := target.Writer()
            try RunWriter(&snapshot, mut writer, as_json)
        }
        try sys.Print("{out}", (out: target.Str()))
        Assert(target.Str() == expected)
        for i in 0..expected.Len() + 1 {
            var dst := Stops(left: i)
            var scratch: [7]u8 = Zero()
            var w := (&Fails).Writer(mut dst, mut scratch)
            match RunWriter(&snapshot, mut w, as_json) {
                ok(_) { Assert(i == expected.Len()) }
                err(WriteError) { Assert(i < expected.Len()) }
            }
        }
    }
}

test "Telemetry export of an empty registry writes no sample" (sys: &System) {
    r := try Registry.New(sys.arena, TestSeries[..0], 0)
    Assert(r.Len() == 0)
    snapshot := try r.Snapshot(sys.arena)
    var target := Text.New(sys.arena)
    {
        var writer := target.Writer()
        try RunWriter(&snapshot, mut writer, false)
        try RunWriter(&snapshot, mut writer, true)
    }
    Assert(target.Str() == "[]\n")
}
