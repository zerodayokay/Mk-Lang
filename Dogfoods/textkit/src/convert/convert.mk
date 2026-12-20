// Why: text arrives in legacy encodings.
// What: Convert, ConvertOptions and the labels listing.
// How: decodes through std.encoding's WHATWG decoders and writes UTF-8 or
// another encoding, or a hex or base64 dump.

import std.cli
import std.encoding
import src.input

/// `textkit convert`: converts text between the encodings of the WHATWG
/// Encoding Standard, in the manner of iconv.
struct ConvertOptions {
    /// The input's encoding, a supported WHATWG label, utf-32le or utf-32be (default utf-8)
    export from: ?str
    /// The output's encoding, a supported WHATWG label, utf-32le or utf-32be (default utf-8)
    export to: ?str
    /// Stop at the first malformed byte instead of writing U+FFFD; reads each input whole
    export strict: bool
    /// Write the output bytes as raw, hex, base64 or percent (default raw)
    export dump: ?str
    /// Print the encoding each line of the input names, instead of converting
    export labels: bool
    /// The read buffer, in bytes (default 16384)
    export buffer: ?int
    /// With --strict, the most bytes to read, all inputs together (default 8388608)
    export limit: ?int
    /// Files to read; none, or -, is standard input
    export files: []str
}

gen cli.Args(ConvertOptions)

struct ConvertState {
    from: encoding.Encoding
    to: encoding.Encoding
    strict: bool
    size: int
    limit: int
    dump: Dumper
    bad: int
}

/// Runs `textkit convert` with `args`. Returns the exit status.
export Convert(c: &input.Ctx, s: mut input.Streams, stdin: mut Reader, args: []str): int {
    synopsis := "convert [--from label] [--to label] [--strict] [--dump raw|hex|base64|percent] [--labels] [--buffer n] [--limit bytes] [file...]"
    if input.WantsHelp(args) {
        return input.Help(s, synopsis, ConvertOptions.Usage)
    }
    opts := ConvertOptions.Parse(c.arena, args) else e {
        return input.BadArgs(s, "convert", args, &e, ConvertOptions.Usage)
    }
    size := input.Size(s, "convert", "--buffer", opts.buffer, input.BufferSize, 1) else {
        return input.Usage
    }
    if opts.labels {
        var labels := LabelsState(bad: 0)
        status := input.ForEach(
            c,
            s,
            stdin,
            opts.files,
            size,
            mut labels,
            fn(
                ctx: &input.Ctx,
                state: mut LabelsState,
                streams: mut input.Streams,
                reader: mut Reader,
                name_of: str,
            ): input.Error!void { try LabelsInput(ctx, state, streams, reader, name_of) },
        )
        return if labels.bad > 0 { input.Worse(status, input.Failed) } else { status }
    }
    limit := input.Size(s, "convert", "--limit", opts.limit, input.WholeLimit, 0) else {
        return input.Usage
    }
    from := input.LookupLabel(s, "convert", "--from", opts.from else { "utf-8" }) else {
        return input.Usage
    }
    to := input.LookupLabel(s, "convert", "--to", opts.to else { "utf-8" }) else return input.Usage
    // the Encoding Standard gives the replacement encoding a decoder only
    if to.Name() == "replacement" {
        Print(
            mut s.err,
            "textkit convert: --to {label}: the replacement encoding only decodes\n",
            (label: opts.to else { "" }),
        ) else {}
        return input.Usage
    }
    kind := ParseDump(opts.dump else { "raw" }) else {
        Print(
            mut s.err,
            "textkit convert: --dump must be raw, hex, base64 or percent, not {d}\n",
            (d: opts.dump else { "" }),
        ) else {}
        return input.Usage
    }
    var st := ConvertState(
        from,
        to,
        strict: opts.strict,
        size,
        limit,
        dump: Dumper.New(kind),
        bad: 0,
    )
    var status := input.ForEach(
        c,
        s,
        stdin,
        opts.files,
        size,
        mut st,
        fn(
            ctx: &input.Ctx,
            state: mut ConvertState,
            streams: mut input.Streams,
            reader: mut Reader,
            name_of: str,
        ): input.Error!void { try ConvertInput(ctx, state, streams, reader, name_of) },
    )
    st.dump.Finish(c.arena, mut s.out) else e {
        input.Report(s, "output", &e)
        return match e {
            OutOfMemory { input.NoMemory }
            WriteError { input.Failed }
        }
    }
    if st.bad > 0 {
        status = input.Worse(status, input.Failed)
    }
    return status
}

/// Decodes one input a piece at a time. Strict mode withholds all output
/// until the input passes validation. An unencodable scalar stops output
/// at that scalar in either mode. The next input is still read.
ConvertInput(
    c: &input.Ctx,
    st: mut ConvertState,
    s: mut input.Streams,
    r: mut Reader,
    name: str,
): input.Error!void {
    var scratch := try Arena.New(c.heap)
    defer scratch.Free()
    if st.strict {
        try st.StrictInput(&scratch, c.heap.Alloc(), s, r, name)
        return
    }
    buf := try scratch.Slice[u8](st.size)
    var step := try scratch.Sub()
    defer step.Free()
    var decoder := st.from.Decoder()
    // scalars written so far, to place a scalar the output cannot encode
    var seen := 0
    for {
        n := try r.Read(buf)
        last := n == 0
        decoded := try decoder.Push(&step, buf[..n], last)
        next := try st.Emit(&step, s, decoded, name, seen)
        seen = next else return
        step.Reset()
        if last {
            return
        }
    }
}

