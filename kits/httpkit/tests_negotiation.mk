// Why: quality zero means a representation is unacceptable.
// What: exact weights, repeated fields and wildcard behavior.
// How: check each legal thousandth and a table of invalid spellings.

import std.http

test "HTTP Kit negotiation uses all lines and exact preferences" {
    hs := [
        http.Header(name: "Accept-Encoding", value: "br, gzip; q=0.500, *;q=0.2"),
        http.Header(name: "Other", value: "br;q=0"),
        http.Header(name: "accept-ENCODING", value: " , GZIP;Q=0 , identity;q=0.010,\t"),
    ]
    Assert(try EncodingQuality(hs[..], "br") == 1000)
    Assert(try EncodingQuality(hs[..], "zstd") == 200)
    Assert(try EncodingQuality(hs[..], "gzip") == 0)
    Assert(try EncodingQuality(hs[..], "identity") == 10)
    offers := ["gzip", "zstd", "br", "identity"]
    Assert((try SelectEncoding(hs[..], offers[..])).Must() == "br")
    Assert((try SelectEncoding(hs[..], offers[..1])).IsNone())
    Assert((try SelectEncoding(hs[..0], offers[..])).Must() == "gzip")
    Assert((try SelectEncoding(hs[..], offers[..0])).IsNone())
    plain := ["gzip", "identity"]
    for line in ["", " , ", "br", "gzip;q=0", "identity", "*;q=0., identity;q=1.000"] {
        input := [http.Header(name: "Accept-Encoding", value: line)]
        Assert((try SelectEncoding(input[..], plain[..])).Must() == "identity")
    }
    all := [http.Header(name: "Accept-Encoding", value: "*;q=0")]
    Assert((try SelectEncoding(all[..], offers[..])).IsNone())
    same := [http.Header(name: "Accept-Encoding", value: "gzip, br;q=1.")]
    Assert((try SelectEncoding(same[..], offers[..])).Must() == "gzip")
}

test "HTTP Kit all legal weights and malformed quality values" (sys: &System) {
    var scratch := try sys.arena.Sub()
    defer scratch.Free()
    for i in 0..1000 {
        scratch.Reset()
        d := i / 100
        e := (i / 10) % 10
        f := i % 10
        line := try scratch.Fmt("gzip;q=0.{d}{e}{f}", (d, e, f))
        hs := [http.Header(name: "Accept-Encoding", value: line)]
        Assert(try EncodingQuality(hs[..], "GZip") == i)
    }
    for line in ["g zip", "gzip; q=", "gzip; q=0.0000", "gzip; q=1.01",
        "gzip;q=.8", "gzip;q=-0", "gzip;q=2", "gzip;q=0.1;q=0", "gzip;q=0.x",
        "gzip;other=1", "gzip; q=00", "gzip, br;q=1.0001", "gzip\r"] {
        hs := [http.Header(name: "Accept-Encoding", value: line)]
        _ = EncodingQuality(hs[..], "gzip") else continue
        Assert(false)
    }
}
