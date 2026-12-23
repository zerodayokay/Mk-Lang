// Why: supervision has paths that no confined program can bring about at
// will: a read that outlives the job, and a pipe that fails.
//
// What: the bounds of a wait, what a job's own counts mean for a run, and
// Watch.Run over an empty job.
//
// How: the counts are written out by hand, and this process is the one whose
// cycles are compared with the time. For Watch.Run this process keeps
// the ends of the pipes that a child would have. An empty job ends a run by
// itself. The Watch starts with an error of its own, so that Run does not ask
// for the exit code of a child.

import c.windows
import src.confine.record
import std.raw

const NoChild: i64 = -1

test "Sandbox supervision waits no longer than its idle time and never overflows" {
    lefts: [8]i64 = [Longest, 1_000_000_001, 999_999_999, 1_000_001, 1, 0, -1, -Longest]
    waits: [8]u32 = [1000, 1000, 1000, 2, 1, 0, 0, 0]
    for i, left in lefts {
        Assert(WaitMs(left, IdleMs) == waits[i])
        Assert(WaitMs(left, LookMs) == if waits[i] > 10 { 10 } else { waits[i] })
    }
}

// WatchOf is the start of a supervision of job, with a port and no pipes.
WatchOf(job: uint, port: uint): Watch {
    return Watch(
        process: 0,
        thread: 0,
        job,
        port,
        input: StreamOf(0, 0, 0),
        output: StreamOf(0, 0, 0),
        errors: StreamOf(0, 0, 0),
        wall_ns: Longest,
        written_limit: none,
        written: 0,
        processor_limit_ns: none,
        processor_ns: 0,
        steady: false,
        start: Zero[Moment](),
        ending: record.Ending.Ended,
        stopped: false,
        empty: false,
        exit_code: 0,
        elapsed_ns: 0,
        code: 0,
        op: "",
    )
}

EmptyJob(): Handle {
    unsafe "kernel32; the caller closes the job" {
        return Handle(value: raw.Addr(windows.CreateJobObjectW(
            raw.Null[windows.SecurityAttributes](),
            raw.Null[u16](),
        )))
    }
}

// Weighed is what a run with this limit makes of 3 s of user time and of
// 1.2500001 s of kernel time, given in the units of Windows.
Weighed(job: uint, limit: ?i64, before: ?record.Ending, spent_ns: i64): Watch {
    var usage := Zero[windows.JobobjectBasicAndIoAccountingInformation]()
    usage.basic_info.active_processes = 2
    usage.basic_info.total_user_time.SetQuadPart(30_000_000)
    usage.basic_info.total_kernel_time.SetQuadPart(12_500_001)
    // The part of a period that Windows also reports is not added again.
    usage.basic_info.this_period_total_user_time.SetQuadPart(7)
    usage.io_info.write_transfer_count = 9
    usage.io_info.read_transfer_count = 1 << 40
    var w := WatchOf(job, 0)
    w.processor_limit_ns = limit
    if ending := before {
        w.Stop(ending)
    }
    w.Weigh(&usage, spent_ns)
    return w
}

test "Sandbox supervision adds user and kernel time and ends a run above its limit" {
    job := EmptyJob()
    defer job.Close()
    charged: i64 = 4_250_000_100
    limits: [3]?i64 = [none, some(charged), some(Longest)]
    for limit in limits {
        w := Weighed(job.value, limit, none, charged - 1)
        Assert(w.processor_ns == charged && w.written == 9 && !w.empty)
        Assert(!w.stopped && w.HasCounted() == limit.IsSome())
    }
    var writer := WatchOf(job.value, 0)
    writer.written_limit = some(1)
    Assert(writer.HasCounted())
    over := Weighed(job.value, some(charged - 1), none, 0)
    Assert(over.stopped && over.ending == record.Ending.ProcessorLimit && over.processor_ns == charged)
    // What ended the run first stays the reason, and the time is still told.
    late := Weighed(job.value, some(1), some(record.Ending.Deadline), 0)
    Assert(late.ending == record.Ending.Deadline && late.processor_ns == charged)
    // Cycles that come to more than the charge show a child that hides.
    hidden := Weighed(job.value, some(charged), none, charged + 1)
    Assert(hidden.ending == record.Ending.ProcessorLimit && hidden.processor_ns == charged + 1)
}

