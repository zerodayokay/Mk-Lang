// Why: header negotiation and form decoding are public HTTP Kit operations.
// What: a small client with no access to Kit internals.
// How: write a field to caller storage, then read it back.

import httpkit
import httpkit.form
import std.http
import std.text

test "HTTP client chooses a coding and reads a field" (sys: &System) {
    headers := [http.Header(name: "Accept-Encoding", value: "gzip, identity;q=0")]
    offers := ["gzip", "identity"]
    Assert((try httpkit.SelectEncoding(headers[..], offers[..])).Must() == "gzip")

    limits := form.Limits.Default()
    field := form.Header(name: "title", filename: none, content_type: none)
    parts := [form.Part(header: field, data: b"hello")]
    var bytes: [256]u8 = Zero()
    var target := text.Capped.New(mut bytes)
    var w := target.Writer()
    size := try form.Write(sys.io, mut w, "demo", parts[..], limits)
    try w.Flush()
    Assert(target.Dropped() == 0 && target.Bytes().Len() == size)

    var r := Reader.Of(target.Bytes())
    var d := try form.Decoder.New(sys.arena, sys.io, mut r, "demo", limits)
    header := (try d.Next()).Must()
    Assert(header.name == "title")
    Assert(try d.Skip() == 5)
    Assert((try d.Next()).IsNone())
}
