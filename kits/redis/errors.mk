// Why: Redis callers need structured error classification (WRONGTYPE, NOAUTH,
// BUSYGROUP, NOSCRIPT, transient cluster/network errors) alongside exact
// transport and TLS failures without arena loans inside error payloads.
//
// What: ErrorText (fixed UTF-8 message buffer), typed Redis errors, open Error
// union including net.Error and tls.Error, server error prefix parsing, and
// classification helpers (ErrorKind, ErrorMessage, IsWrongType, IsNoAuth,
// IsNoScript, IsBusyGroup, IsTransient).
//
// How: Mk error payloads hold plain data and static str values; dynamic server
// error messages are stored in ErrorText ([256]u8 + len) truncated on UTF-8
// scalar boundaries so errors stay Plain, Send, Share, and loan-free.

import std.net
import std.time
import std.tls

/// Maximum bytes preserved in an ErrorText message carried inside an error.
export const MaxErrorTextBytes: int = 256

/// Fixed-capacity UTF-8 text buffer carried inside Redis error payloads so
/// dynamic server messages travel freely across frames and tasks without
/// holding arena loans. Plain, Send, and Share.
export struct ErrorText {
    buf: [MaxErrorTextBytes]u8
    len: int
}

/// Builds an ErrorText from s, truncating cleanly on a UTF-8 scalar boundary
/// when s exceeds MaxErrorTextBytes. O(min(s.Len(), 256)); allocates nothing.
export ErrorText.From(s: str): ErrorText {
    return ErrorText.FromBytes(s.AsBytes())
}

/// Builds an ErrorText from bytes, keeping the longest valid UTF-8 prefix that
/// fits within MaxErrorTextBytes. O(min(b.Len(), 256)); allocates nothing.
export ErrorText.FromBytes(b: []u8): ErrorText {
    var out := Zero[ErrorText]()
    var n := b.Len()
    if n > MaxErrorTextBytes {
        n = MaxErrorTextBytes
        // Back off from any UTF-8 continuation bytes so we never split a scalar.
        for n > 0 && (b[n] & 0xC0) == 0x80 {
            n -= 1
        }
    }
    if n > 0 {
        (mut out.buf[0..n]).CopyFrom(b[0..n])
        match str.From(out.buf[0..n]) {
            ok(_) {}
            err(_) {
                // Replace non-UTF-8 bytes conservatively with '?' so Str() is always valid UTF-8.
                for i in 0..n {
                    if out.buf[i] >= 0x80 {
                        out.buf[i] = b'?'
                    }
                }
            }
        }
        out.len = n
    }
    return out
}

/// Returns the stored message text as a str borrowing self. O(1).
export ErrorText.Str(&self): str from self {
    if self.len <= 0 {
        return ""
    }
    return str.From(self.buf[0..self.len]) else { "" }
}

/// Returns the byte length of the stored message. O(1).
export ErrorText.Len(&self): int {
    return self.len
}

impl Format for ErrorText {
    Format(&self, w: mut Writer): WriteError!void {
        try w.Str(self.Str())
    }
}

/// A Redis server error with its canonical uppercase prefix (e.g. "ERR",
/// "WRONGPASS", "NOGROUP", "READONLY", "OOM", "MOVED") and message text.
export error ServerError(kind: str, message: ErrorText)

/// WRONGTYPE: operation against a key holding the wrong kind of value.
export error WrongType(message: ErrorText)

/// NOAUTH: authentication required before issuing commands.
export error NoAuth(message: ErrorText)

/// BUSYGROUP: consumer group name already exists (XGROUP CREATE).
export error BusyGroup(message: ErrorText)

/// NOSCRIPT: no matching Lua script for the given SHA-1 digest (EVALSHA).
export error NoScript(message: ErrorText)

/// Malformed RESP2/RESP3 wire frame or handshake protocol violation.
export error ProtocolError(detail: str)

/// Wire frame exceeded configured Limits (line length, bulk size, or collection length).
export error FrameTooLarge

/// A bounded pipeline cannot fit the full reply sequence, including
/// headers, CRLF, attributes and skipped pushes, in its wire allowance.
export error ReplyLimit

