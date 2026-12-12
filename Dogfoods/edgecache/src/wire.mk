// Why: cache decisions depend on what a server can actually read.
// What: serialize and parse every request, serialize every response and
// check its status, validator, privacy directives, framing and body.
// How: Reader.Of and Text.Writer run HTTP/1.1 in memory. Short-lived
// allocations go to an arena reset for each pair of messages.

import std.http
import std.url

const RequestBytes = 4096
const TargetBytes = 2048
const MaxLifetime = 86400
const MaxBody = 32768

error BadTarget
error BrokenWire

struct Address {
    key: str
    authority: str
    resource: str
    path: str
    query: str
}

// Preserve the distinction between an empty query and no query. Neither
// the decoded pairs nor the fragment are a substitute for the wire key.
Address.Parse(a: &Arena, input: str): BadTarget!Address from a {
    if input.Len() == 0 || input.Len() > TargetBytes {
        fail BadTarget
    }
    for c in input.AsBytes() {
        if c <= 32 || c == 127 || c == b'\\' {
            fail BadTarget
        }
    }
    copy := a.Dup(input) else { fail BadTarget }
    u := url.Parse(a, copy, none) else { fail BadTarget }
    if u.Scheme() != "https" || u.Username() != "" || u.Password() != "" || u.Hostname() == "" {
        fail BadTarget
    }
    origin := u.Origin(a) else { fail BadTarget }
    key := a.Dup(WithoutFragment(u.Href())) else { fail BadTarget }
    if key.Len() > TargetBytes || !key.StartsWith(origin) {
        fail BadTarget
    }
    resource := key[origin.Len()..]
    var path := resource
    var query := ""
    if pair := resource.SplitOnce("?") {
        path = pair.before
        query = pair.after
    }
    return Address(
        key: key,
        authority: origin[8..],
        resource: resource,
        path: path,
        query: query,
    )
}

WithoutFragment(input: str): str from input {
    if split := input.SplitOnce("#") {
        return split.before
    }
    return input
}

struct Intent {
    authorized: bool
    refresh: bool
    validator: int
}

const Ordinary = Intent(authorized: false, refresh: false, validator: 0)

Intent.Headers(&self, a: &Arena): OutOfMemory!str from a {
    if self.authorized {
        return "Authorization: Replay local\r\n"
    }
    if self.refresh {
        return "Cache-Control: no-cache\r\n"
    }
    if self.validator > 0 {
        return try a.Fmt("If-None-Match: \"v{v}\"\r\n", (v: self.validator))
    }
    return ""
}

// Parse the bytes with the same public parser available to an origin.
// Check the raw target and case-insensitive name lookup separately.
Address.Incoming(&self, a: &Arena, io: Io, want: Intent): BrokenWire!Intent {
    extra := want.Headers(a) else { fail BrokenWire }
    path := self.resource
    host := self.authority
    msg := a.Fmt("GET {path} HTTP/1.1\r\nHost: {host}\r\n{extra}\r\n", (path, host, extra)) else { fail BrokenWire }
    var reader := Reader.Of(msg.AsBytes())
    req := http.ReadRequest(a, io, mut reader, RequestBytes) else { fail BrokenWire }
    if req.method != "GET" || req.path != self.path || req.query != self.query || req.body.Len() != 0 {
        fail BrokenWire
    }
    if (req.Header("hOsT") else { "" }) != host {
        fail BrokenWire
    }
    auth := req.Header("authorization") else { "" }
    control := req.Header("cache-control") else { "" }
    tag := req.Header("IF-NONE-MATCH") else { "" }
    var revision := 0
    if tag != "" {
        if !tag.StartsWith("\"v") || !tag.EndsWith("\"") || tag.Len() < 4 {
            fail BrokenWire
        }
        revision = Number(tag[2..tag.Len() - 1], MaxLines) else { fail BrokenWire }
    }
    got := Intent(authorized: auth == "Replay local", refresh: control == "no-cache", validator: revision)
    if got.authorized != want.authorized || got.refresh != want.refresh || got.validator != want.validator {
        fail BrokenWire
    }
    return got
}

struct Outgoing {
    status: int
    directive: str
    tag: str
    content: str
}

// Even a 304 carries the validator and cache policy. A 404 must not
// accidentally match a request for revision zero.
Reply.Outgoing(&self, a: &Arena, intent: Intent): OutOfMemory!Outgoing from self, a {
    var code := self.status
    var tag := ""
    var control := "no-store"
    if self.status == 200 {
        tag = try a.Fmt("\"v{v}\"", (v: self.asset.revision))
        if intent.validator == self.asset.revision {
            code = 304
        }
        if self.remaining == 0 {
            control = "private, no-store"
        } else {
            control = try a.Fmt("public, max-age={n}", (n: self.remaining))
        }
    }
    return Outgoing(status: code, directive: control, tag: tag, content: self.asset.body)
}

Outgoing.Emit(&self, a: &Arena, io: Io): http.Error!str from a {
    var res := http.Response.New(a)
    res.Status(self.status)
    try res.Header("Cache-Control", self.directive)
    if self.tag != "" {
        try res.Header("ETag", self.tag)
    }
    // A stale length can arrive from origin metadata. Send has final say.
    // Supply the full representation on 304 to check suppression as well.
    try res.Header("Content-Length", "99999")
    try res.Body(self.content.AsBytes())
    var buffer := Text.New(a)
    var w := buffer.Writer()
    try res.Send(io, mut w)
    return try a.Dup(buffer.Str())
}

Outgoing.Check(&self, a: &Arena, wire: str): BrokenWire!int {
    packet := wire.SplitOnce("\r\n\r\n") else { fail BrokenWire }
    var status := false
    var policy := false
    var validator := false
    var length := -1
    for line in packet.before.Split("\r\n") {
        if !status {
            prefix := a.Fmt("HTTP/1.1 {code} ", (code: self.status)) else { fail BrokenWire }
            if !line.StartsWith(prefix) {
                fail BrokenWire
            }
            status = true
            continue
        }
        h := line.SplitOnce(": ") else { fail BrokenWire }
        if h.before == "ETag" && h.after == self.tag && !validator {
            validator = true
        } else if h.before == "Cache-Control" && h.after == self.directive && !policy {
            policy = true
        } else if h.before == "Content-Length" && length == -1 {
            length = Number(h.after, MaxBody) else { fail BrokenWire }
        } else {
            fail BrokenWire
        }
    }
    if !status || !policy || validator != (self.tag != "") {
        fail BrokenWire
    }
    if self.status == 304 {
        if length != -1 || packet.after != "" {
            fail BrokenWire
        }
        return 0
    }
    if length != self.content.Len() || packet.after != self.content {
        fail BrokenWire
    }
    return length
}
