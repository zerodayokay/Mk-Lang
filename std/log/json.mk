// Why: services and developer tools need structured, machine-parseable JSON
// log lines (RFC 8259) with safe string escaping, Io-routed timestamps, and
// arbitrary-length or bounded-sink safety without heap allocation or unsafe.
//
// What: LogFormat (Text, Json), Field (Str, Int, Bool, Float), FieldValue,
// Logger.NewJson, Logger.NewJsonTimed, Logger.WithFormat, Logger.Json,
// Sink.WithFormat, Sink.WithClock, Sink.Json, and the RFC 8259 JSON line
// and capped-sink formatters.
//
// How: Logger streams JSON through LinePort (log.mk) with a stack-buffered
// JsonEscPort so messages of any length (> 4 KiB included) write whole and
// properly escaped with zero allocation. Sink formats into its 4 KiB stack
// buffer through JsonBuf, advancing a safe-boundary cursor only after whole
// UTF-8 scalars, complete escapes or complete fields so a record over 4 KiB
// closes cleanly with ,"truncated":true}\n as valid RFC 8259 JSON.

import std.core

// ASCII and RFC 8259 control byte constants.
const AsciiQuote: u8 = 0x22
const AsciiBackslash: u8 = 0x5C
const AsciiCtrlLimit: u8 = 0x20
const AsciiBackspace: u8 = 0x08
const AsciiTab: u8 = 0x09
const AsciiLf: u8 = 0x0A
const AsciiFormFeed: u8 = 0x0C
const AsciiCr: u8 = 0x0D
const AsciiZero: u8 = 0x30
const AsciiDot: u8 = 0x2E
const AsciiUtf8Mask: u8 = 0x80
const AsciiUtf8ContMask: u8 = 0xC0

// Stack buffer sizes and reserved JSON truncation tail room.
const JsonEscBufLen: int = 128
const JsonTruncTailInStr: str = "\",\"truncated\":true}\n"
const JsonTruncTailField: str = ",\"truncated\":true}\n"
const JsonCloseObj: str = "}\n"
const JsonHexDigits: str = "0123456789abcdef"

// Timestamp scaling constants.
const NanosPerSec: i64 = 1_000_000_000
const NanosPerMicro: i64 = 1_000
const StampMicroDigits: int = 6

/// Output format of a Logger or Sink.
export enum LogFormat {
    /// Human-readable text lines (`LEVEL message`).
    Text
    /// One compact RFC 8259 JSON object per line.
    Json
}

/// Value carried by a structured JSON log Field.
export enum FieldValue {
    /// A UTF-8 string value.
    Str(s: str)
    /// A signed 64-bit integer value.
    Int(i: i64)
    /// A boolean value.
    Bool(b: bool)
    /// A floating-point value (NaN and infinities serialize as JSON null).
    Float(f: f64)
}

/// One structured key-value pair for JSON log records. Make one with
/// Field.Str, Field.Int, Field.Bool or Field.Float.
export struct Field {
    /// The JSON member key.
    export key: str
    /// The JSON member value.
    export value: FieldValue
}

/// A string-valued structured log field. O(1); allocates nothing.
export Field.Str(key: str, value: str): Field from key, value {
    return Field(key, value: FieldValue.Str(s: value))
}

/// A signed 64-bit integer structured log field. O(1); allocates nothing.
export Field.Int(key: str, value: i64): Field from key {
    return Field(key, value: FieldValue.Int(i: value))
}

/// A boolean structured log field. O(1); allocates nothing.
export Field.Bool(key: str, value: bool): Field from key {
    return Field(key, value: FieldValue.Bool(b: value))
}

/// A floating-point structured log field (NaN and infinities serialize as
/// JSON null to preserve RFC 8259 validity). O(1); allocates nothing.
export Field.Float(key: str, value: f64): Field from key {
    return Field(key, value: FieldValue.Float(f: value))
}

/// A logger that writes compact RFC 8259 JSON lines to w and drops calls below
/// level. O(1); allocates nothing.
export Logger.NewJson(w: mut Writer, level: Level): Logger from w {
    return Logger(w, level, clock: none, start: 0, format: LogFormat.Json)
}

/// A JSON logger whose records start with `"ts":S.UUUUUU` read from io's
/// monotonic clock relative to creation time. O(1); allocates nothing.
export Logger.NewJsonTimed(io: Io, w: mut Writer, level: Level): Logger from w {
    return Logger(w, level, clock: some(io), start: core.IoNow(io).value, format: LogFormat.Json)
}

