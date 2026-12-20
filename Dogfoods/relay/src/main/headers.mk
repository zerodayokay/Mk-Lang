// Why: the HTTP implementations each own framing on their side of the relay.
// What: ConnectionFields and ForwardField, the forwarding policy.
// How: remove transport fields and any fields named by Connection, and
// let the new exchange supply its own authority, framing and diagnostics.

import httpkit.syntax
import std.http

ConnectionFields(a: &Arena, headers: []http.Header): OutOfMemory!Map[str, bool] from a {
    var local := Map[str, bool].New(a)
    for line in http.Values(headers, "Connection") {
        for token in line.Split(",") {
            name := syntax.TrimOWS(token)
            if syntax.IsToken(name) { try local.Set(try name.ToLower(a), true) }
        }
    }
    return local
}

ForwardField(a: &Arena, name: str, local: &Map[str, bool]): OutOfMemory!bool {
    folded := try name.ToLower(a)
    return match folded {
        "host" | "content-length" | "connection" | "proxy-connection" |
            "keep-alive" | "te" | "trailer" | "transfer-encoding" | "upgrade" |
            "proxy-authorization" | "proxy-authenticate" | "alt-svc" |
            "x-relay-ingress" { false }
        _ { !local.Has(&folded) }
    }
}

HasField(headers: []http.Header, name: str, value: str): bool {
    for line in http.Values(headers, name) {
        if line == value { return true }
    }
    return false
}
