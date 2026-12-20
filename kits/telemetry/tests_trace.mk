// Why: a histogram can retain a trace after its request has ended.
// What: version 00 fields, independent child IDs and sampled observations.
// How: mutate every position, change flags and time a simulated call.

import std.sim
import std.text
import std.time

const Parent = "00-1234567890abcdef0000000000000000-000000001234abcd-01"
const Unseen = "00-0000000000000000fedcba9876543210-ffffffffffffffff-fe"

RoundTrip(t: TraceParent, expected: str) {
    var bytes: [55]u8 = Zero()
    var out := text.Capped.New(mut bytes)
    var w := out.Writer()
    Assert(t.Write(mut w).Must())
    Assert(out.Dropped() == 0 && str.From(out.Bytes()).Must() == expected)
}

test "Telemetry traceparent borrows no input and rejects invalid fields" {
    for good in [Parent, Unseen] {
        parent := TraceParent.Parse(good).Must()
        RoundTrip(parent, good)
        Assert(parent.Sampled() == (good == Parent))
        for i in 0..good.Len() {
            Assert(TraceParent.Parse(good[..i]).IsNone())
            var bytes: [55]u8 = Zero()
            (mut bytes[..]).CopyFrom(good.AsBytes())
            bytes[i] = b'A'
            Assert(TraceParent.Parse(str.From(bytes[..]).Must()).IsNone())
        }
    }
    for line in [
        "00-00000000000000000000000000000000-0000000000000001-00",
        "00-00000000000000000000000000000001-0000000000000000-00",
        "00-00000000000000000000000000000001-0000000000000001-011",
        "01-00000000000000000000000000000001-0000000000000001-01",
        "00-00000000000000000000000000000001-0000000000000001-0g",
    ] { Assert(TraceParent.Parse(line).IsNone()) }
    p := TraceParent.Parse(Unseen).Must()
    Assert(p.Child(0).IsNone() && p.Child(Max).IsNone())
    RoundTrip(p.Child(1).Must(), "00-0000000000000000fedcba9876543210-0000000000000001-00")
    RoundTrip(TraceParent.Parse(Parent).Must().Child(Max).Must(),
        "00-1234567890abcdef0000000000000000-ffffffffffffffff-01")
}

test "Telemetry timers retain only the latest sampled exemplar" (sys: &System) {
    var clock := try sim.Sim.New(sys.arena, 72)
    defer clock.Free()
    r := try Registry.New(sys.arena, TestSeries, 4)
    h := r.Histogram("size", NoLabels).Must()
    prior := TraceParent.Parse(Parent).Must()
    // Reading the simulated clock also advances it. Use a reference
    // pair of reads so the test is independent of the simulation tick.
    started := time.Now(clock.Io())
    clock.Advance(time.Nanos(17))
    delta := Cast[u64](time.Now(clock.Io()).Since(started).Nanos())
    Assert(delta >= 17)
    t := h.Start(clock.Io(), some(prior))
    clock.Advance(time.Nanos(17))
    Assert(t.Stop().Must() == delta)
    try h.ObserveWith(3, TraceParent.Parse(Unseen))
    try h.Observe(7)
    first := try r.Snapshot(sys.arena)
    Assert(first.Exemplar(-1).IsNone() && first.Exemplar(4).IsNone() && first.Exemplar(1).IsNone())
    ex := first.Exemplar(3).Must()
    Assert(ex.value == delta)
    RoundTrip(ex.context, Parent)
    try h.ObserveWith(19, prior.Child(1))
    match h.ObserveWith(Max, some(prior)) {
        err(Overflow) {}
        _ { Assert(false) }
    }
    latest := try r.Snapshot(sys.arena)
    Assert(latest.Exemplar(3).Must().value == 19)
    Assert(first.Exemplar(3).Must().value == delta)
    match latest.At(3).Must().value {
        .Histogram(count, sum, ..) { Assert(count == 4 && sum == delta + 29) }
        _ { Assert(false) }
    }
}