// Stage the decoded text only. Even after an encoding error, finish
// reading this input so the byte budget, read errors and the exact-limit
// probe have the same meaning for every refill size.
ConvertState.StrictInput(
    mut self,
    a: &Arena,
    alloc: &Alloc,
    s: mut input.Streams,
    r: mut Reader,
    name: str,
): input.Error!void {
    cap := if self.size < input.BufferSize { self.size } else { input.BufferSize }
    size := if self.limit < cap { self.limit + 1 } else { cap }
    buf := try a.Slice[u8](size)
    dst := try a.Slice[u8](3 * (size + 3))
    var decoded := HeapText.New(alloc)
    defer decoded.Free(alloc)
    var d := self.from.StrictDecoder()
    var left := self.limit
    var bad := -1
    for {
        want := if left < size { left + 1 } else { size }
        n := try r.Read(mut buf[..want])
        if n > left {
            fail input.TooLarge(limit: self.limit)
        }
        left -= n
        if bad < 0 {
            match StrictPart(mut d, dst, buf[..n]) {
                ok(part) { try decoded.Push(alloc, part) }
                err(encoding.BadInput(offset)) { bad = offset }
                // The stream fits limit and dst holds the standard's maximum.
                err(encoding.TooLarge) { Panic("strict decoder exceeded its output bound") }
            }
        }
        if n == 0 {
            break
        }
    }
    self.limit = left
    if bad >= 0 {
        s.out.Flush() else {}
        Print(
            mut s.err,
            "textkit: {name}: malformed {f} at byte {bad}\n",
            (name, f: self.from.Name(), bad),
        ) else {}
        self.bad += 1
        return
    }
    if self.to.Name() == "UTF-8" {
        try self.dump.Write(a, mut s.out, decoded.Str().AsBytes())
        return
    }
    _ = try self.Emit(a, s, decoded.Str(), name, 0)
}

// Only a zero-byte read from the nonempty buffer signals EOF.
StrictPart(
    d: mut encoding.StrictDecoder,
    dst: mut []u8,
    chunk: []u8,
): encoding.BadInput|encoding.TooLarge!str from dst {
    if chunk.Len() == 0 {
        return try d.Finish(dst)
    }
    return try d.Push(dst, chunk)
}

/// Encodes `decoded`, the scalars after the first `seen` of the input, and
/// writes the bytes. Returns the number of scalars seen after it, or `none`
/// after reporting a scalar the output encoding has no bytes for, once the
/// bytes of the scalars before it are written, as iconv does.
ConvertState.Emit(
    mut self,
    a: &Arena,
    s: mut input.Streams,
    decoded: str,
    name: str,
    seen: int,
): OutOfMemory|WriteError!?int {
    bytes := self.to.Encode(a, decoded) else e {
        return match e {
            OutOfMemory { fail OutOfMemory }
            encoding.BadInput(offset) {
                // every scalar before offset has bytes, so this cannot fail the same way
                before := try self.Emit(a, s, decoded[..offset], name, seen)
                at := (before else { seen }) + 1
                var code: u32 = 0
                for ch in decoded[offset..].Scalars() {
                    code = u32(ch)
                    break
                }
                try s.out.Flush()
                Print(
                    mut s.err,
                    "textkit: {name}: U+{code:04X}, scalar {at}, has no bytes in {t}\n",
                    (name, code, at, t: self.to.Name()),
                ) else {}
                self.bad += 1
                none
            }
            _ {
                input.Report(s, name, &e)
                self.bad += 1
                none
            }
        }
    }
    try self.dump.Write(a, mut s.out, bytes)
    return some(seen + Scalars(decoded))
}

/// The number of scalars in `s`.
Scalars(s: str): int {
    var n := 0
    for _ in s.Scalars() {
        n += 1
    }
    return n
}

struct LabelsState {
    // lines naming no encoding textkit converts
    bad: int
}

/// Prints `label<tab>name` for each line of `r` that holds a label of the
/// Encoding Standard textkit converts; a line holding any other label is
/// reported with why, and counted. Blank lines are skipped.
LabelsInput(
    c: &input.Ctx,
    st: mut LabelsState,
    s: mut input.Streams,
    r: mut Reader,
    name: str,
): input.Error!void {
    var scratch := try Arena.New(c.heap)
    defer scratch.Free()
    var lines := try input.LineSource.New(c.arena, r, input.BufferSize)
    for line := try lines.Next(&scratch) {
        label := line.Trim()
        if label.Len() == 0 {
            scratch.Reset()
            continue
        }
        found := encoding.Lookup(label) else e {
            try s.out.Flush()
            Print(
                mut s.err,
                "textkit: {name}:{n}: {label}: {p}\n",
                (name, n: lines.LineNumber(), label, p: input.Problem(&e)),
            ) else {}
            st.bad += 1
            scratch.Reset()
            continue
        }
        try Print(mut s.out, "{label}\t{n}\n", (label, n: found.Name()))
        scratch.Reset()
    }
}
