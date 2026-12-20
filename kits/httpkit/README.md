# httpkit

HTTP content negotiation, conditional requests, cookies, resumable transfers and streaming multipart forms.

Run `mk install --kit httpkit` or add `pkg.Dep(name: "httpkit", kit: "httpkit")` to your package. Use the Kit with the request and response headers from `std.http`. The caller owns the transport, storage and retry policy.

## Choose a response and read a form

This [client test](../../tests/programs/kit_httpkit/tests_client.mk) uses caller storage for a small message. A server can pass the reader for one HTTP body directly to the decoder.

```mk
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
```

## Process request headers

Pass the original header slice. `http.Values(headers, name)` walks matching lines in order, including empty ones. In particular, a cookie expiry date can contain a comma. Keep each `Set-Cookie` on its own line. For custom fields, `httpkit.syntax` provides `TrimOWS` for spaces and tabs, `IsToken` and ASCII case-insensitive `Equal`.

Header operations allocate no storage. Returned strings borrow the indicated inputs. `httpkit.Invalid(problem)` distinguishes `Coding`, `Quality`, `EntityTag`, `Range`, `Cookie` and `Limit`. It carries no field contents.

### Accept-Encoding

`EncodingQuality(headers, name)` returns thousandths from 0 through 1000 for one coding. `SelectEncoding(headers, offers)` scans the fields once per offer and returns the first offer with the greatest positive weight. The result borrows the offers. Include `"identity"` if you can send uncompressed content. A missing field permits every offer. An empty field permits only identity.

An exact name overrides the wildcard. A repeated name takes its lowest weight. Identity defaults to 1000 unless explicitly weighted or excluded by a zero wildcard. Malformed weights fail. If all options are refused, the result is `none`. [Notes](../../Dogfoods/notes/README.md) checks this before changing the store, returns 406 when necessary and varies the response on `Accept-Encoding`.

### Preconditions and ranges

1. Describe the chosen representation with its quoted `tag` and `modified` time. Each can be `none`. Pass `none` for the entire representation when it is absent. `ParseTag` returns the opaque text and the weak flag.
2. Call `Preconditions(method, headers, current)` for a request that would otherwise succeed. Answer `NotModified` with 304 and `PreconditionFailed` with 412. Only `Proceed` permits the operation. Strong `If-Match` takes precedence over `If-Unmodified-Since`. Weak comparison for `If-None-Match` takes precedence over `If-Modified-Since`. Invalid tags fail. Unusable and repeated dates are ignored. Dates use `std.time` at second resolution.
3. For a GET of an existing representation, check `AllowRange(headers, current, strong_date)` before serving a range. Set the last argument only if the modification time is a strong validator. A missing `If-Range` allows the range. A weak, repeated or mismatched validator calls for the full response.
4. `SelectRange(headers, length)` returns `Whole`, `Partial(first, end)` or `Unsatisfied`. Send the half-open slice `[first, end)` with 206 and an inclusive last byte of `end - 1`. For 416 send `Content-Range: bytes */N` with the representation length. Absent, malformed, repeated and multi-range requests select the whole body.

For a resumed GET, disable automatic decoding and request identity encoding. Send `Range: bytes=N-` for a saved prefix of N bytes and use a strong validator with `If-Range` when available. Call `Resume(status, headers, saved)` before opening the destination.

| Decision | Action |
| --- | --- |
| `Restart` | A complete response starts at byte zero. Replace the file. |
| `Append(count)` | The 206 identifies the entire remaining suffix. Recheck the file length and accept exactly `count` more bytes, even with chunked framing. Roll back a failed append. |
| `Complete` | A 416 reports the same length as the saved file. Check that the file still has that length. |

The caller must establish that the prefix belongs to this representation. Equal lengths alone cannot establish identity. Reject a failed range check before writing. See [Fetch](../../Dogfoods/fetch/README.md) for range requests and retries.

### Cookies

Give `Cookies(line, limit)` one request field and a maximum byte count. Its `Next` yields borrowed name and value pairs in order, including repeated names. A malformed pair ends iteration with an error. `ParseSetCookie(line, limit)` retains quotes on values and removes the leading dot on domains. It recognizes Domain, Path, Max-Age, Expires, Secure and HttpOnly. Unknown attributes and unusable ages and dates are ignored. Dates use `std.time.ParseHttpDate`.

Apply Max-Age before Expires. Supply a canonical ASCII host to `CookieDomainMatch`. DNS suffixes match at label boundaries and numeric addresses require exact equality. Use `DefaultCookiePath` when the path is absent and `CookiePathMatch` to check slash boundaries. Applications own expiry, storage limits, public suffix rules and browser site policy.

## Stream multipart/form-data

`form.Boundary(content_type)` borrows the single boundary parameter. Boundaries have 1 to 70 ASCII bytes under the MIME grammar. Pass just that value to `Decoder.New`. It borrows the boundary, reader and arena. Limit the reader to one HTTP body. The decoder can read ahead, including one byte beyond the wire limit to distinguish excess data from EOF.

- `Next` lends a header until the next mutable operation. Copy any text you need later. The filename is client metadata. Choose local paths independently.
- Consume the pending body with `Copy(mut writer)` or `Skip()`. Both return its byte count and charge the same limits. Flush the writer yourself.
- Read until `Next` returns `none` to verify the final delimiter and EOF. Calling operations out of order reports `State` without advancing. After a stream failure, discard the decoder and any partial output.

`Limits.Default()` allows 128 parts, 8 KiB of headers per part including the blank line, 8 MiB per body, 16 MiB of combined bodies and 18 MiB on the wire. Zero is a real limit. The decoder reserves an 8 KiB window plus the header limit (at most 64 KiB) once in the arena. There is no per-part allocation. Scanning is linear for a fixed boundary.

Use CRLF framing with no preamble or epilogue. The final CRLF is optional on input. Each part needs one `Content-Disposition: form-data` with a nonempty name. Parameters accept tokens or quoted strings without escapes. Header text must be UTF-8. Content types are preserved as printable ASCII. Extended filenames, per-part content lengths and transfer encodings are rejected. Repeated names and binary bodies are supported.

For sending, pass borrowed `Part` values in order. `Size` validates the whole form and returns its exact wire length including the final CRLF. `Write` performs the same checks, including boundary collisions at line starts, before sending anything. Payload writes are at most 8 KiB. Keep the input stable and flush the writer. Both operations check cancellation during long scans. A canceled write or a failing sink can leave a prefix.

`form.Invalid` reports `Boundary`, `Header`, `Limit`, `Truncated`, `Trailing` or `State`. Allocation, cancellation and I/O errors remain distinct. The supported subset follows [RFC 7578](https://www.rfc-editor.org/rfc/rfc7578.html) and [RFC 2046](https://www.rfc-editor.org/rfc/rfc2046.html). See [RFC 9110](https://www.rfc-editor.org/rfc/rfc9110.html) for request semantics and [RFC 6265](https://www.rfc-editor.org/rfc/rfc6265.html) for cookies.
