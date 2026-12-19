// Why: a blocked writer must never hold a metric lock.
// What: immutable samples in an arena or a caller-supplied slice.
// How: copy one reading at a time, then form cumulative bucket counts
// after releasing its lock. Schema text stays in the original declarations.

/// Storage for one captured series. Obtain values through Snapshot.At.
export struct Sample {
    reading: Reading
}

/// Too few sample slots. The destination remains unchanged.
export error Short(need: int)

/// A view of the captured data. Updates to the registry cannot change
/// it. The individual series are consistent, each at its own instant.
export view struct Snapshot {
    series: []Series
    samples: []Sample
}

/// A single observation of one series. Counter is a counter reading,
/// Gauge is a signed level and Histogram carries cumulative counts
/// including the last +Inf bucket. The sum uses the observation unit.
export enum Value {
    Counter(total: u64)
    Gauge(level: i64)
    Histogram(count: u64, sum: u64, buckets: []u64)
}

/// Capture each cell into caller storage in declaration order. O(series
/// plus buckets), no allocation. Only a fixed-size copy takes place while
/// holding a cell lock. Use at least Len slots. Reuse them after the last
/// reader of the snapshot has finished.
export Registry.Capture(&self, dst: mut []Sample): Short!Snapshot from self, dst {
    n := self.Len()
    if dst.Len() < n { fail Short(need: n) }
    for i, item in self.series {
        guard := self.cells[i].Lock()
        var r := *guard.Ref()
        guard.Unlock()
        match item.kind {
            .Histogram(bounds) {
                for j in 0..bounds.Len() { r.buckets[j + 1] += r.buckets[j] }
            }
            _ {}
        }
        dst[i] = Sample(reading: r)
    }
    return Snapshot(series: self.series, samples: dst[..n])
}

/// Allocate exactly Len sample slots in a and capture the registry. The
/// snapshot borrows this registry and a. O(series plus buckets) time.
export Registry.Snapshot(&self, a: &Arena): OutOfMemory!Snapshot from self, a {
    data := try a.Slice[Sample](self.Len())
    return self.Capture(data).Must()
}

/// The number of series captured. O(1).
export noalloc nosuspend Snapshot.Len(&self): int {
    return self.series.Len()
}

/// Read the series and its value at i, or none outside the snapshot.
/// Returned strings, bounds and counts borrow this snapshot. O(1).
export noalloc nosuspend Snapshot.At(&self, i: int): ?(series: Series, value: Value) from self {
    if i < 0 || i >= self.Len() { return none }
    series := self.series[i]
    r := &self.samples[i].reading
    value := match series.kind {
        .Counter { Value.Counter(total: r.total) }
        .Gauge { Value.Gauge(level: r.level) }
        .Histogram(bounds) {
            Value.Histogram(count: r.count, sum: r.total, buckets: r.buckets[..bounds.Len() + 1])
        }
    }
    return some((series, value))
}

/// The sampled exemplar captured with a histogram. Returns none for an
/// unknown index, a different metric type or no sampled observation.
export noalloc nosuspend Snapshot.Exemplar(&self, i: int): ?Exemplar {
    if i < 0 || i >= self.Len() { return none }
    return self.samples[i].reading.exemplar
}