/// Returns this logger configured to emit lines in format (LogFormat.Text or
/// LogFormat.Json). O(1); allocates nothing.
export Logger.WithFormat(self, format: LogFormat): Logger from self {
    Logger(w, level, clock, start, ..) := self
    return Logger(w, level, clock, start, format)
}

/// Writes one structured RFC 8259 JSON line at level with message msg and
/// arbitrary key-value fields, unless level is below the logger's level.
/// Streams through the logger's Writer without truncation for arbitrarily
/// long messages. Fails with WriteError when w fails. O(output bytes);
/// allocates nothing.
export Logger.Json(mut self, level: Level, msg: str, attrs: []Field): WriteError!void {
    if Rank(level) < Rank(self.level) {
        return
    }
    try JsonFieldsLine(mut self.w, self.clock, self.start, level, msg, attrs)
}

/// Returns this sink configured to emit records in format (LogFormat.Text or
/// LogFormat.Json). O(1); allocates nothing.
export Sink.WithFormat(self, format: LogFormat): Sink from self {
    return Sink(file: self.file, stream: self.stream, least: self.least, emit: self.emit, format,
        timed: self.timed, start: self.start)
}

/// Returns this sink configured to include Io-routed monotonic timestamps
/// relative to the instant io reads now. O(1); allocates nothing.
export Sink.WithClock(self, io: Io): Sink from self {
    return Sink(file: self.file, stream: self.stream, least: self.least, emit: self.emit, format: self.format,
        timed: true, start: core.IoNow(io).value)
}

/// Writes one structured RFC 8259 JSON record at level with message msg and
/// fields atomically through the sink (at most 4,096 bytes; longer records
/// truncate cleanly on a UTF-8 and JSON boundary with `"truncated":true`).
/// Dropped when level is below the sink's level. Fails with WriteError as
/// Sink.Log does. O(record bytes); allocates nothing.
export Sink.Json(&self, io: Io, level: Level, msg: str, attrs: []Field): WriteError!void {
    if Rank(level) < Rank(self.least) {
        return
    }
    var buf: [RecordMax]u8 = [0; RecordMax]
    n := FormatSinkJsonFields(mut buf, io, self.timed, self.start, level, msg, attrs)
    e := self.emit
    try e(self, io, buf[..n])
}

// LevelWord is the unpadded level name for JSON records.
LevelWord(l: Level): str {
    return match l {
        .Debug { "DEBUG" }
        .Info { "INFO" }
        .Warn { "WARN" }
        .Error { "ERROR" }
    }
}

// StampJson writes nanos as `S.UUUUUU` (no trailing space) for a JSON number.
StampJson(w: mut Writer, nanos: i64): WriteError!void {
    t: i64 = if nanos < 0 { 0 } else { nanos }
    secs := t / NanosPerSec
    var micros := (t % NanosPerSec) / NanosPerMicro
    var d: [7]u8 = [0; 7]
    d[0] = AsciiDot
    var k := StampMicroDigits
    for k > 0 {
        d[k] = Trunc[u8](micros % 10) + AsciiZero
        micros = micros / 10
        k -= 1
    }
    try secs.Format(w)
    try w.Bytes(&d)
}

// NeedsJsonEscape reports whether byte c must be escaped inside an RFC 8259
// JSON string literal.
NeedsJsonEscape(c: u8): bool {
    return c < AsciiCtrlLimit || c == AsciiQuote || c == AsciiBackslash
}

// WriteJsonEscape writes the RFC 8259 escape sequence for byte c to w.
WriteJsonEscape(w: mut Writer, c: u8): WriteError!void {
    if c == AsciiQuote {
        try w.Str("\\\"")
    } else if c == AsciiBackslash {
        try w.Str("\\\\")
    } else if c == AsciiBackspace {
        try w.Str("\\b")
    } else if c == AsciiFormFeed {
        try w.Str("\\f")
    } else if c == AsciiLf {
        try w.Str("\\n")
    } else if c == AsciiCr {
        try w.Str("\\r")
    } else if c == AsciiTab {
        try w.Str("\\t")
    } else {
        hex := JsonHexDigits.AsBytes()
        var u: [6]u8 = [
            AsciiBackslash,
            0x75,
            AsciiZero,
            AsciiZero,
            hex[int(c >> 4)],
            hex[int(c & 0x0F)],
        ]
        try w.Bytes(&u)
    }
}

