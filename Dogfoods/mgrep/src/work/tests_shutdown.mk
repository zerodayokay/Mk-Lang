// Why: a task waiting for the printer must leave when the search stops.
// What: cancellation, writer failure and mid-search allocation tests.
// How: block on a full page, reject a later write, and refuse the allocations
// of a real worker arena in turn. Check the visible prefix and cleanup.

import std.fs
import std.mem
import std.sim
import std.sync
import std.text
import src.search
import src.walk

WaitForPrinter(io: Io, slot: &Slot, stopped: mut bool) {
    slot.Publish(io, b"page", none) else {
        *stopped = true
        return
    }
    Panic("page acknowledged without a reader")
}

test "ordered output cancels a blocked publisher and propagates external cancellation" (sys: &System) {
    var s := try sim.Sim.New(sys.arena, 474)
    defer s.Free()
    io := s.Io()
    c := mem.Counting.New(sys.heap.Alloc())
    window := try Window.New(c.Alloc(), 1)
    onerr window.Free(c.Alloc())
    var stopped := false
    slot := window.At(0)
    scope sc := io.Scope() {
        sc.go WaitForPrinter(io, slot, mut stopped)
        try slot.ready.Wait(io)
        sc.Cancel()
    }
    window.Free(c.Alloc())
    Assert(stopped && c.Live() == 0 && c.Bytes() == 0)

    a := sys.arena
    m := try Needle(a)
    try fs.WriteAll(io, "hit", b"X\n")
    files := [Source("hit", 2)]
    cfg := search.Config(..zero)
    tune := Tuning(threads: 2, max_open: 1, ..zero)
    var canceled := false
    scope sc := io.Scope() {
        sc.Cancel()
        _ = Capture(a, c.Alloc(), sys.heap, io, files[..], &m, &cfg, &tune) else e {
            match e {
                Canceled { canceled = true }
                _ { Panic("cancellation masked by another error") }
            }
            (body: "", errors: "", totals: Totals(..zero))
        }
    }
    Assert(canceled && c.Live() == 0 && c.Bytes() == 0)
    got := try Capture(a, c.Alloc(), sys.heap, io, files[..], &m, &cfg, &tune)
    Assert(got.body == "X\n" && got.errors == "")
    Assert(c.Live() == 0 && c.Bytes() == 0)
}

struct ShortSink {
    calls: int
    kept: int
    rejected: int
}

const StopAfterOne = text.Sink[ShortSink].New(StopWrite)

StopWrite(state: mut ShortSink, bytes: []u8): WriteError!void {
    state.calls += 1
    if state.calls > 1 {
        state.rejected = bytes.Len()
        fail WriteError
    }
    state.kept = bytes.Len()
}

test "ordered output joins workers when a page write fails and can retry" (sys: &System) {
    var s := try sim.Sim.New(sys.arena, 475)
    defer s.Free()
    io := s.Io()
    a := sys.arena
    m := try Needle(a)
    line := try LongLine(a, 3 * PageBytes + 11)
    try fs.WriteAll(io, "big", line.AsBytes())
    files := [Source("big", line.Len()); 9]
    cfg := search.Config(..zero)
    tune := Tuning(threads: 3, max_open: 1, ..zero)
    c := mem.Counting.New(sys.heap.Alloc())
    var sink := ShortSink(..zero)
    var empty: [0]u8 = []
    var ow := (&StopAfterOne).Writer(mut sink, mut empty[..])
    var errors := Text.New(a)
    var ew := errors.Writer()
    _ = Parallel(a, c.Alloc(), sys.heap, io, files[..], &m, &cfg, &tune, mut ow, mut ew) else e {
        match e {
            WriteError {}
            _ { Panic("missed output error") }
        }
        Assert(sink.calls == 2 && sink.kept == PageBytes - 1)
        Assert(errors.Str() == "" && c.Live() == 0 && c.Bytes() == 0)
        got := try Capture(a, c.Alloc(), sys.heap, io, files[..], &m, &cfg, &tune)
        Assert(got.body.Len() == files.Len() * (line.Len() + 1))
        Assert(got.totals.matched_files == files.Len() && got.errors == "")
        Assert(c.Live() == 0 && c.Bytes() == 0)
        return
    }
    Panic("ignored writer refusal")
}

