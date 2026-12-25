// Why: structured JSON logging must produce strict RFC 8259 JSON without
// injection on arbitrary keys/values, honor Io-routed timestamps, and handle
// > 4 KiB messages safely on both Logger and Sink.
//
// What: tests for LogFormat.Json, Field (Str, Int, Bool, Float), Logger.NewJson,
// Logger.NewJsonTimed, Logger.WithFormat, Logger.Json, Sink.WithFormat,
// Sink.WithClock and Sink.Json, validated end-to-end with std.json.ParseDom.
//
// How: each block captures formatted lines into a Text or a simulated file,
// parses every line with std.json.ParseDom, and checks decoded values and bounds.

import std.fs
import std.json
import std.sim
import std.time

JsonBool(v: &json.DomValue, key: str): bool {
    g := v.Get(key) else return false
    return match g {
        .Bool(b) { *b }
        _ { false }
    }
}

JsonIsNull(v: &json.DomValue, key: str): bool {
    g := v.Get(key) else return false
    return match g {
        .Null { true }
        _ { false }
    }
}

test "Logger.Json writes valid RFC 8259 JSON with all Field kinds and respects level filter" (sys: &System) {
    var t := Text.New(sys.arena)
    var w := t.Writer()
    var lg := Logger.NewJson(mut w, Level.Info)
    zero := 0.0
    pos_inf := 1.0 / zero
    neg_inf := -1.0 / zero
    nan := zero / zero
    fs_drop: [1]Field = [Field.Int("n", 1)]
    try lg.Json(Level.Debug, "dropped", fs_drop[..])
    attrs: [7]Field = [
        Field.Str("service", "gateway"),
        Field.Int("status", 200),
        Field.Int("delta", -42),
        Field.Bool("ok", true),
        Field.Float("latency_ms", 12.5),
        Field.Float("bad_nan", nan),
        Field.Float("bad_inf", pos_inf),
    ]
    try lg.Json(Level.Warn, "request finished", attrs[..])
    f_ninf: [1]Field = [Field.Float("neg_inf", neg_inf)]
    try lg.Json(Level.Error, "overflow", f_ninf[..])
    try w.Flush()

    text := t.Done()
    var count := 0
    for line in text.Lines() {
        v := try json.ParseDom(sys.arena, line)
        if count == 0 {
            lvl := v.Get("level").Must().Str().Must()
            Assert(lvl == "WARN")
            msg := v.Get("msg").Must().Str().Must()
            Assert(msg == "request finished")
            Assert(v.Get("service").Must().Str().Must() == "gateway")
            Assert(v.Get("status").Must().Int().Must() == 200)
            Assert(v.Get("delta").Must().Int().Must() == -42)
            Assert(JsonBool(&v, "ok"))
            Assert(v.Get("latency_ms").Must().Float().Must() == 12.5)
            // NaN and +Inf must serialize as JSON null.
            Assert(JsonIsNull(&v, "bad_nan") && JsonIsNull(&v, "bad_inf"))
        } else if count == 1 {
            Assert(v.Get("level").Must().Str().Must() == "ERROR")
            Assert(v.Get("msg").Must().Str().Must() == "overflow")
            Assert(JsonIsNull(&v, "neg_inf"))
        }
        count += 1
    }
    Assert(count == 2)
}

