// Why: many services already scrape the Prometheus text format.
// What: a 0.0.4 exporter over a completed telemetry snapshot.
// How: emit each family in declaration order. Share the label writer
// between ordinary samples and the cumulative buckets, including +Inf.

/// Content type to send with WritePrometheus.
export const PrometheusType = "text/plain; version=0.0.4; charset=utf-8"

KindName(k: Kind): str {
    return match k {
        .Counter { "counter" }
        .Gauge { "gauge" }
        .Histogram(..) { "histogram" }
    }
}

Quoted(w: mut Writer, value: str): WriteError!void {
    try w.Str("\"")
    bytes := value.AsBytes()
    var start := 0
    for i, c in bytes {
        escaped := match c {
            b'"' { "\\\"" }
            b'\\' { "\\\\" }
            b'\n' { "\\n" }
            _ { "" }
        }
        if escaped == "" { continue }
        try w.Bytes(bytes[start..i])
        try w.Str(escaped)
        start = i + 1
    }
    try w.Bytes(bytes[start..])
    try w.Str("\"")
}

SampleName(
    w: mut Writer, series: Series, suffix: str, bucket: bool, upper: ?u64,
): WriteError!void {
    try w.Str(series.name)
    try w.Str(suffix)
    if series.labels.Len() != 0 || bucket {
        try w.Str("{")
        for i, label in series.labels {
            if i != 0 { try w.Str(",") }
            try {
                w.Str(label.name)
                w.Str("=")
                Quoted(w, label.value)
            }
        }
        if bucket {
            if series.labels.Len() != 0 { try w.Str(",") }
            try w.Str("le=\"")
            if n := upper {
                try Print(w, "{n}")
            } else {
                try w.Str("+Inf")
            }
            try w.Str("\"")
        }
        try w.Str("}")
    }
    try w.Str(" ")
}

Unsigned(w: mut Writer, series: Series, suffix: str, n: u64): WriteError!void {
    try SampleName(w, series, suffix, false, none)
    try Print(w, "{n}\n")
}

/// Write Prometheus text, version 0.0.4. Histogram buckets are cumulative.
/// Exemplar IDs stay out of the label set. This takes no metric locks and
/// allocates no output buffer. O(output bytes). Flush w after success.
/// WriteError may leave a prefix. Retry the snapshot with a fresh writer.
export Snapshot.WritePrometheus(&self, w: mut Writer): WriteError!void {
    var last := ""
    for i, series in self.series {
        if series.name != last {
            last = series.name
            try Print(w, "# TYPE {last} {kind}\n", (kind: KindName(series.kind)))
        }
        r := &self.samples[i].reading
        match series.kind {
            .Counter { try Unsigned(w, series, "", r.total) }
            .Gauge {
                try SampleName(w, series, "", false, none)
                try Print(w, "{r.level}\n")
            }
            .Histogram(bounds) {
                for j in 0..bounds.Len() + 1 {
                    upper := if j < bounds.Len() { some(bounds[j]) } else { none }
                    try SampleName(w, series, "_bucket", true, upper)
                    try Print(w, "{n}\n", (n: r.buckets[j]))
                }
                try Unsigned(w, series, "_sum", r.total)
                try Unsigned(w, series, "_count", r.count)
            }
        }
    }
}
