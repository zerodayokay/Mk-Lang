// Why: two collection plans can produce the same number of readings
// while requesting different sampling intervals.
// What: record the original schedule and compare it to a proposed replay.
// How: use a single named sampling task on a simulated clock. Inspect the
// event sequence and distinguish an incomplete replay from a divergence.

import std.sim
import std.time

Intervals(a: &Arena, text: str): Problem![]i64 from a {
    var result := List[i64].New(a)
    for word in text.Words() {
        if result.Len() == 256 { fail Invalid }
        n := word.ParseInt() else fail Invalid
        if n < 1 || n > 60000 { fail Invalid }
        try result.Push(n)
    }
    if result.Len() == 0 { fail Invalid }
    return result.Done()[..]
}

Sample(io: Io, plan: []i64): bool {
    sim.TagTask(io, "meter")
    for delay in plan {
        io.Sleep(time.Millis(delay)) else return false
    }
    return true
}

Record(a: &Arena, io: Io, intervals: []i64): Problem![]u8 from a {
    var options: sim.RecordOptions = sim.DefaultRecordOptions
    options.ordered_concurrent = true
    var recorder := try sim.Recorder.NewWith(io, options)
    defer recorder.Free()
    if !Sample(recorder.Io(), intervals) { fail Inconsistent }
    return try recorder.Log(a)
}

Inspect(events: []sim.OpEvent, n: int): Problem!void {
    if events.Len() != n || n == 0 { fail Inconsistent }
    var last: u64 = 0
    for event in events {
        if event.op_id == 0 || event.complete_seq <= last || event.task_key != events[0].task_key {
            fail Inconsistent
        }
        last = event.complete_seq
    }
}

Replay(sys: &System, a: &Arena): Problem!void {
    if sys.args.Len() != 4 { fail Invalid }
    original := try Intervals(a, sys.args[2])
    proposed := try Intervals(a, sys.args[3])
    var clock := try sim.Sim.New(a, 99)
    defer clock.Free()
    tape := try Record(a, clock.Io(), original)
    var baseline := try sim.Replayer.WithOrderedReplay(tape)
    defer baseline.Free()
    events := try baseline.Events(a)
    try Inspect(events, original.Len())
    if !Sample(baseline.Io(), original) || !baseline.Done() { fail Inconsistent }
    baseline.Check() else fail Inconsistent
    opts: sim.ReplayOptions = sim.DefaultReplayOptions
    var check := try sim.Replayer.NewWith(tape, opts)
    defer check.Free()
    finished := Sample(check.Io(), proposed)
    check.Check() else e {
        match e {
            sim.ReplayDiverged {
                try sys.Print("events {n} diverged\n", (n: events.Len()))
                return
            }
        }
    }
    if !finished { fail Inconsistent }
    state := if check.Done() { "complete" } else { "incomplete" }
    try sys.Print("events {n} {state}\n", (n: events.Len(), state))
}