// The allocator belongs to this task. Refuse only requests after the
// arena's construction, then check the gate and arena before returning.
RefuseWorker(
    heap: &Heap,
    io: Io,
    window: &Window,
    file: &walk.Source,
    m: &search.Matcher,
    cfg: &search.Config,
    at: int,
    requests: mut int,
) {
    count := mem.Counting.New(heap.Alloc())
    f := mem.Failing.NewFrom(count.Alloc(), at)
    var arena := Arena.NewIn(f.Alloc()).Must()
    gate := sync.Semaphore.New(1)
    var buf: [PageBytes]u8 = [0; PageBytes]
    Assert(window.jobs.Recv(io).Must() == 0)
    One(&arena, io, file, m, cfg, false, &gate, window.At(0), mut buf[..]).Must()
    Assert(gate.TryAcquire(1))
    gate.Release(1)
    arena.Free()
    Assert(count.Bytes() == 0 && count.Live() == 0)
    Assert((at < 0) == (f.Failed() == 0))
    *requests = f.Requests()
}

test "ordered output reports failed searches after a visible prefix" (sys: &System) {
    var s := try sim.Sim.New(sys.arena, 476)
    defer s.Free()
    io := s.Io()
    a := sys.arena
    m := try Needle(a)
    first := try LongLine(a, PageBytes + 17)
    var input := Text.New(a)
    try input.Push(first)
    try input.Push("\n")
    for _ in 0..2048 {
        try input.Push("X")
    }
    try input.Push("\n")
    data := input.Done()
    try fs.WriteAll(io, "two", data.AsBytes())
    files := [Source("two", data.Len())]
    cfg := search.Config(..zero)
    tune := Tuning(threads: 1, max_open: 1, ..zero)
    count := mem.Counting.New(sys.heap.Alloc())
    var attempts := 1
    var early := 0
    var late := 0
    var step := 0
    for step < attempts {
        at := if step == 0 { -1 } else { step }
        window := try Window.New(count.Alloc(), 1)
        onerr window.Free(count.Alloc())
        var body := Text.New(a)
        var errors := Text.New(a)
        var ow := body.Writer()
        var ew := errors.Writer()
        var rows := List[Row].New(a)
        var totals := Totals(files: 1, ..zero)
        var requests := 0
        scope sc := io.Scope() {
            sc.go RefuseWorker(sys.heap, io, &window, &files[0], &m, &cfg, at, mut requests)
            try PrintFiles(
                io,
                &window,
                files[..],
                &cfg,
                &tune,
                mut totals,
                mut rows,
                mut ow,
                mut ew,
            )
        }
        window.Free(count.Alloc())
        Assert(count.Live() == 0 && count.Bytes() == 0)
        if step == 0 {
            attempts = requests
            Assert(body.Str() == data && errors.Str() == "" && totals.matched_lines == 2)
        } else {
            Assert(totals.failed == 1 && totals.matched_lines == 0)
            Assert(errors.Str() == "mgrep: two: OutOfMemory\n")
            if body.Str() == "" {
                early += 1
            } else {
                Assert(body.Str() == first[..PageBytes - 1])
                late += 1
            }
        }
        step += 1
    }
    Assert(early > 0 && late > 0)
    try sys.Print("search refusals before output {early}, after a page {late}\n", (early, late))
}

// After the refusal, process the remaining files with a fresh arena. Empty
// and unreadable files test that diagnostics do not consume a line break.
RefuseFirst(
    heap: &Heap,
    io: Io,
    window: &Window,
    files: []walk.Source,
    m: &search.Matcher,
    cfg: &search.Config,
) {
    var requests := 0
    RefuseWorker(heap, io, window, &files[0], m, cfg, 2, mut requests)
    gate := sync.Semaphore.New(1)
    Work(heap, io, files, m, cfg, false, window, &gate)
}

