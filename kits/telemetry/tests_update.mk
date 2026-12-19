// Why: arithmetic at a counter limit must not change a partial reading.
// What: valid declarations, handle lookup, boundary updates and snapshot reuse.
// How: compare each bucket with an independent inclusive count and inspect
// both sides of an update while keeping an earlier snapshot alive.

const TestCuts: []u64 = [0, 3, 7]
const TestFast: []Label = [Label(name: "route", value: "fast")]
const TestSlow: []Label = [Label(name: "route", value: "slow")]
const TestSeries: []Series = [
    Series(name: "jobs_total", kind: Kind.Counter, labels: TestFast),
    Series(name: "jobs_total", kind: Kind.Counter, labels: TestSlow),
    Series(name: "active", kind: Kind.Gauge, labels: NoLabels),
    Series(name: "size", kind: Kind.Histogram(bounds: TestCuts), labels: NoLabels),
]

test "Telemetry resolves fixed labels and updates one counter at a time" (sys: &System) {
    r := try Registry.New(sys.arena, TestSeries, 4)
    fast := r.Counter("jobs_total", TestFast).Must()
    slow := r.Counter("jobs_total", TestSlow).Must()
    Assert(r.Len() == 4 && r.Gauge("jobs_total", TestFast).IsNone())
    Assert(r.Counter("jobs_total", NoLabels).IsNone())
    Assert(r.Histogram("jobs_total", TestFast).IsNone())
    try fast.Add(1)
    try slow.Add(4)
    var data: [4]Sample = Zero()
    match r.Capture(mut data[..3]) {
        err(Short(need)) { Assert(need == 4) }
        _ { Assert(false) }
    }
    old := try r.Capture(mut data)
    try fast.Add(Max - 1)
    match fast.Add(1) {
        err(Overflow) {}
        _ { Assert(false) }
    }
    Assert(fast.Value() == Max && slow.Value() == 4)
    Assert(old.Len() == 4 && old.At(-1).IsNone() && old.At(4).IsNone())
    first := old.At(0).Must()
    Assert(first.series.name == "jobs_total" && first.series.labels[0].value == "fast")
    match first.value {
        .Counter(total) { Assert(total == 1) }
        _ { Assert(false) }
    }
    current := try r.Capture(mut data)
    match current.At(0).Must().value {
        .Counter(total) { Assert(total == Max) }
        _ { Assert(false) }
    }
}

test "Telemetry gauges reject both signed overflows" (sys: &System) {
    r := try Registry.New(sys.arena, TestSeries, 4)
    active := r.Gauge("active", NoLabels).Must()
    try active.Add(-9223372036854775808)
    match active.Add(-1) {
        err(Overflow) {}
        _ { Assert(false) }
    }
    Assert(active.Value() == -9223372036854775808)
    active.Set(9223372036854775807)
    match active.Add(1) {
        err(Overflow) {}
        _ { Assert(false) }
    }
    try active.Add(-9223372036854775808)
    Assert(active.Value() == -1)
    current := try r.Snapshot(sys.arena)
    match current.At(2).Must().value {
        .Gauge(level) { Assert(level == -1) }
        _ { Assert(false) }
    }
}

test "Telemetry histogram counts inclusive bounds and rejects a sum overflow" (sys: &System) {
    r := try Registry.New(sys.arena, TestSeries, 4)
    size := r.Histogram("size", NoLabels).Must()
    var data: [4]Sample = Zero()
    var expected: u64 = 0
    for i in 0..257 {
        capture := try r.Capture(mut data)
        match capture.At(3).Must().value {
            .Histogram(count, sum, buckets) {
                Assert(sum == expected && count == Cast[u64](i))
                Assert(buckets.Len() == 4 && buckets[3] == count)
                for j, limit in TestCuts {
                    var n: u64 = 0
                    for k in 0..i {
                        if Cast[u64](k % 11) <= limit { n += 1 }
                    }
                    Assert(buckets[j] == n)
                }
            }
            _ { Assert(false) }
        }
        try size.Observe(Cast[u64](i % 11))
        expected += Cast[u64](i % 11)
    }
    try size.Observe(Max - expected)
    match size.Observe(1) {
        err(Overflow) {}
        _ { Assert(false) }
    }
    s := try r.Capture(mut data)
    match s.At(3).Must().value {
        .Histogram(count, sum, buckets) {
            Assert(count == 258 && sum == Max && buckets[3] == 258)
        }
        _ { Assert(false) }
    }
}
