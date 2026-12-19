// Why: searches run in parallel, but output follows the walk order.
// What: Run, Tuning and Totals, the search workers and the stats table.
// How: the printer dispatches a window of files and reuses each slot only
// after emitting its last page. Workers release the open-file permit
// before they search or wait for output.

import std.fs
import std.math
import std.simd
import std.sync
import std.text
import src.search
import src.walk

/// Files at most this large are read in one call; larger ones are sniffed first.
export const SmallFile: i64 = 65536

/// How many bytes at the start of a file decide whether it is binary.
export const SniffBytes: int = 1024

/// A file changed size while it was being read.
export error Changed

/// How the search tasks run.
export struct Tuning {
    /// Search tasks
    export threads: int
    /// Files open at once, across every task
    export max_open: int
    /// Search files that hold a NUL byte too
    export binary: bool
    /// Print a table of matching files and totals at the end
    export stats: bool
}

/// What a whole run found.
export struct Totals {
    export files: int
    export matched_files: int
    export matched_lines: int
    export matches: int
    export lines: int
    export invalid_lines: int
    export skipped_binary: int
    export failed: int
}

// One matching file's line for the table that `stats` prints
struct Row {
    export name: str
    export lines: int
    export matches: int
}

/// Searches files in parallel, writing each report to out and err in walk
/// order. A quiet match cancels the remaining work. A file error counts in
/// failed and leaves any pages already written visible. Setup or stats
/// allocation failure returns OutOfMemory, output failure WriteError and
/// external cancellation Canceled. O(files + search and output), with one
/// arena per worker, bounded output pages and a stats row per matching file
/// in a when requested.
export Run(
    a: &Arena,
    heap: &Heap,
    io: Io,
    files: []walk.Source,
    m: &search.Matcher,
    cfg: &search.Config,
    tune: &Tuning,
    out: mut Writer,
    err: mut Writer,
): OutOfMemory|WriteError|Canceled!Totals *files into a {
    return try Parallel(a, heap.Alloc(), heap, io, files, m, cfg, tune, out, err)
}

// Only the printer allocates and frees the window. Workers borrow its slots.
Parallel(
    a: &Arena,
    h: &Alloc,
    heap: &Heap,
    io: Io,
    files: []walk.Source,
    m: &search.Matcher,
    cfg: &search.Config,
    tune: &Tuning,
    out: mut Writer,
    err: mut Writer,
): OutOfMemory|WriteError|Canceled!Totals *files into a {
    width := Width(files.Len(), tune.threads)
    window := try Window.New(h, width)
    defer window.Free(h)
    workers := math.Min(width, tune.threads)
    // Each worker opens at most one file. A larger user limit need not fit
    // the semaphore's permit counter.
    gate := sync.Semaphore.New(math.Min(workers, tune.max_open))
    var totals := Totals(files: files.Len(), ..zero)
    var rows := List[Row].New(a)
    scope s := io.Scope() {
        defer window.jobs.Close()
        for _ in 0..workers {
            s.go Work(heap, io, files, m, cfg, tune.binary, &window, &gate)
        }
        try PrintFiles(io, &window, files, cfg, tune, mut totals, mut rows, out, err)
        if cfg.quiet && totals.matched_lines > 0 {
            s.Cancel()
        }
    }
    if tune.stats {
        try Table(rows[..], &totals, out)
    }
    return totals
}

