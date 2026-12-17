// Why: callers need structured, actionable SQL Server error types covering
// T-SQL server errors, SSPI/login failures, TLS policy violations, TDS framing
// faults, type mismatches, pool exhaustion, and transport errors.
//
// What: ErrorText, ShortText, all mssql error declarations, the Error union,
// plus ErrorNumber, ErrorMessage, ErrorServer, ErrorProc, IsUniqueViolation,
// IsForeignKeyViolation, IsDeadlock, and IsTransient.
//
// How: ServerError embeds inline UTF-8 text structs (ErrorText/ShortText) with
// Format impls so ServerError and Error are 100% plain with zero arena loans
// while printing readable SQL Server diagnostics directly with `{e}`.

import std.net
import std.time
import std.tls

/// Inline UTF-8 error message buffer (up to 256 bytes, plain, Format-enabled).
export struct ErrorText {
    buf: [256]u8
    len: u16
}

/// Returns the valid UTF-8 string stored in this ErrorText.
export ErrorText.Str(&self): str from self {
    return str.From(self.buf[0..int(self.len)]) else { "" }
}

impl Format for ErrorText {
    Format(&self, w: mut Writer): WriteError!void {
        try w.Str(self.Str())
    }
}

/// Inline UTF-8 identifier buffer for server/proc names (up to 64 bytes, plain).
export struct ShortText {
    buf: [64]u8
    len: u8
}

/// Returns the valid UTF-8 string stored in this ShortText.
export ShortText.Str(&self): str from self {
    return str.From(self.buf[0..int(self.len)]) else { "" }
}

impl Format for ShortText {
    Format(&self, w: mut Writer): WriteError!void {
        try w.Str(self.Str())
    }
}

/// A structured error reported by SQL Server via a TDS ERROR (0xAA) token.
export error ServerError(
    number: i32,
    state: u8,
    class: u8,
    message: ErrorText,
    server: ShortText,
    proc: ShortText,
    line: i32,
)

/// Authentication or LOGIN7 handshake was rejected by the server or client.
export error LoginFailed(reason: str)

/// Windows SSPI Negotiate/NTLM security call failed with SECURITY_STATUS.
export error SspiFailed(status: i32, step: str)

/// Encryption policy requires TLS, or server demanded encryption when disabled.
export error TlsRequired

/// Requested transport or auth mode is unsupported on this operating system.
export error UnsupportedTransport

/// Malformed or unexpected TDS wire framing, token, or protocol state.
export error Protocol(detail: str)

/// Column value cannot be read as the requested Mk type.
export error TypeMismatch(col: int, tds_type: u8, want: str)

/// QueryOne found zero rows.
export error NoRows

/// QueryOne or QueryOpt found more than one row.
export error TooManyRows

/// Operation attempted on a Pool that has already been closed.
export error PoolClosed

/// Pool could not acquire a connection within limits or scope cancellation.
export error PoolExhausted

/// Connection URL failed to parse or contained invalid option values.
export error InvalidUrl(detail: str)

/// Request was cancelled by a TDS ATTENTION (0x06) signal acknowledged by server.
export error CanceledByAttn

/// Transaction operation was called in an invalid state (already ended or nested).
export error BadTxState

/// Every failure returned by mssql operations. Open (via net.Error/tls.Error) so callers keep a `_` arm.
export type Error = ServerError | LoginFailed | SspiFailed | TlsRequired | UnsupportedTransport | Protocol | TypeMismatch | NoRows | TooManyRows | PoolClosed | PoolExhausted | InvalidUrl | CanceledByAttn | Closed | BadTxState | net.Error | tls.Error

// Copies valid UTF-8 prefix of s into dst without splitting a multi-byte scalar.
CopyUtf8Trunc(dst: mut []u8, s: str): int {
    b := s.AsBytes()
    var n := if b.Len() < dst.Len() { b.Len() } else { dst.Len() }
    if n < b.Len() {
        for n > 0 && (b[n] & 0xC0) == 0x80 {
            n -= 1
        }
    }
    if n > 0 {
        (mut dst[0..n]).CopyFrom(b[0..n])
    }
    return n
}

// Constructs a ServerError from wire strings with safe UTF-8 truncation.
MakeServerError(
    number: i32,
    state: u8,
    class: u8,
    msg: str,
    srv: str,
    prc: str,
    line: i32,
): ServerError {
    var mb: [256]u8 = [0; 256]
    ml := CopyUtf8Trunc(mut mb, msg)
    var sb: [64]u8 = [0; 64]
    sl := CopyUtf8Trunc(mut sb, srv)
    var pb: [64]u8 = [0; 64]
    pl := CopyUtf8Trunc(mut pb, prc)
    return ServerError(
        number,
        state,
        class,
        message: ErrorText(buf: mb, len: Trunc[u16](ml)),
        server: ShortText(buf: sb, len: Trunc[u8](sl)),
        proc: ShortText(buf: pb, len: Trunc[u8](pl)),
        line,
    )
}

/// Returns the SQL Server error text carried by a ServerError, or detail for other errors.
export ErrorMessage(e: &Error): str from e {
    return match e {
        ServerError(message, ..) { message.Str() }
        LoginFailed(reason) { *reason }
        SspiFailed(step, ..) { *step }
        Protocol(detail) { *detail }
        TypeMismatch(want, ..) { *want }
        InvalidUrl(detail) { *detail }
        _ { "" }
    }
}

/// Returns the SQL Server name carried by a ServerError, or "".
export ErrorServer(e: &Error): str from e {
    return match e {
        ServerError(server, ..) { server.Str() }
        _ { "" }
    }
}

/// Returns the stored procedure name carried by a ServerError, or "".
export ErrorProc(e: &Error): str from e {
    return match e {
        ServerError(proc, ..) { proc.Str() }
        _ { "" }
    }
}

/// Returns the SQL Server error number when e is a ServerError, else none.
export ErrorNumber(e: &Error): ?i32 {
    return match *e {
        ServerError(number, ..) { some(number) }
        _ { none }
    }
}

/// Reports whether e is a SQL Server unique key or primary key violation
/// (error numbers 2627 or 2601).
export IsUniqueViolation(e: &Error): bool {
    n := ErrorNumber(e) else return false
    return n == 2627 || n == 2601
}

/// Reports whether e is a SQL Server foreign key constraint violation (547).
export IsForeignKeyViolation(e: &Error): bool {
    n := ErrorNumber(e) else return false
    return n == 547
}

/// Reports whether e is a SQL Server deadlock victim error (1205).
export IsDeadlock(e: &Error): bool {
    n := ErrorNumber(e) else return false
    return n == 1205
}

/// Reports whether e is likely transient and safe to retry (deadlock, lock
/// timeout, Azure/SQL transient throttling, connection reset, or timeout).
export IsTransient(e: &Error): bool {
    return match *e {
        ServerError(number, ..) {
            number == 1205 || number == 1222 || number == 4060 || number == 10928 || number == 10929 || number == 40197 || number == 40501 || number == 40613 || number == 49918 || number == 49919 || number == 49920
        }
        net.Reset | time.TimedOut { true }
        _ { false }
    }
}
