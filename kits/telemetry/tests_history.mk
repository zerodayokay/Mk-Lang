// Why: snapshots may be read several times between updates.
// What: model labelled counters, a signed gauge, exact bucket counts and
// reuse. Every input reaches a final comparison including an empty one.
// How: one byte selects an update. Count every matching upper bound in
// the model, independently of the Kit's single bucket and prefix sums.

import std.testing

struct Expected {
    fast: u64
    slow: u64
    level: i64
    counts: [4]u64
    sum: u64
}

Expected.Check(&self, r: &Registry) {
    var dst: [4]Sample = Zero()
    s := r.Capture(mut dst).Must()
    Assert(s.Len() == 4)
    match s.At(0).Must().value {
        .Counter(total) { Assert(total == self.fast) }
        _ { Assert(false) }
    }
    match s.At(1).Must().value {
        .Counter(total) { Assert(total == self.slow) }
        _ { Assert(false) }
    }
    match s.At(2).Must().value {
        .Gauge(level) { Assert(level == self.level) }
        _ { Assert(false) }
    }
    match s.At(3).Must().value {
        .Histogram(count, sum, buckets) {
            Assert(sum == self.sum && count == self.counts[3])
            Assert(buckets.Len() == 4)
            for i, n in self.counts { Assert(buckets[i] == n) }
        }
        _ { Assert(false) }
    }
}

History(sys: &System, data: []u8) {
    r := Registry.New(sys.arena, TestSeries, 4).Must()
    fast := r.Counter("jobs_total", TestFast).Must()
    slow := r.Counter("jobs_total", TestSlow).Must()
    level := r.Gauge("active", NoLabels).Must()
    h := r.Histogram("size", NoLabels).Must()
    var model: Expected = Zero()
    for i, c in data {
        if i == 512 { break }
        n := u64(c & 31)
        change := i64(c & 31) - 16
        match c >> 5 {
            0 {
                model.fast += n
                fast.Add(n).Must()
            }
            1 {
                model.slow += n
                slow.Add(n).Must()
            }
            2 {
                model.level = change
                level.Set(change)
            }
            3 {
                model.level += change
                level.Add(change).Must()
            }
            4 { model.Check(&r) }
            _ {
                for j, bound in TestCuts {
                    if n <= bound { model.counts[j] += 1 }
                }
                model.counts[3] += 1
                model.sum += n
                h.Observe(n).Must()
            }
        }
    }
    model.Check(&r)
}

test "fuzz_telemetry_readings" (sys: &System) {
    testing.FuzzSys(sys, History)
}
