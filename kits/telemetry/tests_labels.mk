// Why: an unknown series or ambiguous label set must not shift a reading.
// What: caps on labels, values, names, buckets and the number of series.
// How: change one part of a valid declaration and check its exact error.

Reject(a: &Arena, table: []Series, capacity: int, at: int, reason: Problem) {
    match Registry.New(a, table, capacity) {
        err(Invalid(index, problem)) { Assert(index == at && problem == reason) }
        _ { Assert(false) }
    }
}

test "Telemetry labels reject duplicate and disjoint metric families" (sys: &System) {
    a := sys.arena
    Reject(a, TestSeries, -1, 0, .Limit)
    Reject(a, TestSeries, MaxSeries + 1, 0, .Limit)
    Reject(a, TestSeries, 3, 3, .Limit)
    duplicate := [TestSeries[0], TestSeries[0]]
    Reject(a, duplicate[..], 2, 1, .Duplicate)
    gap := [TestSeries[0], TestSeries[2], TestSeries[1]]
    Reject(a, gap[..], 3, 2, .Family)
    var changed := [TestSeries[0], TestSeries[1]]
    changed[1].kind = .Gauge
    Reject(a, changed[..], 2, 1, .Family)
    changed[1].kind = .Counter
    changed[1].labels = NoLabels
    Reject(a, changed[..], 2, 1, .Family)
    other := [Label(name: "user", value: "slow")]
    changed[1].labels = other[..]
    Reject(a, changed[..], 2, 1, .Family)
    var bins := [TestSeries[3], TestSeries[3]]
    bins[0].labels = TestFast
    bins[1].labels = TestSlow
    bins[1].kind = .Histogram(bounds: TestCuts[..2])
    Reject(a, bins[..], 2, 1, .Family)
    cuts: [3]u64 = [0, 4, 7]
    bins[1].kind = .Histogram(bounds: cuts[..])
    Reject(a, bins[..], 2, 1, .Family)
}

test "Telemetry labels enforce names and storage sizes before publishing" (sys: &System) {
    a := sys.arena
    for name in ["", "1", "__hidden", "x.y", "a b", "xé", "x_count", "x_bucket", "x_sum"] {
        table := [Series(name, kind: .Counter, labels: TestFast)]
        Reject(a, table[..], 1, 0, .Name)
    }
    for key in ["le", "__name__", "", "a=b", "a-"] {
        bad := [Label(name: key, value: "x")]
        row := [Series(name: "_job", kind: .Gauge, labels: bad[..])]
        Reject(a, row[..], 1, 0, .Label)
    }
    dup := [TestFast[0], TestSlow[0]]
    item := [Series(name: "x", kind: .Counter, labels: dup[..])]
    Reject(a, item[..], 1, 0, .Duplicate)
    data := try a.Slice[u8](257)
    for i in 0..data.Len() { data[i] = b'a' }
    full := str.From(data[..]).Must()
    var labels := List[Label].New(a)
    for i in 0..9 {
        try labels.Push(Label(name: full[..96 - i], value: full[..256]))
    }
    key := full[..96]
    var table := [Series(name: key, kind: .Counter, labels: labels.Items()[..8])]
    {
        r := try Registry.New(a, table[..], 1)
        Assert(r.Counter(key, labels.Items()[..8]).IsSome())
        Assert(r.Counter(key, labels.Items()[1..]).IsNone())
    }
    table[0].name = full[..97]
    Reject(a, table[..], 1, 0, .Name)
    table[0].name = key
    table[0].labels = labels.Items()
    Reject(a, table[..], 1, 0, .Limit)
    long := [Label(name: key, value: full)]
    table[0].labels = long[..]
    Reject(a, table[..], 1, 0, .Limit)
}

test "Telemetry labels enforce a bounded sorted bucket list" (sys: &System) {
    var bins: [17]u64 = Zero()
    for i in 0..bins.Len() { bins[i] = Cast[u64](i) }
    for n in [0, 17] {
        table := [Series(name: "v", kind: .Histogram(bounds: bins[..n]), labels: NoLabels)]
        Reject(sys.arena, table[..], 1, 0, .Bounds)
    }
    {
        table := [Series(name: "v", kind: .Histogram(bounds: bins[..16]), labels: NoLabels)]
        r := try Registry.New(sys.arena, table[..], 1)
        h := r.Histogram("v", NoLabels).Must()
        try h.Observe(Max)
        snapshot := try r.Snapshot(sys.arena)
        match snapshot.At(0).Must().value {
            .Histogram(
                buckets,
                ..
            ) { Assert(buckets.Len() == 17 && buckets[16] == 1 && buckets[15] == 0) }
            _ { Assert(false) }
        }
    }
    for x in [0, 1] {
        bins[2] = Cast[u64](x)
        table := [Series(name: "v", kind: .Histogram(bounds: bins[..3]), labels: NoLabels)]
        Reject(sys.arena, table[..], 1, 0, .Bounds)
    }
}
