// Why: `textkit uniq` drops repeated lines.
// What: Uniq, UniqOptions and UniqState.
// How: adjacent runs, or a keyed map from scratch probes to positions
// in a list of first occurrences.

import std.cli
import src.input

/// `textkit uniq`: drops repeated lines, adjacent ones or all of them.
struct UniqOptions {
    /// Print how many times each line occurred
    export count: bool
    /// Print only lines that occur more than once
    export repeated: bool
    /// Print only lines that occur once
    export single: bool
    /// Compare case-folded keys
    export fold: bool
    /// Compare this field, from 1, instead of the whole line
    export key: ?int
    /// The field separator for --key (default whitespace)
    export separator: ?str
    /// Drop every repeat, not only adjacent ones, keeping first occurrences in order
    export global: bool
    /// Lines end with a NUL byte instead of a newline
    export zero: bool
    /// The read buffer, in bytes (default 16384)
    export buffer: ?int
    /// Files to read; none, or -, is standard input
    export files: []str
}

gen cli.Args(UniqOptions)

/// A distinct line in global mode: its first occurrence and how many there were.
struct Seen {
    line: str
    count: int
}

/// Which runs to print.
struct Filter {
    count: bool
    repeated: bool
    single: bool
    zero: bool
}

struct UniqState {
    arena: &Arena
    alloc: &Alloc
    keying: Keying
    filter: Filter
    global: bool
    size: int
    // adjacent mode: the line of the current run, its key and its length
    line: HeapText
    key: HeapText
    run: int
    // global mode: only the list determines output order
    seen: List[Seen]
    index: Map[str, int]
}

/// Runs `textkit uniq` with `args`. Returns the exit status.
export Uniq(c: &input.Ctx, s: mut input.Streams, stdin: mut Reader, args: []str into c): int {
    synopsis := "uniq [--count] [--repeated | --single] [--fold] [--key n [--separator s]] [--global] [--zero] [file...]"
    if input.WantsHelp(args) {
        return input.Help(s, synopsis, UniqOptions.Usage)
    }
    opts := UniqOptions.Parse(c.arena, args) else e {
        return input.BadArgs(s, "uniq", args, &e, UniqOptions.Usage)
    }
    if opts.repeated && opts.single {
        Print(mut s.err, "textkit uniq: --repeated and --single exclude each other\n") else {}
        return input.Usage
    }
    keying := CheckKeying(s, "uniq", opts.key, opts.separator, opts.fold) else return input.Usage
    alloc := c.heap.Alloc()
    size := input.Size(s, "uniq", "--buffer", opts.buffer, input.BufferSize, 1) else {
        return input.Usage
    }
    index := if opts.global {
        key := HashKey.New(c.io) else e {
            input.Report(s, "uniq", &e)
            return input.Failed
        }
        Map[str, int].NewKeyed(c.arena, key)
    } else {
        Map[str, int].New(c.arena)
    }
    var st := UniqState(
        arena: c.arena,
        alloc,
        keying,
        filter: Filter(
            count: opts.count,
            repeated: opts.repeated,
            single: opts.single,
            zero: opts.zero,
        ),
        global: opts.global,
        size,
        line: HeapText.New(alloc),
        key: HeapText.New(alloc),
        run: 0,
        seen: List[Seen].New(c.arena),
        index,
    )
    var status := input.ForEach(
        c,
        s,
        stdin,
        opts.files,
        st.size,
        mut st,
        fn(
            ctx: &input.Ctx,
            state: mut UniqState,
            streams: mut input.Streams,
            reader: mut Reader,
            name_of: str,
        ): input.Error!void { try UniqInput(ctx, state, streams, reader) },
    )
    Finish(mut s.out, &st) else e {
        input.Report(s, "uniq", &e)
        status = input.Failed
    }
    UniqState(line, key, ..) := st
    line.Free(alloc)
    key.Free(alloc)
    return status
}

/// Writes one run of `n` equal lines if `f` lets it through.
EmitRun(w: mut Writer, line: str, n: int, f: &Filter): WriteError!void {
    if n == 0 || (f.repeated && n < 2) || (f.single && n > 1) {
        return
    }
    if f.count {
        try Print(w, "{n:>7} ", (n))
    }
    try w.Str(line)
    try End(w, f.zero)
}

EmitDistinct(w: mut Writer, seen: &List[Seen], f: &Filter): WriteError!void {
    for x in seen {
        try EmitRun(w, x.line, x.count, f)
    }
}

/// Takes one line: extends the current run, or ends it and starts another.
UniqState.Take(mut self, scratch: &Arena, s: mut input.Streams, line: str): input.Error!void {
    if self.global {
        try self.TakeGlobal(scratch, line)
        return
    }
    key := try KeyOf(scratch, line, &self.keying)
    if self.run > 0 && key == self.key.Str() {
        self.run += 1
        return
    }
    try EmitRun(mut s.out, self.line.Str(), self.run, &self.filter)
    try self.line.Set(self.alloc, line)
    try self.key.Set(self.alloc, key)
    self.run = 1
}

// Probe with the scratch key. Only first occurrences outlive this line.
UniqState.TakeGlobal(mut self, scratch: &Arena, line: str): OutOfMemory!void {
    key := try KeyOf(scratch, line, &self.keying)
    var entry := self.index.Entry(&key)
    if i := entry.Value() {
        self.seen[*i].count += 1
        return
    }
    // Reserve before publishing an index so a failed growth leaves no
    // dangling index when ForEach proceeds to the next input.
    try self.seen.Reserve(1)
    held := try self.arena.Dup(line)
    stored := if self.keying.fold {
        try self.arena.Dup(key)
    } else if self.keying.field > 0 {
        Field(held, self.keying.field, self.keying.separator)
    } else {
        held
    }
    _ = try entry.Insert(stored, self.seen.Len())
    try self.seen.Push(Seen(line: held, count: 1))
}

UniqInput(c: &input.Ctx, st: mut UniqState, s: mut input.Streams, r: mut Reader): input.Error!void {
    var scratch := try Arena.New(c.heap)
    defer scratch.Free()
    if st.filter.zero {
        var records := try input.RecordSource.New(c.arena, r, 0, st.size)
        for line := try records.Next(&scratch) {
            try st.Take(&scratch, s, line)
            scratch.Reset()
        }
        return
    }
    var lines := try input.LineSource.New(c.arena, r, st.size)
    for line := try lines.Next(&scratch) {
        try st.Take(&scratch, s, line)
        scratch.Reset()
    }
}

/// Writes what is still held at the end of the input: the last run, or
/// every distinct line in global mode.
Finish(w: mut Writer, st: &UniqState): WriteError!void {
    if st.global {
        try EmitDistinct(w, &st.seen, &st.filter)
        return
    }
    try EmitRun(w, st.line.Str(), st.run, &st.filter)
}
