// Why: some consumers read structured records directly while others tail
// a file. The two paths should preserve the same typed fields.
// What: emit one audit event in JSON. A simulated clock and file keep the
// report reproducible and avoid changing files in the working directory.
// How: bound label length and reject non-finite values before formatting.
// The file reader also parses the completed line and checks its contents.

import std.log
import std.math
import std.json
import std.fs
import std.sim
import std.time

Numeric(field: log.FieldValue): bool {
    match field {
        log.FieldValue.Int(..) | log.FieldValue.Float(..) { return true }
        _ { return false }
    }
}

Direct(sys: &System, attrs: []log.Field): Problem!void {
    var w := sys.Stdout()
    var logger := log.Logger.NewJson(mut w, log.Level.Info)
    try logger.Json(log.Level.Info, "reading", attrs)
    try w.Flush()
}

Timestamped(sys: &System, world: mut sim.Sim, attrs: []log.Field): Problem!void {
    var w := sys.Stdout()
    var logger := log.Logger.NewJsonTimed(
        world.Io(),
        mut w,
        log.Level.Info,
    ).WithFormat(log.LogFormat.Json)
    world.Advance(time.Millis(250))
    try logger.Json(log.Level.Info, "reading", attrs)
    try w.Flush()
}

Stored(sys: &System, a: &Arena, world: mut sim.Sim, attrs: []log.Field, label: str): Problem!void {
    io := world.Io()
    file := fs.Create(io, "readings.jsonl") else fail Inconsistent
    lock := Mutex[fs.File].New(file)
    sink := log.ToFile(&lock, log.Level.Info).WithFormat(log.LogFormat.Json).WithClock(io)
    world.Advance(time.Millis(250))
    sink.Json(io, log.Level.Info, "reading", attrs) else {
        lock.Into().Abandon()
        fail WriteError
    }
    f := lock.Into()
    f.Close(io) else {
        f.Abandon()
        fail WriteError
    }
    line := fs.ReadText(a, io, "readings.jsonl") else fail Inconsistent
    record := try json.ParseDom(a, line)
    source := record.Get("meter") else fail Inconsistent
    decoded := source.Str() else fail Inconsistent
    if decoded != label { fail Inconsistent }
    try sys.Print("{line}", (line))
}

Audit(sys: &System, a: &Arena): Problem!void {
    args := sys.args
    if args.Len() != 5 || args[3].Len() == 0 || args[3].Len() > 128 { fail Invalid }
    label := args[3]
    v := args[4].ParseFloat() else fail Invalid
    if !math.IsFinite(v) { fail Invalid }
    attrs := [
        log.Field.Str("meter", label),
        log.Field.Int("bytes", Cast[i64](label.Len())),
        log.Field.Bool("negative", v < 0.0),
        log.Field.Float("value", v),
    ]
    if !Numeric(attrs[1].value) || !Numeric(attrs[3].value) { fail Inconsistent }
    if args[2] == "plain" {
        try Direct(sys, &attrs)
        return
    }
    var world := try sim.Sim.New(a, 1234)
    defer world.Free()
    match args[2] {
        "clock" { try Timestamped(sys, mut world, &attrs) }
        "sink" { try Stored(sys, a, mut world, &attrs, label) }
        _ { fail Invalid }
    }
}