// WriteJsonEscapedBytes writes b with strict RFC 8259 string escaping (without
// surrounding quotes) in unescaped runs.
WriteJsonEscapedBytes(w: mut Writer, b: []u8): WriteError!void {
    var start := 0
    for i in 0..b.Len() {
        c := b[i]
        if NeedsJsonEscape(c) {
            if i > start {
                try w.Bytes(b[start..i])
            }
            try WriteJsonEscape(w, c)
            start = i + 1
        }
    }
    if start < b.Len() {
        try w.Bytes(b[start..])
    }
}

// WriteJsonQuoted writes s as a quoted, RFC 8259 escaped JSON string.
WriteJsonQuoted(w: mut Writer, s: str): WriteError!void {
    try w.Str("\"")
    try WriteJsonEscapedBytes(w, s.AsBytes())
    try w.Str("\"")
}

// WriteJsonField writes `,"key":value` to w.
WriteJsonField(w: mut Writer, f: &Field): WriteError!void {
    try w.Str(",")
    try WriteJsonQuoted(w, f.key)
    try w.Str(":")
    match &f.value {
        .Str(s) {
            try WriteJsonQuoted(w, *s)
        }
        .Int(i) {
            try (*i).Format(w)
        }
        .Bool(b) {
            try w.Str(if *b { "true" } else { "false" })
        }
        .Float(f: fv) {
            v := *fv
            if v - v != 0.0 {
                try w.Str("null")
            } else {
                try v.Format(w)
            }
        }
    }
}

// JsonEscOut adapts a Writer so Print output is RFC 8259 escaped on the fly
// with zero allocation and no length cap.
view struct JsonEscOut {
    w: mut Writer
}

const JsonEscPort = core.WritePortMut[JsonEscOut].New(JsonEscWrite, JsonEscFlush)

JsonEscWrite(s: mut JsonEscOut, io: Io, b: []u8): WriteError!void {
    _ = io
    try WriteJsonEscapedBytes(mut s.w, b)
}

JsonEscFlush(s: mut JsonEscOut, io: Io): WriteError!void {
    _ = s
    _ = io
}

// JsonPrintLine formats Logger.Log in Format.Json through LinePort so lines of
// arbitrary length write cleanly with UTF-8 boundary preservation.
JsonPrintLine[A: Fields[Format] + Plain](
    w: mut Writer,
    clock: ?Io,
    start: i64,
    level: Level,
    const f: str,
    args: A,
): WriteError!void {
    var lb: [LineMax]u8 = [0; LineMax]
    wio := core.WriterIo(&w)
    var out := LineOut(w, held: [0; 3], n: 0)
    var lw := (&LinePort).Writer(wio, mut out, mut lb)
    try lw.Str("{")
    if io := clock {
        try lw.Str("\"ts\":")
        try StampJson(mut lw, core.IoNow(io).value - start)
        try lw.Str(",")
    }
    try lw.Str("\"level\":\"")
    try lw.Str(LevelWord(level))
    try lw.Str("\",\"msg\":\"")
    var eb: [JsonEscBufLen]u8 = [0; JsonEscBufLen]
    var esc := JsonEscOut(w: mut lw)
    var ew := (&JsonEscPort).Writer(wio, mut esc, mut eb)
    try Print(mut ew, f, args)
    try ew.Flush()
    try lw.Str("\"}\n")
    try lw.Flush()
    if out.n > 0 {
        rest := out.held
        try out.w.Bytes(rest[..out.n])
    }
}

// JsonFieldsLine formats Logger.Json through LinePort without truncation.
JsonFieldsLine(
    w: mut Writer,
    clock: ?Io,
    start: i64,
    level: Level,
    msg: str,
    attrs: []Field,
): WriteError!void {
    var lb: [LineMax]u8 = [0; LineMax]
    wio := core.WriterIo(&w)
    var out := LineOut(w, held: [0; 3], n: 0)
    var lw := (&LinePort).Writer(wio, mut out, mut lb)
    try lw.Str("{")
    if io := clock {
        try lw.Str("\"ts\":")
        try StampJson(mut lw, core.IoNow(io).value - start)
        try lw.Str(",")
    }
    try lw.Str("\"level\":\"")
    try lw.Str(LevelWord(level))
    try lw.Str("\",\"msg\":")
    try WriteJsonQuoted(mut lw, msg)
    for i in 0..attrs.Len() {
        try WriteJsonField(mut lw, &attrs[i])
    }
    try lw.Str("}\n")
    try lw.Flush()
    if out.n > 0 {
        rest := out.held
        try out.w.Bytes(rest[..out.n])
    }
}