/// Wire container exceeded Limits.max_depth.
export error NestingTooDeep

/// Server returned a valid RESP value of a different type than the command expected.
export error UnexpectedReply(want: str, got: str)

/// Connection was tainted by an I/O failure or mid-flight cancellation and cannot be reused.
export error DirtyConn

/// Connection pool has been closed and no longer hands out connections.
export error PoolClosed

/// Non-blocking TryAcquire found all pool permits in use.
export error PoolExhausted

/// Malformed Redis connection URL or unsupported URL option.
export error InvalidUrl(detail: str)

/// Open set of Redis command, protocol and pool failures.
export open type RedisError = ServerError | WrongType | NoAuth | BusyGroup | NoScript | ProtocolError | FrameTooLarge | NestingTooDeep | UnexpectedReply | DirtyConn | PoolClosed | PoolExhausted | InvalidUrl

/// Common Redis, pool and transport failures.
export type Error = RedisError | Closed | net.Error | tls.Error

/// ExecBounded, Flush and the resulting Replies can also exceed the
/// cumulative byte allowance. Ordinary commands keep the Error set.
export type ReplyError = Error | ReplyLimit

// IsErrorPrefixToken reports whether tok is a Redis uppercase error code prefix
// such as "ERR", "WRONGTYPE", "BUSYGROUP", or "MOVED".
IsErrorPrefixToken(tok: str): bool {
    b := tok.AsBytes()
    if b.Len() == 0 {
        return false
    }
    var has_upper := false
    for c in b {
        if c >= b'A' && c <= b'Z' {
            has_upper = true
        } else if (c >= b'0' && c <= b'9') || c == b'_' || c == b'-' {
            // Allowed in Redis module/server error prefixes.
        } else {
            return false
        }
    }
    return has_upper
}

// ParseServerErrorLine splits a raw Redis error line ("WRONGTYPE Operation ...")
// into its prefix kind and trailing message slice without allocating.
ParseServerErrorLine(raw: str): (kind: str, message: str) from raw {
    if parts := raw.SplitOnce(" ") {
        if IsErrorPrefixToken(parts.before) {
            return (kind: parts.before, message: parts.after)
        }
        return (kind: "ERR", message: raw)
    }
    if IsErrorPrefixToken(raw) {
        return (kind: raw, message: "")
    }
    return (kind: "ERR", message: raw)
}

// CanonicalKind maps a known Redis server error prefix to a static str so error
// payloads remain completely loan-free. Unknown custom prefixes return none.
CanonicalKind(kind: str): ?str {
    return match kind {
        "ERR" { some("ERR") }
        "WRONGTYPE" { some("WRONGTYPE") }
        "NOAUTH" { some("NOAUTH") }
        "WRONGPASS" { some("WRONGPASS") }
        "BUSYGROUP" { some("BUSYGROUP") }
        "NOGROUP" { some("NOGROUP") }
        "NOSCRIPT" { some("NOSCRIPT") }
        "READONLY" { some("READONLY") }
        "OOM" { some("OOM") }
        "MOVED" { some("MOVED") }
        "ASK" { some("ASK") }
        "TRYAGAIN" { some("TRYAGAIN") }
        "CLUSTERDOWN" { some("CLUSTERDOWN") }
        "LOADING" { some("LOADING") }
        "CROSSSLOT" { some("CROSSSLOT") }
        "EXECABORT" { some("EXECABORT") }
        "NOPERM" { some("NOPERM") }
        "NOPROTO" { some("NOPROTO") }
        "MASTERDOWN" { some("MASTERDOWN") }
        "BUSY" { some("BUSY") }
        "MISCONF" { some("MISCONF") }
        "UNBLOCKED" { some("UNBLOCKED") }
        "MAXCLIENTS" { some("MAXCLIENTS") }
        "NOSUB" { some("NOSUB") }
        _ { none }
    }
}

