// Why: a Set-Cookie value can contain a comma in its date. Request cookie
// names can repeat. Neither field is an ordinary comma-separated list.
// What: bounded, borrowed field parsing and domain and path comparisons.
// How: split on semicolons, retain only recognized attributes and leave
// persistence, lifetime limits and site policy to the application.

import syntax
import std.ascii
import std.time

/// Borrowed parts of one Set-Cookie value. Value keeps enclosing quotes.
/// Domain has no leading dot. Missing attributes are absent. The caller
/// resolves Max-Age before Expires and chooses a default path.
export struct Cookie {
    export name: str
    export value: str
    export domain: ?str
    export path: ?str
    export expires: ?time.Time
    export max_age: ?i64
    export secure: bool
    export http_only: bool
}

Pair(s: str): Invalid!(name: str, value: str) from s {
    kv := s.SplitOnce("=") else fail Invalid(problem: Problem.Cookie)
    name := syntax.TrimOWS(kv.before)
    if !syntax.IsToken(name) { fail Invalid(problem: Problem.Cookie) }
    value := syntax.TrimOWS(kv.after)
    var check := value
    if value.StartsWith("\"") {
        if value.Len() < 2 || !value.EndsWith("\"") { fail Invalid(problem: Problem.Cookie) }
        check = value[1..value.Len() - 1]
    }
    for c in check.AsBytes() {
        if c < 0x21 || c >= 0x7f || c == b'"' || c == b',' || c == b';' || c == b'\\' {
            fail Invalid(problem: Problem.Cookie)
        }
    }
    return (name, value)
}

/// Ordered request cookies from one Cookie field. Advance with Next.
export view struct CookiePairs {
    line: str
    pos: int
    done: bool
}

/// Read a single Cookie field, preserving repeated names. Bound the raw
/// field by limit bytes before parsing. Iterate repeated header lines
/// separately with http.Values. Constant space, O(1) setup, no allocation.
export Cookies(line: str, limit: int): Invalid!CookiePairs from line {
    if line.Len() > limit { fail Invalid(problem: Problem.Limit) }
    return CookiePairs(line, pos: 0, done: false)
}

/// The next pair, or none at the end. Strings borrow the original field
/// across advances. Reject an empty or malformed pair and end iteration.
/// Linear in bytes inspected. No allocation.
export CookiePairs.Next(mut self): Invalid!?(name: str, value: str) from self.line {
    if self.done { return none }
    start := self.pos
    end := if stop := self.line[start..].Find(";") { start + stop } else { self.line.Len() }
    self.done = true
    pair := try Pair(self.line[start..end])
    if end < self.line.Len() {
        self.pos = end + 1
        self.done = false
    }
    return some(pair)
}

Attribute(attr: str): (key: str, value: str) from attr {
    if item := attr.SplitOnce("=") {
        return (key: syntax.TrimOWS(item.before), value: syntax.TrimOWS(item.after))
    }
    return (key: attr, value: "")
}

CookieAge(s: str): ?i64 {
    if s.StartsWith("-") {
        _ = Number(s[1..], true) else return none
        return some(0)
    }
    return Number(s, true)
}

/// Parse one Set-Cookie field of at most limit bytes. Bad names, values
/// or control characters fail. Ignore unknown attributes and unusable
/// dates or ages. Keep the last valid age and date independently. Clamp
/// nonpositive ages to zero and large ages to i64's maximum. A path
/// without its leading slash selects the default. O(bytes) time, constant
/// space, no allocation. Text borrows line. Dates use std.time.ParseHttpDate.
export ParseSetCookie(line: str, limit: int): Invalid!Cookie from line {
    if line.Len() > limit { fail Invalid(problem: Problem.Limit) }
    for c in line.AsBytes() {
        if (c < 32 && c != 9) || c == 127 { fail Invalid(problem: Problem.Cookie) }
    }
    var parts := line.Split(";")
    first := parts.Next() else fail Invalid(problem: Problem.Cookie)
    (name, value) := try Pair(first)
    var result := Cookie(name, value, domain: none, path: none, expires: none,
        max_age: none, secure: false, http_only: false)
    for raw in parts {
        (key, value: v) := Attribute(syntax.TrimOWS(raw))
        if syntax.Equal(key, "Secure") {
            result.secure = true
        } else if syntax.Equal(key, "HttpOnly") {
            result.http_only = true
        } else if syntax.Equal(key, "Expires") {
            match time.ParseHttpDate(v) {
                ok(t) { result.expires = some(t) }
                err(_) {}
            }
        } else if syntax.Equal(key, "Max-Age") {
            if n := CookieAge(v) { result.max_age = some(n) }
        } else if syntax.Equal(key, "Domain") {
            if v == "" { continue }
            d := if v.StartsWith(".") { v[1..] } else { v }
            if d == "" || d.Has("\t") || d.Has(" ") || d.EndsWith(".") || d.Has("..") {
                fail Invalid(problem: Problem.Cookie)
            }
            result.domain = some(d)
        } else if syntax.Equal(key, "Path") {
            if v.Has("\t") { fail Invalid(problem: Problem.Cookie) }
            result.path = if v.StartsWith("/") { some(v) } else { none }
        }
    }
    return result
}

/// Compare a canonical ASCII host with a cookie domain without a leading
/// dot. A DNS suffix must start at a label boundary. Numeric addresses
/// require exact equality. This does not consult a public suffix list.
/// O(host and domain bytes), no allocation.
export CookieDomainMatch(host: str, domain: str): bool {
    if host == "" || domain == "" || host.Len() < domain.Len() { return false }
    if syntax.Equal(host, domain) { return true }
    start := host.Len() - domain.Len()
    if start == 0 || host.Byte(start - 1) != b'.' { return false }
    var numeric := true
    for c in host.AsBytes() {
        if c == b':' { return false }
        if c != b'.' && !ascii.IsDigit(c) { numeric = false }
    }
    return !numeric && ascii.EqualFold(host.AsBytes()[start..], domain.AsBytes())
}

/// The default directory of a request path, or slash. Borrows path.
/// O(path bytes), no allocation.
export DefaultCookiePath(path: str): str from path {
    if !path.StartsWith("/") { return "/" }
    var last := 0
    for i, c in path.AsBytes() {
        if c == b'/' { last = i }
    }
    return if last == 0 { "/" } else { path[..last] }
}

/// Whether cookie is path or its prefix at a slash boundary. An empty
/// request path denotes the root. O(cookie bytes), no allocation.
export CookiePathMatch(path: str, cookie: str): bool {
    if !cookie.StartsWith("/") { return false }
    if path == "" { return cookie == "/" }
    if path == cookie { return true }
    if !path.StartsWith(cookie) { return false }
    return cookie.EndsWith("/") || path.Byte(cookie.Len()) == b'/'
}
