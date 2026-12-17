// Why: the HTTP/3 server must distinguish CONNECT from other methods.
// What: dispatch of short and extension methods, and CONNECT's 501 response.
// How: send request heads over an in-memory MuxPair and run the server handler.

import std.http.fields
import std.http.h3
import std.net.pipe
import std.sync

TestH3MethodHandler(
    method: &str,
    a: &Arena,
    io: Io,
    req: &Request,
    res: mut Response,
    link: &Link,
): Error!void {
    Assert(*method != "CONNECT" && req.method == *method)
    res.Status(204)
}

test "HTTP/3 server matches only the exact CONNECT method" (sys: &System) {
    h := sys.heap
    io := sys.io
    a := h.Alloc()
    (client: cm, server: sm) := try pipe.MuxPair(h, 4096)
    defer cm.Abandon()
    defer sm.Abandon()
    cs := try h3.Session.Client(h, io, &cm, 4096)
    defer cs.Free(a)
    ss := try h3.Session.Server(h, io, &sm, 4096)
    defer ss.Free(a)

    opts := DefaultServerOptions
    active := sync.Semaphore.New(1)
    budget := sync.Semaphore.New(opts.body_bytes)
    empty: [0]H2ResField = []
    cases: [5](method: str, status: int) = [
        (method: "GET", status: 204),
        (method: "POST", status: 204),
        (method: "CONNECT", status: 501),
        (method: "OPTIONS", status: 204),
        (method: "CONNECTX", status: 204),
    ]
    for (method, status) in cases {
        p := if method == "CONNECT" {
            fields.Pseudo(method, scheme: "", authority: "example.com:443", path: "")
        } else {
            fields.Pseudo(method, scheme: "https", authority: "example.com", path: "/")
        }
        cex := try h3.Exchange.Open(cs.Ref(), io, &p, &empty, true)
        defer cex.Release(cs.Ref())
        try active.Acquire(io, 1)
        sex := try h3.Exchange.Accept(ss.Ref(), io)
        ServeH3Request[str, int](
            ss.Ref(),
            sex,
            h,
            h,
            io,
            &opts,
            &active,
            &budget,
            &method,
            none,
            some(TestH3MethodHandler),
            none,
        )
        head := try cex.Head(sys.arena, io)
        Assert(head.status == status)
    }
}
