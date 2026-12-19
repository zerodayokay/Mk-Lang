// Why: clients can refuse gzip and repeat a negotiation field.
// What: the decision taken before compressing a JSON response.
// How: vary the name, value and position of the same coding.

import std.http

test "Notes declines gzip with quality zero" {
    headers := [http.Header(name: "Accept-Encoding", value: "gzip;q=0, identity")]
    req := http.Request(
        method: "GET",
        path: "/",
        query: "",
        headers: headers[..],
        params: headers[..0],
        body: b"",
    )
    Assert(!AcceptsGzip(&req))
}

test "Notes considers all accepted encodings" {
    headers := [
        http.Header(name: "Accept-Encoding", value: "br"),
        http.Header(name: "accept-encoding", value: "GZip;Q=1"),
    ]
    req := http.Request(
        method: "GET",
        path: "/",
        query: "",
        headers: headers[..],
        params: headers[..0],
        body: b"",
    )
    Assert(AcceptsGzip(&req))
}
