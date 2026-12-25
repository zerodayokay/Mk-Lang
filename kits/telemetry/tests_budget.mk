// Why: the series budget is a bound on resident state, even under churn.
// What: refusal at startup, recovery, release and steady-state requests.
// How: measure the same operation with each possible allocation refused,
// then allow only the requests needed to construct the registry.

import std.mem
import std.testing

Build(a: &Arena, capacity: int): OutOfMemory![]Series from a {
    var list := List[Series].New(a)
    try list.Reserve(capacity)
    for i in 0..capacity {
        var labels := List[Label].New(a)
        try labels.Push(Label(name: "queue", value: try a.Fmt("q{i}")))
        try list.Push(Series(name: "work_total", kind: .Counter, labels: labels.Done()[..]))
    }
    return list.Done()[..]
}

Construct(alloc: &Alloc, items: []Series, loops: int): OutOfMemory|Invalid!void {
    var a := try Arena.NewIn(alloc)
    defer a.Free()
    r := try Registry.New(&a, items, items.Len())
    last := r.Counter("work_total", items[items.Len() - 1].labels).Must()
    var storage: [128]Sample = Zero()
    for i in 0..loops {
        last.Add(1).Must()
        if i % 256 == 0 {
            snapshot := r.Capture(mut storage).Must()
            Assert(snapshot.Len() == items.Len())
            Assert(r.Counter("work_total", TestFast).IsNone())
        }
    }
    Assert(last.Value() == Cast[u64](loops))
}

InitAndRead(alloc: &Alloc, items: []Series): OutOfMemory|Invalid!void {
    var a := try Arena.NewIn(alloc)
    defer a.Free()
    r := try Registry.New(&a, items, items.Len())
    s := try r.Snapshot(&a)
    Assert(s.Len() == items.Len())
}

test "Telemetry budget refuses each allocation and releases all storage" (sys: &System) {
    table := try Build(sys.arena, 128)
    for persistent in [false, true] {
        result := try testing.CheckAllocations(sys.heap.Alloc(), 0, 16, persistent, fn(
            f: &mem.Failing, at: int,
        ) {
            match InitAndRead(f.Alloc(), table) {
                ok(_) {}
                err(OutOfMemory) {
                    Assert(f.Failed() > 0)
                    if !persistent { InitAndRead(f.Alloc(), table).Must() }
                }
                _ { Assert(false) }
            }
        })
        Assert(result.points > 0)
        try sys.Print("registry refusal points={result.points} persistent={persistent} peak={result.peak}\n",
            (result, persistent))
    }
}

test "Telemetry budget at the label cap uses no new backing storage" (sys: &System) {
    items := try Build(sys.arena, 129)
    for n in [1, 8, 128] {
        match Registry.New(sys.arena, items[..n + 1], n) {
            err(Invalid(index, problem)) { Assert(index == n && problem == .Limit) }
            _ { Assert(false) }
        }
        clean := mem.Failing.New(sys.heap.Alloc(), -1)
        try Construct(clean.Alloc(), items[..n], 0)
        allowed := clean.Requests()
        count := mem.Counting.New(sys.heap.Alloc())
        gate := mem.Failing.NewFrom(count.Alloc(), allowed)
        try Construct(gate.Alloc(), items[..n], 65536)
        Assert(gate.Requests() == allowed && gate.Failed() == 0)
        Assert(count.Live() == 0 && count.Bytes() == 0)
        try sys.Print("registry labels={n} build={allowed} updates=65536 extra=0 peak={peak} live=0\n",
            (peak: count.Peak()))
    }
}

test "Telemetry budget established counter gauge and histogram need no growth" (sys: &System) {
    count := mem.Counting.New(sys.heap.Alloc())
    probe := mem.Failing.New(count.Alloc(), -1)
    {
        var a := try Arena.NewIn(probe.Alloc())
        defer a.Free()
        r := try Registry.New(&a, TestSeries, 4)
        c := r.Counter("jobs_total", TestSlow).Must()
        g := r.Gauge("active", NoLabels).Must()
        h := r.Histogram("size", NoLabels).Must()
        n := probe.Requests()
        used := count.Bytes()
        for i in 0..32768 {
            try {
                c.Add(2)
                g.Add(1)
                h.ObserveWith(Cast[u64](i), TraceParent.Parse(Parent))
                g.Add(-1)
            }
        }
        Assert(used == count.Bytes() && n == probe.Requests())
        Assert(c.Value() == 65536 && g.Value() == 0)
    }
    Assert(count.Bytes() == 0 && count.Live() == 0)
}
