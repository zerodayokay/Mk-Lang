// Why: the byte positions in a 206 refer to one selected representation.
// What: answer a single byte range and validate a response to bytes=N-.
// How: convert inclusive ends to checked half-open bounds on the server.
// On the client require one complete suffix before deciding to append.

import syntax
import std.ascii
import std.http

/// How a server can answer one bytes range. Partial is [first, end).
/// For Unsatisfied send 416 with the current length. Whole ignores Range.
export enum Selection {
    Whole
    Partial(first: i64, end: i64)
    Unsatisfied
}

// A request may name positions larger than the machine offset type.
// Saturation preserves comparisons against a representable body size.
// A response must give exact lengths and therefore cannot use saturation.
Number(s: str, saturate: bool): ?i64 {
    if s.Len() == 0 { return none }
    for c in s.AsBytes() {
        if !ascii.IsDigit(c) { return none }
    }
    n := s.ParseInt() else {
        if saturate { return some(9223372036854775807) }
        return none
    }
    return some(n)
}

// If both endpoints exceed i64, compare significant decimal digits before
// deciding whether a backwards interval is malformed.
Digits(s: str): str from s {
    var first := 0
    for first < s.Len() && s.Byte(first) == b'0' { first += 1 }
    return s[first..]
}

Reversed(left: str, right: str): bool {
    a := Digits(left)
    b := Digits(right)
    if a.Len() != b.Len() { return a.Len() > b.Len() }
    for i in 0..a.Len() {
        if a.Byte(i) != b.Byte(i) { return a.Byte(i) > b.Byte(i) }
    }
    return false
}

/// Select a single bytes range for a GET of a representation with the
/// given length. Negative lengths fail. Ignore absent, repeated, malformed
/// and multiple ranges. Clamp the end and suffix to length. O(header bytes)
/// time and constant space without allocation. Apply preconditions first.
export SelectRange(headers: []http.Header, length: i64): Invalid!Selection {
    if length < 0 { fail Invalid(problem: Problem.Range) }
    line := One(headers, "Range") else return Selection.Whole
    spec := line.SplitOnce("=") else return Selection.Whole
    if !syntax.Equal(spec.before, "bytes") { return Selection.Whole }
    span := spec.after.SplitOnce("-") else return Selection.Whole
    if span.before == "" {
        suffix := Number(span.after, true) else return Selection.Whole
        if suffix == 0 || length == 0 { return Selection.Unsatisfied }
        start := if suffix > length { 0 } else { length - suffix }
        return Selection.Partial(first: start, end: length)
    }
    first := Number(span.before, true) else return Selection.Whole
    var end := length
    if span.after != "" {
        last := Number(span.after, true) else return Selection.Whole
        if last < first || (last == first && Reversed(
            span.before,
            span.after,
        )) { return Selection.Whole }
        if last < length { end = last + 1 }
    }
    if first >= length { return Selection.Unsatisfied }
    return Selection.Partial(first, end)
}

/// How to handle the body of a response to an open-ended request.
/// Append carries the exact number of bytes to read, even with chunked
/// framing. Complete means the server reported the saved length.
export enum Transfer {
    Restart
    Append(count: i64)
    Complete
}

// Ranges apply to the coded bytes. Use a client with automatic content
// decoders disabled so the received headers still describe the stream.
Uncoded(headers: []http.Header): bool {
    var it := http.Values(headers, "Content-Encoding")
    encoding := it.Next() else return true
    return syntax.Equal(syntax.TrimOWS(encoding), "identity") && it.Next().IsNone()
}

/// Validate the response to a GET for bytes=saved- before opening a
/// destination. A 200 restarts the download. A 416 completes it only for
/// the same length. A 206 must describe the whole remaining suffix. With
/// zero saved bytes only a full response is accepted. Reject other statuses,
/// coded file data, unknown lengths and duplicate or inconsistent metadata.
/// Disable automatic decoding. The caller checks representation identity
/// (for example with If-Range) and the final byte count. O(header bytes),
/// constant space, no allocation. Does not consume the response.
export Resume(status: int, headers: []http.Header, saved: i64): Invalid!Transfer {
    if saved < 0 { fail Invalid(problem: Problem.Range) }
    if status == 200 {
        var ranges := http.Values(headers, "Content-Range")
        if ranges.Next().IsSome() || !Uncoded(headers) { fail Invalid(problem: Problem.Range) }
        return Transfer.Restart
    }
    if saved == 0 || (status != 206 && status != 416) { fail Invalid(problem: Problem.Range) }
    line := One(headers, "Content-Range") else fail Invalid(problem: Problem.Range)
    pair := line.SplitOnce(" ") else fail Invalid(problem: Problem.Range)
    if !syntax.Equal(pair.before, "bytes") { fail Invalid(problem: Problem.Range) }
    parts := pair.after.SplitOnce("/") else fail Invalid(problem: Problem.Range)
    total := Number(parts.after, false) else fail Invalid(problem: Problem.Range)
    if status == 416 {
        if parts.before != "*" || total != saved { fail Invalid(problem: Problem.Range) }
        return Transfer.Complete
    }
    if !Uncoded(headers) || saved >= total { fail Invalid(problem: Problem.Range) }
    for line_type in http.Values(headers, "Content-Type") {
        media := if part := line_type.SplitOnce(";") { part.before } else { line_type }
        if syntax.Equal(
            syntax.TrimOWS(media),
            "multipart/byteranges",
        ) { fail Invalid(problem: Problem.Range) }
    }
    span := parts.before.SplitOnce("-") else fail Invalid(problem: Problem.Range)
    first := Number(span.before, false) else fail Invalid(problem: Problem.Range)
    last := Number(span.after, false) else fail Invalid(problem: Problem.Range)
    if first != saved || last != total - 1 { fail Invalid(problem: Problem.Range) }
    count := total - saved
    var lengths := http.Values(headers, "Content-Length")
    if value := lengths.Next() {
        n := Number(syntax.TrimOWS(value), false) else fail Invalid(problem: Problem.Range)
        if n != count || lengths.Next().IsSome() { fail Invalid(problem: Problem.Range) }
    }
    return Transfer.Append(count)
}