test "Sandbox supervision measures a run until its job is found empty and no longer" {
    second: i64 = 1_000_000_000
    var usage := Zero[windows.JobobjectBasicAndIoAccountingInformation]()
    var w := WatchOf(0, 0)
    // The last look before the end was at the start of the run.
    w.start.ns = NowNs() - second
    w.Weigh(&usage, 0)
    Assert(w.empty && w.elapsed_ns >= second)
    // A later look finds the same empty job.
    told := w.elapsed_ns
    w.start.ns -= second
    w.Weigh(&usage, 0)
    Assert(w.elapsed_ns == told)
}

test "Sandbox supervision turns cycles into time by the rate of the run" {
    // 4 cycles a nanosecond, then 1 cycle in 4 of them.
    start := Moment(ns: 1_000, cycles: 10_000)
    Assert(SpentNs(2_000, start, Moment(ns: 3_000, cycles: 18_000)) == 500)
    Assert(SpentNs(500, start, Moment(ns: 5_000, cycles: 11_000)) == 2_000)
    // Two busy threads use more than the clock shows.
    Assert(SpentNs(16_000, start, Moment(ns: 3_000, cycles: 18_000)) == 4_000)
    // A day of 64 threads at 5 GHz passes 64 bits on the way.
    day: i64 = 86_400_000_000_000
    end := Moment(ns: 1_000 + day, cycles: 10_000 + 432_000_000_000_000)
    Assert(SpentNs(64 * 432_000_000_000_000, start, end) == 64 * day)
    // No time has passed, or the counter did not move or went back.
    for now in [start, Moment(ns: 1_000, cycles: 20_000), Moment(ns: 2_000, cycles: 10_000),
        Moment(ns: 2_000, cycles: 9_999)] {
        Assert(SpentNs(5, start, now) == 0)
    }
    Assert(SpentNs(0xFFFF_FFFF_FFFF_FFFF, start, Moment(ns: 2_000, cycles: 10_001)) == Longest)
}

test "Sandbox supervision reads the cycles of a process and refuses a missing one" (sys: &System) {
    if !HasSteadyCounter() {
        try sys.Print("skip: this processor states no constant rate\n")
        return
    }
    unsafe "kernel32; this process's own pseudo handle" {
        own := raw.Addr(windows.GetCurrentProcess())
        start := MomentNow()
        before := CyclesOf(own).Must()
        for NowNs() - start.ns < 50_000_000 {}
        worked := SpentNs(CyclesOf(own).Must() - before, start, MomentNow())
        // Another program can keep the processor, so only a little is certain.
        Assert(worked > 0)
        Assert(CyclesOf(0).IsNone())
    }
}

// RunEmpty runs over an empty job and gives the error of the run. Both reads
// are still under way when the job is found empty, because the other end of
// each pipe stays open. A broken run has no pipe for its second stream.
RunEmpty(a: &Arena, broken: bool): i64 {
    var buffer: [16]u8 = [0; 16]
    unsafe "kernel32; every handle is closed below, and buffer outlives Run, which settles its reads" {
        job := EmptyJob()
        defer job.Close()
        port := MakePort(job.value).Must()
        defer port.Close()
        output := MakePipe(a, port.value, KeyOutput, false).Must()
        defer output.Close()
        errors := MakePipe(a, port.value, KeyErrors, false).Must()
        defer errors.Close()
        base := raw.Addr(raw.DataMut(mut buffer))
        var w := WatchOf(job.value, port.value)
        w.thread = raw.Addr(windows.GetCurrentThread())
        w.output = StreamOf(output.ours, base, 8)
        w.errors = StreamOf(if broken { 0 } else { errors.ours }, base + 8, 8)
        w.code = if broken { 0 } else { NoChild }
        w.Run()
        Assert(w.empty)
        Assert(!w.output.pending && !w.errors.pending)
        return w.code
    }
}

test "Sandbox supervision takes back every read before it returns" (sys: &System) {
    Assert(RunEmpty(sys.arena, false) == NoChild)
}

test "Sandbox supervision reports a pipe that fails instead of ending the stream" (sys: &System) {
    Assert(RunEmpty(sys.arena, true) == i64(windows.ErrorInvalidHandle))
}
