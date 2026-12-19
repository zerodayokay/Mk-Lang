// Why: separate Set-Cookie lines can contain commas of their own.
// What: repeated field traversal and first-value compatibility.
// How: read the request as received and also exercise arbitrary field slices.

test "HTTP Values keep separate header lines in order" (sys: &System) {
    var input := Reader.Of(b"GET / HTTP/1.1\r\nHost: here\r\nX-Id: first\r\nX-Diff: ignore\r\nx-ID:\r\nX-id: third\r\n\r\n")
    req := try ReadRequest(sys.arena, sys.io, mut input, 1024)
    Assert(req.Header("x-id").Must() == "first")
    var it := Values(req.headers, "X-ID")
    first := it.Next().Must()
    Assert(it.Next().Must() == "")
    Assert(it.Next().Must() == "third")
    Assert(it.Next().IsNone() && it.Next().IsNone())
    Assert(first == "first")
}

test "HTTP Values borrow the headers across iterations" {
    hs := [
        Header(name: "Set-Cookie", value: "a=1; Expires=Wed, 21 Oct 2037 07:28:00 GMT"),
        Header(name: "set-cookie", value: "b=two"),
        Header(name: "set-cookie2", value: "c=three"),
    ]
    var seen := 0
    for value in Values(hs[..], "SET-COOKIE") {
        Assert(value == hs[seen].value)
        seen += 1
    }
    Assert(seen == 2)
    var empty := Values(hs[..0], "Set-Cookie")
    Assert(empty.Next().IsNone())
    var missing := Values(hs[..], "other")
    Assert(missing.Next().IsNone())
}

test "HTTP Values response statuses for encoding, validators and ranges" (sys: &System) {
    codes := [406, 412, 416]
    labels := ["406 Not Acceptable", "412 Precondition Failed", "416 Range Not Satisfiable"]
    for i, code in codes {
        var res := Response.New(sys.arena)
        res.Status(code)
        out := try ThSend(sys.arena, sys.io, &res)
        expected := try sys.arena.Fmt("HTTP/1.1 {label}\r\n", (label: labels[i]))
        Assert(out.StartsWith(expected))
    }
}
