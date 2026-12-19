// Why: a date can be less precise than a validator and a tag can contain
// a comma. Checking each line in isolation loses both properties.
// What: entity tags, request preconditions and If-Range.
// How: parse a quoted prefix at a time and apply RFC 9110 section 13.2.2
// after the application has performed its ordinary request checks.

import syntax
import std.http
import std.time

/// A parsed tag. The opaque text excludes the quotes. Comparison is exact.
export struct EntityTag {
    export opaque: str
    export weak: bool
}

PrefixTag(s: str): Invalid!(tag: EntityTag, rest: str) from s {
    weak := s.StartsWith("W/")
    start := if weak { 2 } else { 0 }
    if start >= s.Len() || s.Byte(start) != b'"' { fail Invalid(problem: Problem.EntityTag) }
    for i in start + 1..s.Len() {
        c := s.Byte(i)
        if c == b'"' {
            tag := EntityTag(opaque: s[start + 1..i], weak)
            return (tag, rest: s[i + 1..])
        }
        if c < 0x21 || c == 0x7f { fail Invalid(problem: Problem.EntityTag) }
    }
    fail Invalid(problem: Problem.EntityTag)
}

/// Parse one ETag including its quotes and optional W/ prefix. Accept
/// surrounding space and tab. Invalid syntax fails. The tag borrows the
/// input. O(bytes) time with no allocation or escape processing.
export ParseTag(s: str): Invalid!EntityTag from s {
    item := try PrefixTag(syntax.TrimOWS(s))
    if item.rest != "" { fail Invalid(problem: Problem.EntityTag) }
    return item.tag
}

/// Validators of an existing representation. Supply the quoted ETag as
/// sent, including W/ for a weak tag. Omit a validator if unknown.
export struct Representation {
    export tag: ?str
    export modified: ?time.Time
}

/// Proceed normally, answer 304, or refuse the request with 412.
export enum Condition {
    Proceed
    NotModified
    PreconditionFailed
}

CurrentTag(current: ?Representation): Invalid!?EntityTag from current {
    rep := current else return none
    value := rep.tag else return none
    return some(try ParseTag(value))
}

MatchTags(
    headers: []http.Header,
    name: str,
    current: ?Representation,
    strong: bool,
): Invalid!?bool {
    actual := try CurrentTag(current)
    var seen := false
    var star := false
    var found := false
    for line in http.Values(headers, name) {
        var tail := syntax.TrimOWS(line)
        if star || (seen && tail == "*") { fail Invalid(problem: Problem.EntityTag) }
        seen = true
        if tail == "*" {
            star = true
            found = current.IsSome()
            continue
        }
        for tail != "" {
            if tail.StartsWith(",") {
                tail = syntax.TrimOWS(tail[1..])
                continue
            }
            item := try PrefixTag(tail)
            if tag := actual {
                if (!strong || (!tag.weak && !item.tag.weak)) && item.tag.opaque == tag.opaque {
                    found = true
                }
            }
            tail = syntax.TrimOWS(item.rest)
            if tail != "" && !tail.StartsWith(",") { fail Invalid(problem: Problem.EntityTag) }
        }
    }
    return if seen { some(found) } else { none }
}

Unchanged(headers: []http.Header, name: str, current: ?Representation): ?bool {
    rep := current else return none
    t := rep.modified else return none
    line := One(headers, name) else return none
    since := time.ParseHttpDate(line) else return none
    return some(t.Unix() <= since.Unix())
}

/// Check preconditions for a request that could otherwise succeed.
/// Use none for an absent representation. If-Match uses strong comparison
/// and takes precedence over If-Unmodified-Since. If-None-Match uses weak
/// comparison and takes precedence over If-Modified-Since. Bad tags fail.
/// Ignore repeated or unusable dates. Use std.time's HTTP date conventions
/// and compare whole seconds. Constant space, no allocation and a bounded
/// number of passes over the header bytes.
export Preconditions(
    method: str, headers: []http.Header, current: ?Representation,
): Invalid!Condition {
    if matches := try MatchTags(headers, "If-Match", current, true) {
        if !matches { return Condition.PreconditionFailed }
    } else if same := Unchanged(headers, "If-Unmodified-Since", current) {
        if !same { return Condition.PreconditionFailed }
    }
    read := method == "GET" || method == "HEAD"
    if matches := try MatchTags(headers, "If-None-Match", current, false) {
        if matches {
            return if read { Condition.NotModified } else { Condition.PreconditionFailed }
        }
    } else if read {
        if same := Unchanged(headers, "If-Modified-Since", current) {
            if same { return Condition.NotModified }
        }
    }
    return Condition.Proceed
}

/// Whether to honor Range after Preconditions returns Proceed. An absent
/// If-Range permits a range. Otherwise require a single strong tag match,
/// or an exact HTTP date match if the caller knows the date is a strong
/// validator. A weak, malformed or repeated condition requests the whole
/// representation. O(header bytes) time and no allocation.
export AllowRange(headers: []http.Header, current: Representation, strong_date: bool): bool {
    var lines := http.Values(headers, "If-Range")
    line := lines.Next() else return true
    if lines.Next().IsSome() { return false }
    match ParseTag(line) {
        ok(tag) {
            if tag.weak { return false }
            value := current.tag else return false
            actual := ParseTag(value) else return false
            return !actual.weak && actual.opaque == tag.opaque
        }
        err(_) {}
    }
    if !strong_date { return false }
    date := current.modified else return false
    expect := time.ParseHttpDate(syntax.TrimOWS(line)) else return false
    return date.Unix() == expect.Unix()
}
