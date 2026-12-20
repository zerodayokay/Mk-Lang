// Why: a collector can run while another task updates a histogram.
// What: shared counters, gauge changes and snapshot consistency.
// How: every observation adds exactly three units to one bucket. A
// partial update would disagree with the sum or the cumulative count.

import std.sim

Record(io: Io, counter: &Counter, level: &Gauge, hist: &Histogram, steps: int) {
    for i in 0..steps {
        level.Add(1).Must()
        counter.Add(1).Must()
        if i % 8 == 0 { io.Yield().Must() }
        hist.Observe(3).Must()
        level.Add(-1).Must()
    }
}

Collect(io: Io, registry: &Registry, limit: u64, samples: int) {
    var dst: [4]Sample = Zero()
    var previous: u64 = 0
    for _ in 0..samples {
        capture := registry.Capture(mut dst).Must()
        match capture.At(3).Must().value {
            .Histogram(count, sum, buckets) {
                Assert(count >= previous && count <= limit && sum == count * 3)
                Assert(buckets[0] == 0 && buckets[1] == count)
                Assert(buckets[2] == count && buckets[3] == count)
                previous = count
            }
            _ { Assert(false) }
        }
        match capture.At(2).Must().value {
            .Gauge(level) { Assert(level >= 0 && level <= 4) }
            _ { Assert(false) }
        }
        io.Yield().Must()
    }
}

Exercise(a: &Arena, io: Io, steps: int) {
    r := Registry.New(a, TestSeries, 4).Must()
    counter := r.Counter("jobs_total", TestFast).Must()
    level := r.Gauge("active", NoLabels).Must()
    hist := r.Histogram("size", NoLabels).Must()
    limit := Cast[u64](4 * steps)
    scope tasks := io.Scope() {
        tasks.go Collect(io, &r, limit, steps / 2)
        for _ in 0..4 {
            tasks.go Record(io, &counter, &level, &hist, steps)
        }
    }
    Assert(counter.Value() == limit && level.Value() == 0)
    s := r.Snapshot(a).Must()
    match s.At(3).Must().value {
        .Histogram(count, sum, buckets) {
            Assert(count == limit && sum == limit * 3 && buckets[1] == limit)
        }
        _ { Assert(false) }
    }
}

test "Telemetry concurrent updates and snapshots agree" (sys: &System) {
    Exercise(sys.arena, sys.io, 8192)
}

test "Telemetry concurrent updates under 32 simulated schedules" (sys: &System) {
    for i in 0..32 {
        var a := try sys.arena.Sub()
        defer a.Free()
        var network := try sim.Sim.New(&a, Cast[u64](i + 1))
        defer network.Free()
        Exercise(&a, network.Io(), 16)
    }
}