// At most width jobs have been sent but not printed. The jobs channel
// holds width indexes, so refilling it cannot block on a worker waiting
// for the printer. No job beyond the quiet match is printed.
PrintFiles(
    io: Io,
    window: &Window,
    files: []walk.Source,
    cfg: &search.Config,
    tune: &Tuning,
    totals: mut Totals,
    rows: mut List[Row],
    out: mut Writer,
    err: mut Writer,
): OutOfMemory|WriteError|Canceled!void *files into rows {
    var sent := 0
    var printed := false
    // A failed search can leave a visible prefix. Finish that line only
    // when another report or the stats table actually follows it.
    var open_line := false
    for next in 0..files.Len() {
        for sent < files.Len() && sent - next < window.slots.Len() {
            window.jobs.Send(io, sent) else fail Canceled
            sent += 1
        }
        slot := window.At(next)
        var first := true
        for {
            try slot.ready.Wait(io)
            g := try slot.page.Lock(io)
            onerr g.Unlock()
            p := g.Ref()
            if end := p.end {
                try Record(&files[next], cfg, tune, end, totals, rows, err)
            }
            if p.n > 0 {
                if first && printed {
                    if open_line {
                        try out.Str("\n")
                    }
                    try Separate(cfg, out)
                }
                try out.Bytes(p.data[..p.n])
                open_line = p.data[p.n - 1] != b'\n'
                first = false
                printed = true
            }
            last := p.end.IsSome()
            g.Unlock()
            if last {
                break
            }
            slot.drained.NotifyOne()
        }
        if cfg.quiet && totals.matched_lines > 0 {
            break
        }
    }
    if tune.stats && open_line {
        try out.Str("\n")
    }
}

Separate(cfg: &search.Config, out: mut Writer): WriteError!void {
    if cfg.heading {
        try out.Str("\n")
    } else if (cfg.before > 0 || cfg.after > 0) && !cfg.count && !cfg.files_only {
        try out.Str("--\n")
    }
}

Record(
    file: &walk.Source,
    cfg: &search.Config,
    tune: &Tuning,
    r: Report,
    totals: mut Totals,
    rows: mut List[Row],
    err: mut Writer,
): OutOfMemory|WriteError!void *file into rows {
    sum := match r {
        .NoArena {
            try Print(err, "mgrep: {file.name}: out of memory\n", (file))
            totals.failed += 1
            return
        }
        .Failed(e) {
            try Print(err, "mgrep: {file.name}: {e}\n", (file, e))
            totals.failed += 1
            return
        }
        .Binary {
            totals.skipped_binary += 1
            return
        }
        .Searched(sum) { sum }
    }
    totals.lines += sum.lines
    totals.invalid_lines += sum.invalid_lines
    if sum.invalid_lines > 0 && !cfg.quiet {
        try Print(
            err,
            "mgrep: {file.name}: lines skipped as not UTF-8: {sum.invalid_lines}\n",
            (file, sum),
        )
    }
    if sum.matched_lines > 0 {
        totals.matched_files += 1
        totals.matched_lines += sum.matched_lines
        totals.matches += sum.matches
        if tune.stats {
            try rows.Push(Row(name: file.rel, lines: sum.matched_lines, matches: sum.matches))
        }
    }
}

Work(
    heap: &Heap,
    io: Io,
    files: []walk.Source,
    m: &search.Matcher,
    cfg: &search.Config,
    binary: bool,
    window: &Window,
    gate: &sync.Semaphore,
) {
    var arena := Arena.New(heap) else {
        // Every job still needs a last page, even without scratch space.
        for {
            i := window.jobs.Recv(io) else return
            window.At(i).Publish(io, b"", some(Report.NoArena)) else return
        }
    }
    defer arena.Free()
    var buf: [PageBytes]u8 = [0; PageBytes]
    for {
        i := window.jobs.Recv(io) else return
        slot := window.At(i)
        One(&arena, io, &files[i], m, cfg, binary, gate, slot, mut buf[..]) else return
        arena.Reset()
    }
}