// ---------------------------------------------------------------------------
// Bounded RFC 8259 JSON formatting for atomic Sink records (<= RecordMax).

// JsonBuf writes into a caller's stack buffer while tracking whether capacity
// was exceeded (cut). It never panics on overflow.
view struct JsonBuf {
    dst: mut []u8
    n: int
    lim: int
    cut: bool
}

JsonBuf.PutBytes(mut self, b: []u8): bool {
    if self.cut || b.Len() > self.lim - self.n {
        self.cut = true
        return false
    }
    (mut self.dst[self.n..self.n + b.Len()]).CopyFrom(b)
    self.n += b.Len()
    return true
}

JsonBuf.PutStr(mut self, s: str): bool {
    return self.PutBytes(s.AsBytes())
}

// PutEscaped writes RFC 8259 escaped bytes of b without ever splitting a UTF-8
// scalar or a JSON escape sequence when capacity is reached.
JsonBuf.PutEscaped(mut self, b: []u8): bool {
    var i := 0
    for i < b.Len() {
        if self.cut {
            return false
        }
        c := b[i]
        if NeedsJsonEscape(c) {
            if !self.PutEscByte(c) {
                return false
            }
            i += 1
            continue
        }
        // Keep multi-byte UTF-8 scalars whole on truncation.
        clen := if c < AsciiUtf8Mask { 1 } else { LeadLen(c) }
        end := if i + clen <= b.Len() { i + clen } else { b.Len() }
        if !self.PutBytes(b[i..end]) {
            return false
        }
        i = end
    }
    return true
}

JsonBuf.PutEscByte(mut self, c: u8): bool {
    if c == AsciiQuote {
        return self.PutStr("\\\"")
    }
    if c == AsciiBackslash {
        return self.PutStr("\\\\")
    }
    if c == AsciiBackspace {
        return self.PutStr("\\b")
    }
    if c == AsciiFormFeed {
        return self.PutStr("\\f")
    }
    if c == AsciiLf {
        return self.PutStr("\\n")
    }
    if c == AsciiCr {
        return self.PutStr("\\r")
    }
    if c == AsciiTab {
        return self.PutStr("\\t")
    }
    hex := JsonHexDigits.AsBytes()
    var u: [6]u8 = [
        AsciiBackslash,
        0x75,
        AsciiZero,
        AsciiZero,
        hex[int(c >> 4)],
        hex[int(c & 0x0F)],
    ]
    return self.PutBytes(&u)
}

// PutStamp appends monotonic S.UUUUUU to jb.
PutStampBuf(jb: mut JsonBuf, nanos: i64): bool {
    t: i64 = if nanos < 0 { 0 } else { nanos }
    secs := t / NanosPerSec
    var micros := (t % NanosPerSec) / NanosPerMicro
    var tmp: [32]u8 = [0; 32]
    var c := core.Capped.New(mut tmp)
    var w := c.Writer()
    secs.Format(mut w) else return false
    if !jb.PutBytes(c.Bytes()) {
        return false
    }
    var d: [7]u8 = [0; 7]
    d[0] = AsciiDot
    var k := StampMicroDigits
    for k > 0 {
        d[k] = Trunc[u8](micros % 10) + AsciiZero
        micros = micros / 10
        k -= 1
    }
    return jb.PutBytes(&d)
}

JsonBuf.PutTail(mut self, tail: str): int {
    return Put(mut self.dst[..], self.n, tail)
}

