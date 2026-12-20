// Why: every update must be consistent with the values seen by an exporter.
// What: readings and handles for three kinds of series.
// How: serialize arithmetic on one cell, never hold it across I/O or a
// second lock. Histogram counts are per bucket until the snapshot.

import std.atomic

const Max: u64 = 0xffff_ffff_ffff_ffff

/// An update could not fit. The previous reading is unchanged.
export error Overflow

struct Reading {
    total: u64
    level: i64
    count: u64
    buckets: [MaxBounds + 1]u64
    exemplar: ?Exemplar
}

/// A shared handle to an unsigned, monotonically increasing value.
export view struct Counter {
    cell: &atomic.Spin[Reading]
}

/// A shared handle to a signed value.
export view struct Gauge {
    cell: &atomic.Spin[Reading]
}

/// A shared handle to nonnegative measurements in caller-chosen units.
export view struct Histogram {
    cell: &atomic.Spin[Reading]
    bounds: []u64
}

/// Resolve the exact series once. Return none on unknown labels or wrong
/// kind. O(series), no allocation. The handle borrows only this registry.
export noalloc nosuspend Registry.Counter(&self, name: str, labels: []Label): ?Counter from self {
    i := self.Find(name, labels) else return none
    return match self.series[i].kind {
        .Counter { some(Counter(cell: &self.cells[i])) }
        _ { none }
    }
}

/// As Counter for a gauge. O(series), no allocation.
export noalloc nosuspend Registry.Gauge(&self, name: str, labels: []Label): ?Gauge from self {
    i := self.Find(name, labels) else return none
    return match self.series[i].kind {
        .Gauge { some(Gauge(cell: &self.cells[i])) }
        _ { none }
    }
}

/// As Counter for a histogram. O(series), no allocation.
export noalloc nosuspend Registry.Histogram(
    &self,
    name: str,
    labels: []Label,
): ?Histogram from self {
    i := self.Find(name, labels) else return none
    return match self.series[i].kind {
        .Histogram(bounds) { some(Histogram(cell: &self.cells[i], bounds)) }
        _ { none }
    }
}

/// Increase the counter atomically. O(1) work under one short lock.
export Counter.Add(&self, amount: u64): Overflow!void {
    var g := self.cell.Lock()
    defer g.Unlock()
    r := g.Mut()
    if amount > Max - r.total { fail Overflow }
    r.total += amount
}

/// Read the current count under the same lock as Add.
export Counter.Value(&self): u64 {
    g := self.cell.Lock()
    defer g.Unlock()
    return g.Ref().total
}

/// Set the gauge. O(1) work under one short lock.
export Gauge.Set(&self, value: i64) {
    var g := self.cell.Lock()
    g.Mut().level = value
    g.Unlock()
}

/// Read the current gauge under the same lock as Set.
export Gauge.Value(&self): i64 {
    g := self.cell.Lock()
    defer g.Unlock()
    return g.Ref().level
}

/// Change the level with checked arithmetic. O(1) work under one short lock.
export Gauge.Add(&self, change: i64): Overflow!void {
    var g := self.cell.Lock()
    defer g.Unlock()
    r := g.Mut()
    if change > 0 && r.level > 9223372036854775807 - change ||
        change < 0 && r.level < -9223372036854775808 - change { fail Overflow }
    r.level += change
}

/// Count a measurement in the first inclusive bucket that fits, or +Inf.
/// Update the count, bucket and sum together. O(bounds) comparisons
/// before the lock, O(1) work while holding it.
export Histogram.Observe(&self, value: u64): Overflow!void {
    try self.ObserveWith(value, none)
}

/// Also replace the latest exemplar when the context is sampled. Updates
/// without tracing leave the previous exemplar intact. Same cost as Observe.
export Histogram.ObserveWith(&self, value: u64, context: ?TraceParent): Overflow!void {
    var bucket := 0
    for bucket < self.bounds.Len() && value > self.bounds[bucket] { bucket += 1 }
    var g := self.cell.Lock()
    defer g.Unlock()
    r := g.Mut()
    if value > Max - r.total || r.count == Max { fail Overflow }
    r.total += value
    r.count += 1
    r.buckets[bucket] += 1
    if t := context {
        if t.Sampled() { r.exemplar = some(Exemplar(value, context: t)) }
    }
}