// A report that fits the writer's buffer takes just one publication. On
// failure discard the unfinished page and report the error in its place.
One(
    a: &Arena,
    io: Io,
    src: &walk.Source,
    m: &search.Matcher,
    cfg: &search.Config,
    binary: bool,
    gate: &sync.Semaphore,
    slot: &Slot,
    buf: mut []u8,
): Canceled!void {
    data := ReadFile(a, io, src, binary, gate) else e {
        try slot.Publish(io, b"", some(Report.Failed(e)))
        return
    }
    bytes := data else {
        try slot.Publish(io, b"", some(Report.Binary))
        return
    }
    var dst := Output(io, slot, buf, n: 0)
    var empty: [0]u8 = []
    var w := (&Pages).Writer(mut dst, mut empty[..])
    sum := search.Search(a, m, cfg, src.name, bytes, mut w) else e {
        try slot.Publish(io, b"", some(Report.Failed(e)))
        return
    }
    try slot.Publish(io, dst.buf[..dst.n], some(Report.Searched(sum)))
}

ReadFile(
    a: &Arena,
    io: Io,
    src: &walk.Source,
    binary: bool,
    gate: &sync.Semaphore,
): fs.Error|ReadError|Changed|OutOfMemory!?[]u8 from a {
    if !gate.TryAcquire(1) {
        try gate.Acquire(io, 1)
    }
    defer gate.Release(1)
    return try Load(a, io, src, binary)
}

// Reads a whole file into `a`, or gives none for a binary file that is not wanted.
// A small file is read in one call; a larger one is sniffed with ReadAt first, so
// a binary file is skipped after reading SniffBytes of it.
Load(
    a: &Arena,
    io: Io,
    src: &walk.Source,
    binary: bool,
): fs.Error|ReadError|Changed|OutOfMemory!?[]u8 from a {
    if src.size <= SmallFile {
        bytes := try fs.ReadBytes(a, io, src.path)
        if !binary && IsBinary(bytes) {
            return none
        }
        return some(bytes)
    }
    var f := try fs.Open(io, src.path)
    onerr f.Abandon()
    var head: [SniffBytes]u8 = [0; SniffBytes]
    n := try f.ReadAt(io, 0, mut head[..])
    if !binary && IsBinary(head[..n]) {
        try f.Close(io)
        return none
    }
    data := try a.Slice[u8](Cast[int](src.size))
    var chunk := try a.Slice[u8](65536)
    var r := f.Reader(io, chunk)
    first := try r.Read(mut data[..])
    rest := try r.ReadAll(mut data[first..])
    var probe: [1]u8 = [0]
    grew := try f.Read(io, mut probe[..])
    try f.Close(io)
    if grew > 0 || first + rest < data.Len() {
        fail Changed
    }
    return some(data[..first + rest])
}

/// Reports whether `bytes` looks binary: a NUL byte among its first SniffBytes bytes.
export IsBinary(bytes: []u8): bool {
    end := if bytes.Len() < SniffBytes { bytes.Len() } else { SniffBytes }
    return simd.IndexByte(bytes[..end], 0).IsSome()
}

// Prints the table of matching files, each name padded to the widest in
// terminal columns, then the totals.
Table(rows: []Row, totals: &Totals, out: mut Writer): WriteError!void {
    var widest := 5
    for r in rows {
        w := text.Width(r.name)
        if w > widest {
            widest = w
        }
    }
    try Pad(out, "file", widest)
    try out.Str("   lines  matches\n")
    for r in rows {
        try Pad(out, r.name, widest)
        try Print(out, " {r.lines:>7} {r.matches:>8}\n", (r))
    }
    try Print(
        out,
        "{totals.matched_files} of {totals.files} files matched, {totals.matched_lines} lines, {totals.matches} matches, {totals.lines} lines searched\n",
        (totals),
    )
    if totals.skipped_binary > 0 {
        try Print(out, "binary files skipped: {totals.skipped_binary}\n", (totals))
    }
    if totals.invalid_lines > 0 {
        try Print(out, "lines skipped as not UTF-8: {totals.invalid_lines}\n", (totals))
    }
}

// Writes `s` then spaces up to `width` terminal columns.
Pad(out: mut Writer, s: str, width: int): WriteError!void {
    try out.Str(s)
    for i in text.Width(s)..width {
        _ = i
        try out.Str(" ")
    }
}
