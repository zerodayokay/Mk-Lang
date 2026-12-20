// Why: singleton fields and lists have different rules for repetition.
// What: shared field diagnostics and a lookup for singleton values.
// How: walk matching lines without coalescing or copying them.

import syntax
import std.http

/// Which input prevented a decision. No header content is copied into errors.
export enum Problem {
    Coding
    Quality
    EntityTag
    Range
    Cookie
    Limit
}

/// A malformed field or an unsupported input to a bounded operation.
export error Invalid(problem: Problem)

// A repeated date or If-Range is unusable. Range responses reject a
// repeated Content-Range instead of taking the first one.
One(headers: []http.Header, name: str): ?str from headers, name {
    var lines := http.Values(headers, name)
    first := lines.Next() else return none
    if lines.Next().IsSome() { return none }
    return some(syntax.TrimOWS(first))
}