// PutFieldBuf appends `,"key":value` atomically; if it does not fit, rolls back
// jb.n to safe_end and marks jb.cut.
PutFieldBuf(jb: mut JsonBuf, f: &Field) {
    if jb.cut {
        return
    }
    safe := jb.n
    var ok := jb.PutStr(",\"") && jb.PutEscaped(f.key.AsBytes()) && jb.PutStr("\":")
    if ok {
        match &f.value {
            .Str(s) {
                ok = jb.PutStr("\"") && jb.PutEscaped((*s).AsBytes()) && jb.PutStr("\"")
            }
            .Int(i) {
                var tmp: [32]u8 = [0; 32]
                var c := core.Capped.New(mut tmp)
                var w := c.Writer()
                (*i).Format(mut w) else {
                    ok = false
                }
                if ok {
                    ok = jb.PutBytes(c.Bytes())
                }
            }
            .Bool(b) {
                ok = jb.PutStr(if *b { "true" } else { "false" })
            }
            .Float(f: fv) {
                v := *fv
                if v - v != 0.0 {
                    ok = jb.PutStr("null")
                } else {
                    var tmp: [48]u8 = [0; 48]
                    var c := core.Capped.New(mut tmp)
                    var w := c.Writer()
                    v.Format(mut w) else {
                        ok = false
                    }
                    if ok {
                        ok = jb.PutBytes(c.Bytes())
                    }
                }
            }
        }
    }
    if !ok {
        jb.n = safe
        jb.cut = true
    }
}

// FormatSinkJsonFields formats a Sink.Json record into buf (<= RecordMax)
// guaranteed to be valid RFC 8259 JSON even when truncated.
FormatSinkJsonFields(
    buf: mut []u8,
    io: Io,
    timed: bool,
    start: i64,
    level: Level,
    msg: str,
    attrs: []Field,
): int {
    reserve := JsonTruncTailInStr.Len()
    lim := buf.Len() - reserve
    var jb := JsonBuf(dst: buf, n: 0, lim, cut: false)
    _ = jb.PutStr("{")
    if timed {
        _ = jb.PutStr("\"ts\":")
        _ = PutStampBuf(mut jb, core.IoNow(io).value - start)
        _ = jb.PutStr(",")
    }
    _ = jb.PutStr("\"level\":\"")
    _ = jb.PutStr(LevelWord(level))
    _ = jb.PutStr("\",\"msg\":\"")
    if !jb.PutEscaped(msg.AsBytes()) {
        // Truncated inside msg: close string and object cleanly.
        return jb.PutTail(JsonTruncTailInStr)
    }
    if !jb.PutStr("\"") {
        if attrs.Len() == 0 {
            return jb.PutTail("\"}\n")
        }
        return jb.PutTail(JsonTruncTailInStr)
    }
    for i in 0..attrs.Len() {
        PutFieldBuf(mut jb, &attrs[i])
        if jb.cut {
            return jb.PutTail(JsonTruncTailField)
        }
    }
    return jb.PutTail(JsonCloseObj)
}

// SinkJsonEscPort adapts JsonBuf for Print in Sink.Log when format == LogFormat.Json.
const SinkJsonEscPort = core.WritePortMut[JsonBuf].New(SinkJsonEscWrite, SinkJsonEscFlush)

SinkJsonEscWrite(s: mut JsonBuf, io: Io, b: []u8): WriteError!void {
    _ = io
    _ = s.PutEscaped(b)
}

SinkJsonEscFlush(s: mut JsonBuf, io: Io): WriteError!void {
    _ = s
    _ = io
}

// FormatSinkJsonPrint formats Sink.Log in LogFormat.Json into buf (<= RecordMax)
// guaranteed to be valid RFC 8259 JSON even when truncated.
FormatSinkJsonPrint[A: Fields[Format] + Plain](
    buf: mut []u8,
    io: Io,
    timed: bool,
    start: i64,
    level: Level,
    const f: str,
    args: A,
): WriteError!int {
    reserve := JsonTruncTailInStr.Len()
    lim := buf.Len() - reserve
    var jb := JsonBuf(dst: buf, n: 0, lim, cut: false)
    _ = jb.PutStr("{")
    if timed {
        _ = jb.PutStr("\"ts\":")
        _ = PutStampBuf(mut jb, core.IoNow(io).value - start)
        _ = jb.PutStr(",")
    }
    _ = jb.PutStr("\"level\":\"")
    _ = jb.PutStr(LevelWord(level))
    _ = jb.PutStr("\",\"msg\":\"")
    var eb: [JsonEscBufLen]u8 = [0; JsonEscBufLen]
    var ew := (&SinkJsonEscPort).Writer(io, mut jb, mut eb)
    try Print(mut ew, f, args)
    try ew.Flush()
    if jb.cut {
        jb.n -= Incomplete(jb.dst[0..jb.n])
        return jb.PutTail(JsonTruncTailInStr)
    }
    return jb.PutTail("\"}\n")
}
