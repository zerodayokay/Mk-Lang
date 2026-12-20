// Why: ordered output must survive late files and arbitrarily long lines.
// What: simulations of the window, the printer and the real search workers.
// How: hold back the oldest file, measure the live slots and compare every
// byte across page boundaries, wraparound and cancellation.

import std.fs
import std.math
import std.mem
import std.sim
import std.sync
import src.search
import src.walk

Needle(a: &Arena): search.Error!search.Matcher from a {
    patterns := ["X"]
    spec := search.Spec(patterns: patterns[..], fixed: true, ..zero)
    return try search.Compile(a, &spec)
}

Source(path: str, size: int): walk.Source {
    return walk.Source(name: path, path, rel: path, size: Cast[i64](size))
}

Capture(
    a: &Arena,
    h: &Alloc,
    heap: &Heap,
    io: Io,
    files: []walk.Source,
    m: &search.Matcher,
    cfg: &search.Config,
    tune: &Tuning,
): OutOfMemory|Canceled|WriteError!(body: str, errors: str, totals: Totals) from a *files into a {
    var body := Text.New(a)
    var errors := Text.New(a)
    var ow := body.Writer()
    var ew := errors.Writer()
    totals := try Parallel(a, h, heap, io, files, m, cfg, tune, mut ow, mut ew)
    return (body: body.Done(), errors: errors.Done(), totals)
}

LongLine(a: &Arena, size: int): OutOfMemory!str from a {
    data := try a.Slice[u8](size)
    for i in 0..size {
        data[i] = b'a'
    }
    data[0] = b'X'
    if size >= PageBytes + 3 {
        (mut data[PageBytes - 1..PageBytes + 3]).CopyFrom("🦉".AsBytes())
    }
    return str.From(data[..]).Must()
}

test "ordered output preserves UTF-8 across pages larger than the window" (sys: &System) {
    var s := try sim.Sim.New(sys.arena, 47)
    defer s.Free()
    io := s.Io()
    a := sys.arena
    m := try Needle(a)
    tune := Tuning(threads: 2, max_open: 9223372036854775807, ..zero)
    cfg := search.Config(..zero)
    line := try LongLine(a, 5 * PageBytes + 17)
    try fs.WriteAll(io, "line", line.AsBytes())
    files := [Source("line", line.Len())]
    c := mem.Counting.New(sys.heap.Alloc())
    got := try Capture(a, c.Alloc(), sys.heap, io, files[..], &m, &cfg, &tune)
    Assert(got.body == try a.Fmt("{line}\n", (line)))
    Assert(got.totals.matched_lines == 1 && got.errors == "")
    Assert(c.Bytes() == 0 && c.Live() == 0)
}

struct High {
    jobs: int
    pending: int
    bytes: int
}

// Take a full window of jobs, search all but the oldest in reverse order
// and inspect their pages before releasing the head. Repeat through wraps.
Reverse(
    heap: &Heap,
    io: Io,
    window: &Window,
    files: []walk.Source,
    m: &search.Matcher,
    cfg: &search.Config,
    high: mut High,
) {
    var arena := Arena.New(heap).Must()
    defer arena.Free()
    gate := sync.Semaphore.New(1)
    var buf: [PageBytes]u8 = [0; PageBytes]
    var base := 0
    for base < files.Len() {
        n := math.Min(window.slots.Len(), files.Len() - base)
        for j in 0..n {
            Assert(window.jobs.Recv(io).Must() == base + j)
        }
        high.jobs = math.Max(high.jobs, n)
        var bytes := 0
        for j in 1..n {
            i := base + n - j
            slot := window.At(i)
            One(&arena, io, &files[i], m, cfg, false, &gate, slot, mut buf[..]).Must()
            arena.Reset()
            g := slot.page.Lock(io).Must()
            Assert(g.Ref().end.IsSome())
            bytes += g.Ref().n
            g.Unlock()
        }
        high.pending = math.Max(high.pending, n - 1)
        high.bytes = math.Max(high.bytes, bytes)
        Assert(!window.jobs.Ready())
        One(&arena, io, &files[base], m, cfg, false, &gate, window.At(base), mut buf[..]).Must()
        arena.Reset()
        base += n
    }
}

