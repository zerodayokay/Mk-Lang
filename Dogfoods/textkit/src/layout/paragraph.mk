// Why: a mixed-direction paragraph can wrap in the right place and
// still display the wrong punctuation or reset trailing spaces wrongly.
// What: textkit layout reports byte ranges in decoded UTF-8, line widths
// and visual runs. It never emits the input's directional controls.
// How: break at Unicode line opportunities that are also grapheme
// boundaries. Resolve levels once per paragraph, then reorder each line.

import src.input
import std.cli
import std.encoding
import std.encoding.cjk
import std.text

struct LayoutOptions {
    /// The maximum columns before wrapping at a legal break (default 80)
    export columns: ?int
    /// Choose auto, ltr or rtl for the paragraph direction
    export direction: ?str
    /// Source encoding, including multi-byte CJK labels (default utf-8)
    export from: ?str
    /// Maximum input bytes per file (default 8388608)
    export limit: ?int
    /// Files to read, or - for standard input
    export files: []str
}

gen cli.Args(LayoutOptions)

struct Plan {
    width: int
    dir: text.Direction
    src: encoding.Encoding
    limit: int
}

/// Reports layout decisions without drawing direction-sensitive text.
/// Returns the same input, usage and write statuses as width.
export Inspect(c: &input.Ctx, s: mut input.Streams, stdin: mut Reader, args: []str): int {
    if input.WantsHelp(args) {
        return input.Help(
            s,
            "layout [--columns n] [--direction auto|ltr|rtl] [--from label] [--limit bytes] [file...]",
            LayoutOptions.Usage,
        )
    }
    opts := LayoutOptions.Parse(c.arena, args) else e {
        return input.BadArgs(s, "layout", args, &e, LayoutOptions.Usage)
    }
    width := input.Size(s, "layout", "--columns", opts.columns, 80, 1) else return input.Usage
    limit := input.Size(
        s,
        "layout",
        "--limit",
        opts.limit,
        input.WholeLimit,
        0,
    ) else return input.Usage
    dir := match opts.direction else { "auto" } {
        "auto" { text.Direction.Auto }
        "ltr" { text.Direction.Ltr }
        "rtl" { text.Direction.Rtl }
        _ {
            s.err.Str("textkit layout: --direction expects auto, ltr or rtl\n") else {}
            return input.Usage
        }
    }
    label := opts.from else { "utf-8" }
    src := input.FixedUnicode(label) else {
        cjk.Lookup(label) else {
            s.err.Str("textkit layout: unknown source encoding\n") else {}
            return input.Usage
        }
    }
    var plan := Plan(width, dir, src, limit)
    return input.ForEach(c, s, stdin, opts.files, input.BufferSize, mut plan, LayoutInput)
}

LayoutInput(
    ctx: &input.Ctx,
    plan: mut Plan,
    s: mut input.Streams,
    r: mut Reader,
    name: str,
): input.Error!void {
    _ = name
    var file := try Arena.New(ctx.heap)
    defer file.Free()
    bytes := try input.ReadWhole(&file, r, plan.limit)
    decoded := try plan.src.DecodeKeepBom(&file, bytes)
    var scratch := try Arena.New(ctx.heap)
    defer scratch.Free()
    var bounds := text.ParagraphBounds(decoded)
    var start := bounds.Next() else return
    for end := bounds.Next() {
        try Paragraph(&scratch, mut s.out, decoded[start..end], start, plan.dir, plan.width)
        start = end
        scratch.Reset()
    }
}

// Keep an overlong word intact. Scanning the same long word again at
// every break would make narrow columns quadratic in the input size.
Paragraph(
    a: &Arena,
    out: mut Writer,
    p: str,
    base: int,
    dir: text.Direction,
    width: int,
): input.Error!void {
    levels := try text.BidiLevels(a, p, dir)
    try Print(
        mut out,
        "paragraph {base}..{end} base={level}\n",
        (base, end: base + p.Len(), level: levels.Base()),
    )
    var breaks := text.LineBreaks(p)
    var clusters := text.Graphemes(p)
    var boundary := 0
    var start := 0
    var prev := 0
    var columns := 0
    var buf: [160]u8 = Zero()
    var row := text.Capped.New(mut buf)
    for next := breaks.Next() {
        for boundary < next.at {
            cluster := clusters.Next() else { Panic("missing grapheme boundary") }
            boundary += cluster.Len()
        }
        if boundary != next.at && !next.mandatory { continue }
        part := text.Width(p[prev..next.at])
        if prev > start && columns + part > width {
            try Describe(a, mut out, mut row, p, &levels, base, start, prev, columns, false)
            start = prev
            columns = 0
        }
        columns += part
        prev = next.at
        if next.mandatory || next.at == p.Len() {
            try Describe(
                a,
                mut out,
                mut row,
                p,
                &levels,
                base,
                start,
                next.at,
                columns,
                next.mandatory,
            )
            start = next.at
            columns = 0
        }
    }
}

Describe(
    a: &Arena,
    out: mut Writer,
    row: mut text.Capped,
    p: str,
    levels: &text.Levels,
    base: int,
    start: int,
    end: int,
    columns: int,
    hard: bool,
): input.Error!void {
    try Print(
        mut out,
        "  line {lo}..{hi} columns={columns} mandatory={hard}\n",
        (lo: base + start, hi: base + end, columns, hard),
    )
    var line := try a.Sub()
    defer line.Free()
    runs := try levels.Line(&line, start, end)
    for run in runs {
        try DescribeRun(mut row, p, levels, base, &run)
        Assert(row.Dropped() == 0)
        try out.Bytes(row.Bytes())
    }
}

// Each run row contains only ASCII labels, two nonnegative byte offsets,
// two one-byte levels and a count. It fits even with 19-digit offsets.
DescribeRun(
    row: mut text.Capped,
    p: str,
    levels: &text.Levels,
    base: int,
    run: &text.Run,
): WriteError!void {
    var mirrors := 0
    if (run.level & 1) != 0 {
        for ch in p[run.start..run.end].Scalars() {
            if text.Mirror(ch).IsSome() { mirrors += 1 }
        }
    }
    row.Reset()
    var writer := row.Writer()
    try Print(
        mut writer,
        "    run {start}..{end} first={first} level={level} mirrors={mirrors}\n",
        (
            start: base + run.start,
            end: base + run.end,
            first: levels.At(run.start),
            level: run.level,
            mirrors,
        ),
    )
}
