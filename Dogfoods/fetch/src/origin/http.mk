// Why: the scripted origin exercises the multiplexed server as well as the
// client's HTTP/2 and HTTP/3 requests.
// What: Context, ServeHttp and AnswerHttp.
// How: use the script's existing route matcher and response builder, then let
// std.http frame the reply for the selected protocol.

import std.http
import std.net
import std.time

export struct Context {
    export script: &Script
    export addrs: &Addrs
}

/// Serves the script on l using the protocol options in o.
export ServeHttp(l: &net.Listener, h: &Heap, io: Io, c: &Context, o: &http.ServerOptions) {
    http.ServeOn(h, io, l, o, c, AnswerHttp) else {}
}

AnswerHttp(
    c: &Context,
    a: &Arena,
    io: Io,
    req: &http.Request,
    res: mut http.Response,
    link: &http.Link,
): http.Error!void {
    route := Find(c.script, req.method, req.path) else {
        res.Status(404)
        try res.Body("not found\n".AsBytes())
        return
    }
    if route.websocket || route.cut >= 0 {
        res.Status(501)
        return
    }
    if route.stall {
        try io.Sleep(time.Hours(24))
        return
    }
    reply := try Shape(a, io, route, req, c.addrs)
    res.Status(reply.status)
    for line in reply.headers.Split("\r\n") {
        if colon := line.Find(":") {
            try res.Header(line[..colon].Trim(), line[colon + 1..].Trim())
        }
    }
    if route.chunked && reply.body.Len() > ChunkBytes {
        var rest := reply.body
        for rest.Len() > ChunkBytes {
            try res.Body(rest[..ChunkBytes])
            try res.Flush(io, link)
            rest = rest[ChunkBytes..]
        }
        try res.Body(rest)
        return
    }
    try res.Body(reply.body)
}