test "ordered output bounds dispatch and bytes behind a delayed first file" (sys: &System) {
    var s := try sim.Sim.New(sys.arena, 47)
    defer s.Free()
    io := s.Io()
    a := sys.arena
    m := try Needle(a)
    var files := List[walk.Source].New(a)
    var want := Text.New(a)
    data := try a.Slice[u8](8192)
    for i in 0..data.Len() {
        data[i] = b'a'
    }
    data[0] = b'X'
    for i in 0..129 {
        data[1] = b'a' + Cast[u8](i % 26)
        path := try a.Fmt("file-{i}", (i))
        try fs.WriteAll(io, path, data[..])
        try files.Push(Source(path, data.Len()))
        try want.Push(str.From(data[..]).Must())
        try want.Push("\n")
    }
    tune := Tuning(threads: 3, max_open: 1, ..zero)
    cfg := search.Config(..zero)
    Assert(Width(0, 1) == 0 && Width(1, 256) == 1)
    Assert(Width(1024, 256) * PageBytes == QueueBytes)
    count := mem.Counting.New(sys.heap.Alloc())
    window := try Window.New(count.Alloc(), Width(files.Len(), tune.threads))
    onerr window.Free(count.Alloc())
    var high := High(..zero)
    var rows := List[Row].New(a)
    var totals := Totals(files: files.Len(), ..zero)
    var body := Text.New(a)
    var errors := Text.New(a)
    var ow := body.Writer()
    var ew := errors.Writer()
    scope sc := io.Scope() {
        sc.go Reverse(sys.heap, io, &window, files[..], &m, &cfg, mut high)
        try PrintFiles(io, &window, files[..], &cfg, &tune, mut totals, mut rows, mut ow, mut ew)
    }
    window.Free(count.Alloc())
    Assert(count.Bytes() == 0 && count.Live() == 0)
    Assert(high.jobs == 6 && high.pending == 5 && high.bytes == 5 * 8193)
    Assert(high.bytes < high.jobs * PageBytes && high.bytes < QueueBytes)
    Assert(totals.matched_lines == files.Len() && totals.failed == 0)
    Assert(body.Str() == want.Str() && errors.Str() == "")
    try sys.Print(
        "jobs {jobs}, pending {pending}, waiting bytes {bytes}, window peak {peak}\n",
        (jobs: high.jobs, pending: high.pending, bytes: high.bytes, peak: count.Peak()),
    )
}

test "ordered output keeps large, empty and failed files in order across schedules" (sys: &System) {
    var s := try sim.Sim.New(sys.arena, 471)
    defer s.Free()
    io := s.Io()
    a := sys.arena
    m := try Needle(a)
    big := try LongLine(a, 7 * PageBytes + 3)
    exact := try LongLine(a, PageBytes - 1)
    try fs.WriteAll(io, "big", big.AsBytes())
    try fs.WriteAll(io, "exact", exact.AsBytes())
    try fs.WriteAll(io, "empty", b"")
    try fs.WriteAll(io, "bin", b"X\x00")
    try fs.WriteAll(io, "tail", b"X tail\n")
    files := [
        Source("missing", 0),
        Source("big", big.Len()),
        Source("empty", 0),
        Source("exact", exact.Len()),
        Source("bin", 2),
        Source("tail", 7),
        Source("gone", 0),
        Source("big", big.Len()),
        Source("empty", 0),
    ]
    count := mem.Counting.New(sys.heap.Alloc())
    for threads in [1, 2, 4] {
        tune := Tuning(threads, max_open: 1, ..zero)
        cfg := search.Config(before: 1, ..zero)
        got := try Capture(a, count.Alloc(), sys.heap, io, files[..], &m, &cfg, &tune)
        Assert(count.Live() == 0 && count.Bytes() == 0)
        Assert(got.body == try a.Fmt("{big}\n--\n{exact}\n--\nX tail\n--\n{big}\n", (big, exact)))
        Assert(got.errors == "mgrep: missing: NotFound\nmgrep: gone: NotFound\n")
        Assert(got.totals.failed == 2 && got.totals.skipped_binary == 1)
        Assert(got.totals.matched_files == 4 && got.totals.matches == 4)
    }
}

