// Why: plans generate canonical traffic. An independent capture can also
// exercise partial, pipelined and chunked messages.
// What: read one hex-encoded HTTP/1 stream per nonempty line.
// How: carry one Reader across the stream, treating only a clean end of
// input as completion and discarding all per-message parser allocations.

import std.encoding
import std.http

struct Traffic {
    streams: int
    messages: int
    body: int
    auth: int
    queries: int
}

const EmptyTraffic = Traffic(streams: 0, messages: 0, body: 0, auth: 0, queries: 0)

Inspect(sys: &System, text: str): int {
    var scratch := Arena.New(sys.heap) else {
        return Refuse(sys, "cannot prepare parser")
    }
    defer scratch.Free()
    var summary := EmptyTraffic
    var n := 0
    for raw in text.Lines() {
        n += 1
        if n > MaxLines {
            return Refuse(sys, "too many lines")
        }
        line := raw.Trim()
        if line == "" || line.StartsWith("#") {
            continue
        }
        data := encoding.HexDecode(sys.arena, line) else {
            return Refuse(sys, "invalid hex input")
        }
        if !Observe(sys.io, mut scratch, mut summary, data) {
            sys.PrintErr("edgecache: line {n}: rejected stream\n", (n)) else {}
            return 1
        }
    }
    if summary.messages == 0 {
        return Refuse(sys, "no complete requests")
    }
    sys.Print("streams={streams} requests={messages} body={body} auth={auth} queries={queries}\n", (streams: summary.streams, messages: summary.messages, body: summary.body, auth: summary.auth, queries: summary.queries)) else { return 1 }
    return 0
}

Observe(io: Io, scratch: mut Arena, summary: mut Traffic, data: []u8): bool {
    var reader := Reader.Of(data)
    var count := 0
    for {
        req := http.ReadRequest(&*scratch, io, mut reader, RequestBytes) else e {
            match e {
                Closed {
                    summary.streams += 1
                    return count > 0
                }
                _ { return false }
            }
        }
        if summary.messages == MaxRequests {
            return false
        }
        count += 1
        summary.messages += 1
        summary.body += req.body.Len()
        if req.query != "" {
            summary.queries += 1
        }
        if (req.Header("authorization") else { "" }) != "" {
            summary.auth += 1
        }
        scratch.Reset()
    }
}