test "JSON escaping prevents injection on quotes, backslashes, newlines and all control bytes" (sys: &System) {
    // Build a string containing quotes, backslashes, all control chars 0x00..0x1F,
    // and a JSON injection payload attempting to smuggle an "admin":true key.
    var raw_inj := try sys.arena.Slice[u8](64)
    var k := 0
    for b in 0..32 {
        raw_inj[k] = Trunc[u8](b)
        k += 1
    }
    suffix := "\",\"admin\":true,\\end".AsBytes()
    (mut raw_inj[k..k + suffix.Len()]).CopyFrom(suffix)
    k += suffix.Len()
    evil := try str.From(raw_inj[0..k])

    ctrl_bytes: [5]u8 = [0x76, 0x0D, 0x09, 0x08, 0x0C]
    ctrl_val := try str.From(&ctrl_bytes)
    var t := Text.New(sys.arena)
    var w := t.Writer()
    var lg := Logger.NewJson(mut w, Level.Debug)
    fs_evil: [2]Field = [
        Field.Str("user", evil),
        Field.Str("k\"\\\n", ctrl_val),
    ]
    try {
        lg.Json(Level.Info, evil, fs_evil[..])
        // Also test Print-formatted Logger.Info in Format.Json against injection.
        lg.Info("actor={u}", (u: evil))
        w.Flush()
    }

    text := t.Done()
    var lines := 0
    for line in text.Lines() {
        // Must contain zero raw unescaped control chars below 0x20.
        for b in line.AsBytes() {
            Assert(b >= 0x20)
        }
        v := try json.ParseDom(sys.arena, line)
        // The smuggled "admin" key must NOT exist as a top-level object member.
        Assert(v.Get("admin").IsNone())
        if lines == 0 {
            Assert(v.Get("msg").Must().Str().Must() == evil)
            Assert(v.Get("user").Must().Str().Must() == evil)
            Assert(v.Get("k\"\\\n").Must().Str().Must() == ctrl_val)
        } else {
            expected := try sys.arena.Fmt("actor={evil}", (evil))
            Assert(v.Get("msg").Must().Str().Must() == expected)
        }
        lines += 1
    }
    Assert(lines == 2)
}

test "Logger.NewJsonTimed and WithFormat route timestamps deterministically through Io" (sys: &System) {
    var s := try sim.Sim.New(sys.arena, 5)
    defer s.Free()
    io := s.Io()
    var t := Text.New(sys.arena)
    var w := t.Writer()
    var lg := Logger.NewJsonTimed(io, mut w, Level.Info)
    s.Advance(time.Millis(1250))
    fs_ts: [1]Field = [Field.Bool("sim", true)]
    try lg.Json(Level.Info, "tick", fs_ts[..])
    s.Advance(time.Millis(500))
    try lg.Info("second {n}", (n: 2))
    try w.Flush()

    text := t.Done()
    var i := 0
    var ts0 := 0.0
    var ts1 := 0.0
    for line in text.Lines() {
        v := try json.ParseDom(sys.arena, line)
        ts := v.Get("ts").Must().Float().Must()
        if i == 0 {
            ts0 = ts
            Assert(JsonBool(&v, "sim"))
        } else {
            ts1 = ts
            Assert(v.Get("msg").Must().Str().Must() == "second 2")
        }
        i += 1
    }
    Assert(i == 2)
    Assert(ts0 >= 1.25 && ts0 < 1.30)
    Assert(ts1 >= 1.75 && ts1 < 1.80)
}

test "Logger JSON handles messages well past 4 KiB without truncation or panics" (sys: &System) {
    // Construct an 8 KiB+ message mixing ASCII, quotes, newlines and 4-byte UTF-8.
    var big := Text.New(sys.arena)
    for i in 0..800 {
        if i % 3 == 0 {
            try big.Push("🚀\"line\\n")
        } else {
            try big.Push("abcdefghijkl")
        }
    }
    msg := big.Str()
    Assert(msg.Len() > 8192)

    var t := Text.New(sys.arena)
    var w := t.Writer()
    var lg := Logger.New(mut w, Level.Info).WithFormat(LogFormat.Json)
    extra: [1]Field = [Field.Str("payload", msg)]
    try {
        lg.Json(Level.Info, msg, extra[..])
        lg.Info("{m}", (m: msg))
        w.Flush()
    }

    text := t.Done()
    var lines := 0
    for line in text.Lines() {
        v := try json.ParseDom(sys.arena, line)
        Assert(v.Get("msg").Must().Str().Must() == msg)
        if lines == 0 {
            Assert(v.Get("payload").Must().Str().Must() == msg)
        }
        lines += 1
    }
    Assert(lines == 2)
}