test "ordered output stops at the first quiet match and ignores later errors" (sys: &System) {
    var s := try sim.Sim.New(sys.arena, 472)
    defer s.Free()
    io := s.Io()
    a := sys.arena
    m := try Needle(a)
    try fs.WriteAll(io, "hit", b"X\n")
    files := [Source("bad", 0), Source("hit", 2), Source("later", 0), Source("hit", 2)]
    tune := Tuning(threads: 3, max_open: 1, ..zero)
    cfg := search.Config(quiet: true, ..zero)
    count := mem.Counting.New(sys.heap.Alloc())
    got := try Capture(a, count.Alloc(), sys.heap, io, files[..], &m, &cfg, &tune)
    Assert(got.body == "" && got.errors == "mgrep: bad: NotFound\n")
    Assert(got.totals.matched_files == 1 && got.totals.failed == 1)
    Assert(count.Live() == 0 && count.Bytes() == 0)
    empty := try Capture(a, count.Alloc(), sys.heap, io, files[..0], &m, &cfg, &tune)
    Assert(empty.body == "" && empty.errors == "" && empty.totals.files == 0)
    Assert(count.Live() == 0 && count.Bytes() == 0)
}

test "ordered output releases every refused window allocation and retries" (sys: &System) {
    var s := try sim.Sim.New(sys.arena, 473)
    defer s.Free()
    io := s.Io()
    a := sys.arena
    m := try Needle(a)
    try fs.WriteAll(io, "hit", b"X\n")
    file := Source("hit", 2)
    files := [file; 37]
    tune := Tuning(threads: 2, max_open: 1, ..zero)
    cfg := search.Config(..zero)
    c := mem.Counting.New(sys.heap.Alloc())
    want := try Capture(a, c.Alloc(), sys.heap, io, files[..], &m, &cfg, &tune)
    Assert(want.totals.matched_files == files.Len() && want.body.Len() == 74)
    totals := c.Totals()
    requests := totals.alloc_requests + totals.grow_requests
    Assert(c.Live() == 0 && c.Bytes() == 0 && requests > 1)
    peak := c.Peak()
    for at in 0..requests {
        for persistent in [false, true] {
            f := if persistent { mem.Failing.NewFrom(
                c.Alloc(),
                at,
            ) } else { mem.Failing.New(c.Alloc(), at) }
            _ = Capture(a, f.Alloc(), sys.heap, io, files[..], &m, &cfg, &tune) else e {
                match e {
                    OutOfMemory {}
                    _ { Panic("wrong window allocation error") }
                }
                Assert(f.Failed() > 0 && c.Live() == 0 && c.Bytes() == 0)
                retry := if persistent { c.Alloc() } else { f.Alloc() }
                got := try Capture(a, retry, sys.heap, io, files[..], &m, &cfg, &tune)
                Assert(got.body == want.body && got.errors == "")
                Assert(c.Live() == 0 && c.Bytes() == 0 && c.Peak() == peak)
                continue
            }
            Panic("missed window allocation failure")
        }
    }
    try sys.Print(
        "window requests {n}, peak {peak}, live {live}\n",
        (n: requests, peak, live: c.Live()),
    )
}

// File zero sends two pages. Require file two to be dispatched before
// file one ends, but only after the last page of file zero is printed.
Refill(io: Io, window: &Window) {
    Assert(window.jobs.Recv(io).Must() == 0)
    Assert(window.jobs.Recv(io).Must() == 1)
    window.At(0).Publish(io, b"first", none).Must()
    Assert(!window.jobs.Ready())
    end := some(Report.Searched(sum: search.Summary(..zero)))
    window.At(0).Publish(io, b" file\n", end).Must()
    Assert(window.jobs.Recv(io).Must() == 2)
    window.At(2).Publish(io, b"third\n", end).Must()
    window.At(1).Publish(io, b"second\n", end).Must()
}

test "ordered output refills a slot only on its last page without waiting for a batch" (sys: &System) {
    var s := try sim.Sim.New(sys.arena, 477)
    defer s.Free()
    io := s.Io()
    files := [Source("one", 0), Source("two", 0), Source("three", 0)]
    cfg := search.Config(heading: true, ..zero)
    tune := Tuning(threads: 1, max_open: 1, ..zero)
    var body := Text.New(sys.arena)
    var errors := Text.New(sys.arena)
    var ow := body.Writer()
    var ew := errors.Writer()
    var totals := Totals(files: files.Len(), ..zero)
    var rows := List[Row].New(sys.arena)
    window := try Window.New(sys.heap.Alloc(), Width(files.Len(), tune.threads))
    defer window.Free(sys.heap.Alloc())
    scope sc := io.Scope() {
        sc.go Refill(io, &window)
        try PrintFiles(io, &window, files[..], &cfg, &tune, mut totals, mut rows, mut ow, mut ew)
    }
    Assert(body.Str() == "first file\n\nsecond\n\nthird\n" && errors.Str() == "")
}
