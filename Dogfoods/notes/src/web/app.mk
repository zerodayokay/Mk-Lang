// Why: Every handler replies, logs and reports failures the same way.
//
// What: App, Reply, Problem, Failure, StoreFailed, Encode and the threshold
// GzipMin.
//
// How: honor preferences before store access, break ties by size and
// log at Warn for a 4xx and Error for a 5xx.

import httpkit
import std.compress
import std.db.sqlite
import std.http
import std.json
import std.log
import src.notes
import src.store

/// Prefer gzip at this size when the client rates both encodings equally.
export const GzipMin: int = 256

/// What every request's handler shares: the store, the heap for the request
/// log, and the log itself. Every connection's task reads it through `&App`.
export struct App {
    export store: store.Store
    export heap: &Heap
    export log: AccessLog
}

/// Releases the app's log, as `AccessLog.Close` does.
export App.Close(self, a: &Arena, io: Io): (lines: str, closed: bool) from a {
    App(store, heap, log) := self
    _ = store
    return log.Close(a, io, heap.Alloc())
}

/// Logs one line through the app's log at `level`. A line that cannot be
/// written is dropped: a request never fails because its log line did.
export App.Note(&self, a: &Arena, io: Io, level: log.Level, line: str) {
    self.log.Write(a, io, self.heap.Alloc(), level, line) else {}
}

/// Send the JSON in the client's preferred available encoding. Break
/// ties by size when a preference field was sent. Log the request
/// with its status, at `Warn` for a 4xx and `Error` for a 5xx.
export Reply(
    c: &App,
    a: &Arena,
    io: Io,
    req: &http.Request,
    res: mut http.Response,
    status: int,
    body: str,
): http.Error!void {
    res.Status(status)
    try res.Header("Content-Type", "application/json")
    var sent := body.Len()
    if try PreferGzip(req, body.Len()) {
        packed := try compress.Gzip(a, body.AsBytes())
        try res.Header("Content-Encoding", "gzip")
        try res.Header("Vary", "Accept-Encoding")
        try res.Body(packed)
        sent = packed.Len()
    } else {
        try res.Header("Vary", "Accept-Encoding")
        try res.Body(body.AsBytes())
    }
    level := if status >= 500 { log.Level.Error } else if status >= 400 { log.Level.Warn } else { log.Level.Info }
    line := try a.Fmt("{m} {p} {status} {sent}", (m: req.method, p: req.path, status, sent))
    c.Note(a, io, level, line)
}

/// Sends a problem body: `{"message": ..., "offset": ...}`.
export Problem(
    c: &App,
    a: &Arena,
    io: Io,
    req: &http.Request,
    res: mut http.Response,
    status: int,
    message: str,
    offset: ?int,
): http.Error!void {
    p := notes.Problem(message, offset)
    try Reply(c, a, io, req, res, status, try Encode(a, &p))
}

/// The status and message a store failure is reported with: 409 for a
/// conflict, 503 for a locked database, else 500.
export Failure(e: store.Error): (status: int, message: str) {
    return match e {
        store.Conflict { (status: 409, message: "another note has this title") }
        sqlite.Busy { (status: 503, message: "the database is locked; try again") }
        sqlite.Sqlite | sqlite.Misuse | OutOfMemory | Canceled { (
            status: 500,
            message: "the database failed",
        ) }
        _ {
            Panic("sqlite.Error gained a member this match does not handle")
        }
    }
}

/// Reports a store failure with `Failure`'s status, and a `Retry-After`
/// header on 503.
export StoreFailed(
    c: &App,
    a: &Arena,
    io: Io,
    req: &http.Request,
    res: mut http.Response,
    e: store.Error,
): http.Error!void {
    f := Failure(e)
    if f.status == 503 {
        try res.Header("Retry-After", "1")
    }
    line := try a.Fmt("store: {e}", (e))
    c.Note(a, io, log.Level.Debug, line)
    try Problem(c, a, io, req, res, f.status, f.message, none)
}

/// `x` as compact JSON text in `a`.
export Encode[T: json.Json](a: &Arena, x: &T): OutOfMemory!str from a {
    var t := Text.New(a)
    var w := t.Writer()
    x.FormatJson(mut w) else fail OutOfMemory
    return t.Done()
}

const CompressFirst: []str = ["gzip", "identity"]
const PlainFirst: []str = ["identity", "gzip"]

// The set of acceptable representations is independent of body length.
// Decide refusals before any store operation and break ties once we know
// the size. Keep the existing uncoded response when the field is absent.
PreferGzip(req: &http.Request, size: int): http.Status!bool {
    if req.Header("Accept-Encoding").IsNone() { return false }
    offers := if size >= GzipMin { CompressFirst } else { PlainFirst }
    chosen := httpkit.SelectEncoding(req.headers, offers) else fail http.Status(code: 400)
    value := chosen else fail http.Status(code: 406)
    return value == "gzip"
}

/// Whether this request would select gzip for a large response.
/// A refusal or a malformed preference returns false.
export AcceptsGzip(req: &http.Request): bool {
    return PreferGzip(req, GzipMin) else { false }
}

/// Reads the request body as JSON into `scratch`: a 400 problem with the
/// byte offset for text that is not UTF-8 or not JSON, and none returned
/// after it is sent. The value holds views of the body, so it lives in an
/// arena of the handler's own, and the handler copies what it keeps into `a`.
export ParseBody(
    c: &App,
    a: &Arena,
    scratch: &Arena,
    io: Io,
    req: &http.Request,
    res: mut http.Response,
): http.Error!?json.DomValue from scratch, req *req into scratch {
    text := str.From(req.body) else {
        try Problem(c, a, io, req, res, 400, "the body is not UTF-8", none)
        return none
    }
    v := json.ParseDom(scratch, text) else e {
        match e {
            json.Syntax(offset) {
                try Problem(c, a, io, req, res, 400, "the body is not JSON", some(offset))
            }
            json.Depth(offset) {
                try Problem(c, a, io, req, res, 400, "the body nests too deep", some(offset))
            }
            json.Mismatch(offset) {
                try Problem(c, a, io, req, res, 422, "the body has the wrong shape", some(offset))
            }
            OutOfMemory {
                fail OutOfMemory
            }
            _ {
                Panic("json.Error gained a member this match does not handle")
            }
        }
        return none
    }
    line := try a.Fmt("body {v}", (v: &v))
    c.Note(a, io, log.Level.Debug, line)
    return some(v)
}
