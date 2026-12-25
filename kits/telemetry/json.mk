// Why: a trace ID can explain a reading without becoming a series label.
// What: the exact integer snapshot as a JSON array, with optional exemplars.
// How: use std.json for strings, emit the numbers in decimal and stream
// one series at a time without a second collection or an output arena.

import std.json

Numbers(w: mut Writer, values: []u64): WriteError!void {
    try w.Str("[")
    for i, v in values {
        if i != 0 { try w.Str(",") }
        try Print(w, "{v}")
    }
    try w.Str("]")
}

JsonFields(w: mut Writer, series: Series): WriteError!void {
    try {
        w.Str("{\"name\":")
        json.WriteStr(w, series.name)
        w.Str(",\"kind\":")
        json.WriteStr(w, KindName(series.kind))
        w.Str(",\"labels\":{")
    }
    for i, field in series.labels {
        if i != 0 { try w.Str(",") }
        try {
            json.WriteStr(w, field.name)
            w.Str(":")
            json.WriteStr(w, field.value)
        }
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
            .Counter { try Print(w, ",\"value\":{r.total}") }
            .Gauge { try Print(w, ",\"value\":{r.level}") }
            .Histogram(bounds) {
                try {
                    Print(w, ",\"count\":{r.count},\"sum\":{r.total},\"bounds\":")
                    Numbers(w, bounds)
                    w.Str(",\"buckets\":")
                    Numbers(w, r.buckets[..bounds.Len() + 1])
                }
                if ex := r.exemplar {
                    try {
                        w.Str(",\"exemplar\":{")
                        Print(w, "\"value\":{ex.value},\"traceparent\":\"")
                        _ = ex.context.Write(w)
                        w.Str("\"}")
                    }
                }
            }
        }
        try w.Str("}")
    }
    try w.Str("]\n")
}
