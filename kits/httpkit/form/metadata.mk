// Why: a quoted form name can contain semicolons and field names ignore case.
// What: Content-Type boundary parsing and metadata for a form-data part.
// How: consume one token or quoted argument at a time, rejecting ambiguous
// duplicates. Keep slices into the original field or reusable header storage.

import syntax

Parameters(line: str, wanted: str): Invalid!str from line {
    pieces := line.SplitOnce(";") else fail Invalid(problem: Problem.Header)
    if !syntax.Equal(
        syntax.TrimOWS(pieces.before),
        wanted,
    ) { fail Invalid(problem: Problem.Header) }
    return syntax.TrimOWS(pieces.after)
}

Argument(text: str): Invalid!(key: str, value: str, rest: str) from text {
    kv := text.SplitOnce("=") else fail Invalid(problem: Problem.Header)
    key := syntax.TrimOWS(kv.before)
    if !syntax.IsToken(key) { fail Invalid(problem: Problem.Header) }
    raw := syntax.TrimOWS(kv.after)
    var value := ""
    var tail := ""
    if raw.StartsWith("\"") {
        found := raw[1..].SplitOnce("\"") else fail Invalid(problem: Problem.Header)
        value = found.before
        if !QuotedText(value) { fail Invalid(problem: Problem.Header) }
        tail = syntax.TrimOWS(found.after)
    } else {
        stop := raw.Find(";") else { raw.Len() }
        value = syntax.TrimOWS(raw[..stop])
        if !syntax.IsToken(value) { fail Invalid(problem: Problem.Header) }
        tail = raw[stop..]
    }
    if tail == "" { return (key, value, rest: "") }
    if !tail.StartsWith(";") { fail Invalid(problem: Problem.Header) }
    rest := syntax.TrimOWS(tail[1..])
    if rest == "" { fail Invalid(problem: Problem.Header) }
    return (key, value, rest)
}

/// Read the unique boundary parameter from one multipart/form-data
/// Content-Type. Accept a token or a quoted string without escapes. The
/// result borrows the field. Reject a missing or repeated boundary, bad
/// parameters or a delimiter outside the 1 to 70 byte MIME grammar.
/// O(field bytes), constant space, no allocation.
export Boundary(content_type: str): Invalid!str from content_type {
    var text := Parameters(
        content_type,
        "multipart/form-data",
    ) else fail Invalid(problem: Problem.Boundary)
    var result: ?str = none
    for text != "" {
        (key, value, rest) := Argument(text) else fail Invalid(problem: Problem.Boundary)
        if syntax.Equal(key, "boundary") {
            if result.IsSome() { fail Invalid(problem: Problem.Boundary) }
            result = some(value)
        }
        text = rest
    }
    boundary := result else fail Invalid(problem: Problem.Boundary)
    try CheckBoundary(boundary)
    return boundary
}

Disposition(s: str): Invalid!(name: str, filename: ?str) from s {
    var text := try Parameters(s, "form-data")
    var field: ?str = none
    var filename: ?str = none
    for text != "" {
        (key, value, rest) := try Argument(text)
        if syntax.Equal(key, "name") {
            if field.IsSome() { fail Invalid(problem: Problem.Header) }
            field = some(value)
        } else if syntax.Equal(key, "filename") {
            if filename.IsSome() { fail Invalid(problem: Problem.Header) }
            filename = some(value)
        } else if syntax.Equal(key, "filename*") {
            fail Invalid(problem: Problem.Header)
        }
        text = rest
    }
    name := field else fail Invalid(problem: Problem.Header)
    return (name, filename)
}

ReadHeader(src: str, max: int): Invalid!Header from src {
    var disposition: ?str = none
    var content_type: ?str = none
    for line in src.Split("\r\n") {
        kv := line.SplitOnce(":") else fail Invalid(problem: Problem.Header)
        if !syntax.IsToken(kv.before) { fail Invalid(problem: Problem.Header) }
        value := syntax.TrimOWS(kv.after)
        for c in value.AsBytes() {
            if (c < 32 && c != 9) || c == 127 { fail Invalid(problem: Problem.Header) }
        }
        if syntax.Equal(kv.before, "Content-Disposition") {
            if disposition.IsSome() { fail Invalid(problem: Problem.Header) }
            disposition = some(value)
        } else if syntax.Equal(kv.before, "Content-Type") {
            if content_type.IsSome() { fail Invalid(problem: Problem.Header) }
            content_type = some(value)
        } else if syntax.Equal(
            kv.before,
            "Content-Transfer-Encoding",
        ) || syntax.Equal(kv.before, "Content-Length") {
            fail Invalid(problem: Problem.Header)
        }
    }
    raw := disposition else fail Invalid(problem: Problem.Header)
    (name, filename) := try Disposition(raw)
    h := Header(name, filename, content_type)
    try h.Check(max)
    return h
}