test "Sink.Json and Format.Json emit atomic RFC 8259 JSON and safely truncate > 4 KiB records" (sys: &System) {
    var s := try sim.Sim.New(sys.arena, 11)
    defer s.Free()
    io := s.Io()
    f := try fs.Create(io, "events.jsonl")
    m := Mutex[fs.File].New(f)
    onerr m.Into().Abandon()
    sink := ToFile(&m, Level.Info).WithFormat(LogFormat.Json).WithClock(io)

    // 1) Normal structured record with Io timestamp.
    s.Advance(time.Millis(250))
    ok_fields: [2]Field = [Field.Str("route", "/orders"), Field.Int("code", 201)]
    try sink.Json(io, Level.Info, "created", ok_fields[..])

    // 2) > 4 KiB message containing quotes and multi-byte UTF-8 across boundary.
    var big := Text.New(sys.arena)
    for _ in 0..1500 {
        try big.Push("é\"x")
    }
    Assert(big.Str().Len() > 5000)
    try sink.Json(io, Level.Warn, big.Str(), ok_fields[..])

    // 3) > 4 KiB Print-formatted record in Format.Json.
    try sink.Error(io, "dump={b}", (b: big.Str()))

    // 4) Record whose message fits but whose fields exceed 4 KiB.
    many: [120]Field = [Field.Str("field_name_long", "field_value_long_0123456789"); 120]
    try sink.Json(io, Level.Info, "short msg", many[..])

    var file := m.Into()
    onerr file.Abandon()
    try file.Close(io)

    text := try fs.ReadText(sys.arena, io, "events.jsonl")
    var idx := 0
    for line in text.Lines() {
        // Every Sink record (+ newline) stays within RecordMax (4,096 bytes).
        Assert(line.Len() + 1 <= RecordMax)
        v := try json.ParseDom(sys.arena, line)
        Assert(v.Get("ts").Must().Float().Must() >= 0.25)
        if idx == 0 {
            Assert(v.Get("level").Must().Str().Must() == "INFO")
            Assert(v.Get("msg").Must().Str().Must() == "created")
            Assert(v.Get("route").Must().Str().Must() == "/orders")
            Assert(v.Get("code").Must().Int().Must() == 201)
            Assert(v.Get("truncated").IsNone())
        } else if idx == 1 {
            Assert(v.Get("level").Must().Str().Must() == "WARN")
            Assert(JsonBool(&v, "truncated"))
        } else if idx == 2 {
            Assert(v.Get("level").Must().Str().Must() == "ERROR")
            Assert(JsonBool(&v, "truncated"))
        } else if idx == 3 {
            Assert(v.Get("msg").Must().Str().Must() == "short msg")
            Assert(JsonBool(&v, "truncated"))
        }
        idx += 1
    }
    Assert(idx == 4)
}

test "Sink.Json emits valid RFC 8259 JSON at every length across the 4 KiB boundary" (sys: &System) {
    var s := try sim.Sim.New(sys.arena, 13)
    defer s.Free()
    io := s.Io()
    f := try fs.Create(io, "boundary.jsonl")
    m := Mutex[fs.File].New(f)
    onerr m.Into().Abandon()
    sink := ToFile(&m, Level.Info).WithFormat(LogFormat.Json)

    var pad := Text.New(sys.arena)
    for _ in 0..4120 {
        try pad.Push("a")
    }
    full := pad.Str()
    empty_fields: [0]Field = []
    one_field: [1]Field = [Field.Str("k", "v")]

    var count := 0
    for n in 4000..4121 {
        msg := full[0..n]
        try sink.Json(io, Level.Info, msg, empty_fields[..])
        try sink.Json(io, Level.Info, msg, one_field[..])
        count += 2
    }

    var file := m.Into()
    onerr file.Abandon()
    try file.Close(io)

    text := try fs.ReadText(sys.arena, io, "boundary.jsonl")
    var parsed := 0
    for line in text.Lines() {
        Assert(line.Len() + 1 <= RecordMax)
        v := try json.ParseDom(sys.arena, line)
        Assert(v.Get("level").Must().Str().Must() == "INFO")
        Assert(v.Get("msg").Must().Str().IsSome())
        parsed += 1
    }
    Assert(parsed == count)
}