// ClassifyServerError converts a parsed Redis server error (kind, message)
// into a typed redis.Error.
ClassifyServerError(kind: str, message: str): Error {
    msg := ErrorText.From(message)
    return match kind {
        "WRONGTYPE" { WrongType(message: msg) }
        "NOAUTH" { NoAuth(message: msg) }
        "BUSYGROUP" { BusyGroup(message: msg) }
        "NOSCRIPT" { NoScript(message: msg) }
        _ {
            if k := CanonicalKind(kind) {
                ServerError(kind: k, message: msg)
            } else {
                // Preserve unknown custom module prefix inside message text.
                var buf: [MaxErrorTextBytes]u8 = [0; MaxErrorTextBytes]
                var n := 0
                kb := kind.AsBytes()
                for c in kb {
                    if n >= MaxErrorTextBytes {
                        break
                    }
                    buf[n] = c
                    n += 1
                }
                if message.Len() > 0 && n < MaxErrorTextBytes {
                    buf[n] = b' '
                    n += 1
                    mb := message.AsBytes()
                    for c in mb {
                        if n >= MaxErrorTextBytes {
                            break
                        }
                        buf[n] = c
                        n += 1
                    }
                }
                ServerError(kind: "SERVER", message: ErrorText.FromBytes(buf[0..n]))
            }
        }
    }
}

/// Returns the Redis server error prefix (e.g. "WRONGTYPE", "NOAUTH",
/// "WRONGPASS", "BUSYGROUP", "NOSCRIPT", "NOGROUP", "ERR") when e came from
/// the Redis server, else none. O(1); allocates nothing.
export ErrorKind(e: Error): ?str {
    return match e {
        WrongType(..) { some("WRONGTYPE") }
        NoAuth(..) { some("NOAUTH") }
        BusyGroup(..) { some("BUSYGROUP") }
        NoScript(..) { some("NOSCRIPT") }
        ServerError(kind, ..) { some(kind) }
        _ { none }
    }
}

/// Returns the human-readable message carried by e when e carries text
/// (server errors, Protocol, InvalidUrl), else none. O(1); allocates nothing.
export ErrorMessage(e: &Error): ?str from e {
    return match e {
        WrongType(message) { some(message.Str()) }
        NoAuth(message) { some(message.Str()) }
        BusyGroup(message) { some(message.Str()) }
        NoScript(message) { some(message.Str()) }
        ServerError(message, ..) { some(message.Str()) }
        ProtocolError(detail) { some(*detail) }
        InvalidUrl(detail) { some(*detail) }
        _ { none }
    }
}

/// Reports whether e is a Redis WRONGTYPE error. O(1).
export IsWrongType(e: Error): bool {
    return match e {
        WrongType(..) { true }
        _ { false }
    }
}

/// Reports whether e is an authentication error (NOAUTH or WRONGPASS). O(1).
export IsNoAuth(e: Error): bool {
    return match e {
        NoAuth(..) { true }
        ServerError(kind, ..) { kind == "WRONGPASS" || kind == "NOAUTH" }
        _ { false }
    }
}

/// Reports whether e is a Redis NOSCRIPT error (EVALSHA cache miss). O(1).
export IsNoScript(e: Error): bool {
    return match e {
        NoScript(..) { true }
        _ { false }
    }
}

/// Reports whether e is a Redis BUSYGROUP error (consumer group already exists). O(1).
export IsBusyGroup(e: Error): bool {
    return match e {
        BusyGroup(..) { true }
        _ { false }
    }
}

/// Reports whether e is a transient failure that callers may reasonably retry
/// on a fresh connection (network resets/refusals, timeouts, closed/dirty
/// connections, pool exhaustion, or LOADING/TRYAGAIN/CLUSTERDOWN/BUSY/MASTERDOWN/READONLY).
export IsTransient(e: Error): bool {
    return match e {
        net.Reset | net.Refused | net.Unreachable | time.TimedOut | Closed | DirtyConn | PoolExhausted { true }
        ServerError(kind, ..) {
            match kind {
                "LOADING" | "TRYAGAIN" | "CLUSTERDOWN" | "BUSY" | "MASTERDOWN" | "READONLY" { true }
                _ { false }
            }
        }
        _ { false }
    }
}