Boundary(
    sys: &System,
    stats: bool,
    terminated: bool,
    reject: bool,
): fs.Error|OutOfMemory|WriteError|search.Error!void {
    var s := try sim.Sim.New(sys.arena, 478)
    defer s.Free()
    io := s.Io()
    a := sys.arena
    m := try Needle(a)
    // In the second variant a whole line fills page one exactly. The next
    // short line pushes it out before the dense line exhausts the arena.
    head := "two:1:"
    length := if terminated { PageBytes - head.Len() - 1 } else { PageBytes + 17 }
    line := try LongLine(a, length)
    var input := Text.New(a)
    try input.Push(line)
    try input.Push("\nX extra\n")
    for _ in 0..2048 {
        try input.Push("X")
    }
    try fs.WriteAll(io, "two", input.Str().AsBytes())
    try fs.WriteAll(io, "empty", b"")
    try fs.WriteAll(io, "good", b"X tail\n")
    all := [
        Source("two", input.Str().Len()),
        Source("empty", 0),
        Source("gone", 0),
        Source("good", 7),
    ]
    files := if stats { all[..3] } else { all[..] }
    cfg := search.Config(with_filename: true, line_number: true, ..zero)
    tune := Tuning(threads: 1, max_open: 1, stats, ..zero)
    count := mem.Counting.New(sys.heap.Alloc())
    window := try Window.New(count.Alloc(), 2)
    onerr window.Free(count.Alloc())
    var body := Text.New(a)
    var errors := Text.New(a)
    var sink := ShortSink(..zero)
    var empty: [0]u8 = []
    var ow := if reject { (&StopAfterOne).Writer(mut sink, mut empty[..]) } else { body.Writer() }
    var ew := errors.Writer()
    var rows := List[Row].New(a)
    var totals := Totals(files: files.Len(), ..zero)
    var failed := false
    scope sc := io.Scope() {
        defer window.jobs.Close()
        sc.go RefuseFirst(sys.heap, io, &window, files, &m, &cfg)
        PrintFiles(io, &window, files, &cfg, &tune, mut totals, mut rows, mut ow, mut ew) else e {
            match e {
                WriteError { failed = true }
                _ { fail e }
            }
            sc.Cancel()
        }
    }
    window.Free(count.Alloc())
    Assert(count.Live() == 0 && count.Bytes() == 0)
    Assert(errors.Str() == "mgrep: two: OutOfMemory\nmgrep: gone: NotFound\n")
    Assert(totals.failed == 2)
    if stats && !failed {
        try Table(rows[..], &totals, mut ow)
    }
    Assert(failed == reject)
    if reject {
        Assert(sink.calls == 2 && sink.kept == PageBytes && sink.rejected == 1)
        return
    }
    prefix := if terminated { try a.Fmt("{head}{line}\n", (head, line)) } else {
        try a.Fmt("{head}{part}\n", (head, part: line[..PageBytes - head.Len()]))
    }
    if stats {
        Assert(body.Str() == try a.Fmt(
            "{prefix}file    lines  matches\n0 of 3 files matched, 0 lines, 0 matches, 0 lines searched\n",
            (prefix),
        ))
    } else {
        Assert(body.Str() == try a.Fmt("{prefix}good:1:X tail\n", (prefix)))
    }
}

test "ordered output separates a failed prefix from a later match" (sys: &System) {
    try Boundary(sys, false, false, false)
    try Boundary(sys, false, true, false)
}

test "ordered output separates a failed prefix from stats" (sys: &System) {
    try Boundary(sys, true, false, false)
    try Boundary(sys, true, true, false)
}

test "ordered output propagates a refused recovery newline" (sys: &System) {
    try Boundary(sys, false, false, true)
    try Boundary(sys, true, false, true)
}
