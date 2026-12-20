// Why: a slow observation is more useful with a trace that explains it.
// What: version 00 traceparent parsing, child IDs, exemplars and timers.
// How: keep only numeric IDs and flags. A histogram keeps the latest
// sampled exemplar, never a label per trace or a reference to the request.

import std.ascii
import std.time

/// A W3C traceparent value. IDs are supplied by the caller's tracer.
/// Zero IDs are invalid. This Kit does not generate IDs or sample traffic.
export struct TraceParent {
    high: u64
    low: u64
    parent: u64
    flags: u8
}

Hex(s: []u8): ?u64 {
    var n: u64 = 0
    for c in s {
        if c >= b'A' && c <= b'F' { return none }
        digit := ascii.HexValue(c) else return none
        n = (n << 4) | u64(digit)
    }
    return some(n)
}

/// Decode one unpadded version 00 field, including both nonzero IDs.
/// Return none for an invalid or unsupported field. No text is retained.
export nosuspend noalloc TraceParent.Parse(line: str): ?TraceParent {
    b := line.AsBytes()
    if b.Len() != 55 || b[0] != b'0' || b[1] != b'0' || b[2] != b'-' || b[35] != b'-' || b[52] != b'-' { return none }
    high := Hex(b[3..19]) else return none
    low := Hex(b[19..35]) else return none
    parent := Hex(b[36..52]) else return none
    bits := Hex(b[53..55]) else return none
    if (high == 0 && low == 0) || parent == 0 { return none }
    return some(TraceParent(high, low, parent, flags: Trunc[u8](bits)))
}

/// Use a new nonzero span ID for an outgoing request in the same trace.
/// Preserve the sampling bit and clear reserved bits. Reuse of the parent
/// ID or a zero-initialized context returns none.
export nosuspend noalloc TraceParent.Child(self, span: u64): ?TraceParent {
    if span == 0 || self.parent == 0 || span == self.parent { return none }
    return some(TraceParent(high: self.high, low: self.low, parent: span, flags: self.flags & 1))
}

/// Whether the caller set the sampled bit.
export nosuspend noalloc TraceParent.Sampled(self): bool {
    return self.flags & 1 != 0
}

/// Emit exactly one header value without a newline for a valid context.
/// A zero-initialized context writes nothing and returns false. The caller
/// flushes the writer. WriteError can leave a prefix.
export TraceParent.Write(&self, w: mut Writer): WriteError!bool {
    if self.parent == 0 { return false }
    try Print(w, "00-{hi:016x}{lo:016x}-{id:016x}-{bits:02x}", (
        hi: self.high, lo: self.low, id: self.parent, bits: self.flags,
    ))
    return true
}

/// The latest measurement recorded with a sampled trace for a histogram.
export struct Exemplar {
    export value: u64
    export context: TraceParent
}

/// A single observation on the same monotonic clock. Stop exactly once.
export linear view struct Timer {
    metric: &Histogram
    io: Io
    start: time.Instant
    context: ?TraceParent
}

/// Start a duration measurement in nanoseconds. Pass none without tracing.
/// The timer borrows this histogram. It stores no reference to request text.
export Histogram.Start(&self, io: Io, context: ?TraceParent): Timer from self, io {
    return Timer(metric: self, io, start: time.Now(io), context)
}

/// Record elapsed nanoseconds. A negative interval or arithmetic overflow
/// returns none and leaves the histogram and prior exemplar unchanged.
/// This consumes the timer in either case.
export Timer.Stop(self): ?u64 {
    Timer(metric, io, start, context) := self
    delta := time.Now(io).Since(start).Nanos()
    if delta < 0 { return none }
    elapsed := Cast[u64](delta)
    metric.ObserveWith(elapsed, context) else return none
    return some(elapsed)
}
