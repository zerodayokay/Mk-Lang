// Why: a trace ID can explain a reading without becoming a series label.
// What: the exact integer snapshot as a JSON array, with optional exemplars.
// How: use std.json for strings, emit the numbers in decimal and stream
// one series at a time without a second collection or an output arena.

import std.json

Numbers(w: mut Writer, values: []u64): WriteError!void {
    try w.Str("[")
    for i, v in values {
        if i != 0 { try w.Str(",") }
        try Print(w, "{v}", (v))
    }
    try w.Str("]")
}

JsonFields(w: mut Writer, series: Series): WriteError!void {
    try w.Str("{\"name\":")
    try json.WriteStr(w, series.name)
    try w.Str(",\"kind\":")
    try json.WriteStr(w, KindName(series.kind))
    try w.Str(",\"labels\":{")
    for i, field in series.labels {
        if i != 0 { try w.Str(",") }
        try json.WriteStr(w, field.name)
        try w.Str(":")
        try json.WriteStr(w, field.value)
    }
    try w.Str("}")
}

/// Write a UTF-8 array of series and a final newline. Histogram buckets
/// include +Inf as the last count, with no corresponding finite bound.
/// The optional exemplar contains a sampled traceparent and its value.
/// O(output bytes), no metric locks or output allocation. Caller flushes
/// the writer. On WriteError discard any partial document.
export Snapshot.WriteJson(&self, w: mut Writer): WriteError!void {
    try w.Str("[")
    for i, series in self.series {
        if i != 0 { try w.Str(",") }
        try JsonFields(w, series)
        r := &self.samples[i].reading
        match series.kind {
            .Counter { try Print(w, ",\"value\":{n}", (n: r.total)) }
            .Gauge { try Print(w, ",\"value\":{n}", (n: r.level)) }
            .Histogram(bounds) {
                try Print(
                    w,
                    ",\"count\":{count},\"sum\":{sum},\"bounds\":",
                    (count: r.count, sum: r.total),
                )
                try Numbers(w, bounds)
                try w.Str(",\"buckets\":")
                try Numbers(w, r.buckets[..bounds.Len() + 1])
                if ex := r.exemplar {
                    try w.Str(",\"exemplar\":{")
                    try Print(w, "\"value\":{v},\"traceparent\":\"", (v: ex.value))
                    _ = try ex.context.Write(w)
                    try w.Str("\"}")
                }
            }
        }
        try w.Str("}")
    }
    try w.Str("]\n")
}
