// Why: PostgreSQL operations fail across wire protocol errors, typed server
// ErrorResponse diagnostics (SQLSTATE, constraint, table, column), type
// mismatches, pooling limits, and underlying net/tls transport failures.
//
// What: inline UTF-8-safe error text carriers (SqlCode, ErrTag, ErrIdent,
// ErrHint, ErrDetail, ErrMsg), ServerError with field accessor methods,
// all package-local errors, the open pg.Error union, and SQLSTATE classifiers.
//
// How: Mk error payloads are Plain and carry no non-static borrows (E0605), so
// ServerError stores dynamic server diagnostic strings in compact UTF-8-safe
// fixed buffers that implement Format and expose zero-copy Str(&self) views.

import std.net
import std.time
import std.tls

// Utf8PrefixLen returns the largest byte prefix of b with length <= max_len
// that does not split a multi-byte UTF-8 sequence.
Utf8PrefixLen(b: []u8, max_len: int): int {
    var n := if b.Len() < max_len { b.Len() } else { max_len }
    if n == b.Len() {
        return n
    }
    // Back up past any UTF-8 continuation bytes (10xxxxxx).
    for n > 0 && (b[n] & 0xC0) == 0x80 {
        n -= 1
    }
    return n
}

/// Five-character PostgreSQL SQLSTATE code stored inline (e.g., "23505").
export struct SqlCode {
    buf: [5]u8
    len: u8
}

/// Copies up to 5 UTF-8 bytes into a SqlCode.
export SqlCode.From(s: str): SqlCode {
    b := s.AsBytes()
    n := Utf8PrefixLen(b, 5)
    var buf: [5]u8 = [0; 5]
    (mut buf[0..n]).CopyFrom(b[0..n])
    return SqlCode(buf, len: Trunc[u8](n))
}

/// Views the stored SQLSTATE text.
export SqlCode.Str(&self): str from self {
    return str.From(self.buf[0..int(self.len)]) else { "" }
}

impl Format for SqlCode {
    Format(&self, w: mut Writer): WriteError!void {
        try w.Str(self.Str())
    }
}

/// Short inline UTF-8 diagnostic tag (up to 16 bytes, e.g. "ERROR", "FATAL").
export struct ErrTag {
    buf: [16]u8
    len: u8
}

/// Copies up to 16 UTF-8 bytes into an ErrTag.
export ErrTag.From(s: str): ErrTag {
    b := s.AsBytes()
    n := Utf8PrefixLen(b, 16)
    var buf: [16]u8 = [0; 16]
    (mut buf[0..n]).CopyFrom(b[0..n])
    return ErrTag(buf, len: Trunc[u8](n))
}

/// Views the stored tag text.
export ErrTag.Str(&self): str from self {
    return str.From(self.buf[0..int(self.len)]) else { "" }
}

impl Format for ErrTag {
    Format(&self, w: mut Writer): WriteError!void {
        try w.Str(self.Str())
    }
}

/// Inline UTF-8 PostgreSQL identifier (up to 64 bytes, covering NAMEDATALEN=63).
export struct ErrIdent {
    buf: [64]u8
    len: u8
}

/// Copies up to 64 UTF-8 bytes into an ErrIdent.
export ErrIdent.From(s: str): ErrIdent {
    b := s.AsBytes()
    n := Utf8PrefixLen(b, 64)
    var buf: [64]u8 = [0; 64]
    (mut buf[0..n]).CopyFrom(b[0..n])
    return ErrIdent(buf, len: Trunc[u8](n))
}

/// Views the stored identifier text.
export ErrIdent.Str(&self): str from self {
    return str.From(self.buf[0..int(self.len)]) else { "" }
}

impl Format for ErrIdent {
    Format(&self, w: mut Writer): WriteError!void {
        try w.Str(self.Str())
    }
}

/// Inline UTF-8 server hint text (up to 96 bytes).
export struct ErrHint {
    buf: [96]u8
    len: u8
}

/// Copies up to 96 UTF-8 bytes into an ErrHint.
export ErrHint.From(s: str): ErrHint {
    b := s.AsBytes()
    n := Utf8PrefixLen(b, 96)
    var buf: [96]u8 = [0; 96]
    (mut buf[0..n]).CopyFrom(b[0..n])
    return ErrHint(buf, len: Trunc[u8](n))
}

/// Views the stored hint text.
export ErrHint.Str(&self): str from self {
    return str.From(self.buf[0..int(self.len)]) else { "" }
}

impl Format for ErrHint {
    Format(&self, w: mut Writer): WriteError!void {
        try w.Str(self.Str())
    }
}

/// Inline UTF-8 server detail text (up to 96 bytes).
export struct ErrDetail {
    buf: [96]u8
    len: u8
}

/// Copies up to 96 UTF-8 bytes into an ErrDetail.
export ErrDetail.From(s: str): ErrDetail {
    b := s.AsBytes()
    n := Utf8PrefixLen(b, 96)
    var buf: [96]u8 = [0; 96]
    (mut buf[0..n]).CopyFrom(b[0..n])
    return ErrDetail(buf, len: Trunc[u8](n))
}

/// Views the stored detail text.
export ErrDetail.Str(&self): str from self {
    return str.From(self.buf[0..int(self.len)]) else { "" }
}

impl Format for ErrDetail {
    Format(&self, w: mut Writer): WriteError!void {
        try w.Str(self.Str())
    }
}

/// Inline UTF-8 server error message (up to 160 bytes).
export struct ErrMsg {
    buf: [160]u8
    len: u8
}

/// Copies up to 160 UTF-8 bytes into an ErrMsg.
export ErrMsg.From(s: str): ErrMsg {
    b := s.AsBytes()
    n := Utf8PrefixLen(b, 160)
    var buf: [160]u8 = [0; 160]
    (mut buf[0..n]).CopyFrom(b[0..n])
    return ErrMsg(buf, len: Trunc[u8](n))
}

/// Views the stored message text.
export ErrMsg.Str(&self): str from self {
    return str.From(self.buf[0..int(self.len)]) else { "" }
}

impl Format for ErrMsg {
    Format(&self, w: mut Writer): WriteError!void {
        try w.Str(self.Str())
    }
}

/// A structured PostgreSQL ErrorResponse ('E') returned by the server.
export error ServerError(
    severity: ErrTag,
    code: SqlCode,
    message: ErrMsg,
    detail: ErrDetail,
    hint: ErrHint,
    constraint: ErrIdent,
    schema: ErrIdent,
    table: ErrIdent,
    column: ErrIdent,
)

/// Returns the non-localized severity (e.g., "ERROR", "FATAL", "PANIC").
export ServerError.Severity(&self): str from self {
    return self.severity.Str()
}

/// Returns the 5-character SQLSTATE code (e.g., "23505").
export ServerError.Code(&self): str from self {
    return self.code.Str()
}

/// Returns the primary human-readable error message.
export ServerError.Message(&self): str from self {
    return self.message.Str()
}

/// Returns the optional secondary error detail.
export ServerError.Detail(&self): str from self {
    return self.detail.Str()
}

/// Returns the optional server hint.
export ServerError.Hint(&self): str from self {
    return self.hint.Str()
}

/// Returns the constraint name when applicable.
export ServerError.Constraint(&self): str from self {
    return self.constraint.Str()
}

/// Returns the schema name when applicable.
export ServerError.Schema(&self): str from self {
    return self.schema.Str()
}

/// Returns the table name when applicable.
export ServerError.Table(&self): str from self {
    return self.table.Str()
}

/// Returns the column name when applicable.
export ServerError.Column(&self): str from self {
    return self.column.Str()
}

/// The server rejected SSL/TLS negotiation when SslMode required TLS.
export error SslRequired

/// Authentication failed (unsupported method, missing credentials, or rejection).
export error AuthFailed(reason: str)

/// SCRAM-SHA-256 handshake failed (invalid server payload, nonce, or signature).
export error ScramFailed

/// Wire protocol violation, malformed message, or Limits bound exceeded.
export error Protocol(detail: str)

/// Column value could not be decoded into the requested Mk type or was NULL.
export error TypeMismatch(col: int, oid: u32, want: str)

/// QueryOne returned zero rows.
export error NoRows

/// QueryOne or QueryOpt returned more than one row.
export error TooManyRows

/// A batch needs positive row and byte bounds. No row was consumed.
export error InvalidBatchLimit

/// The first DataRow needs this many body bytes. Increase the byte
/// allowance, call Next, or end the stream. No row was consumed.
export error BatchTooSmall(need: int)

/// Operation attempted on a closed Pool.
export error PoolClosed

/// Pool could not obtain a connection within the deadline or capacity limit.
export error PoolExhausted

/// ParseUrl rejected a malformed PostgreSQL connection URI.
export error InvalidUrl(detail: str)

/// A COPY IN or COPY OUT stream was aborted or failed mid-transfer.
export error CopyAborted(reason: str)

/// Invalid transaction state (e.g., nested Begin or already-ended Tx).
export error BadTxState

/// Package-local PostgreSQL protocol, server, type, and pool errors.
export open type PgError =
    ServerError | SslRequired | AuthFailed | ScramFailed | Protocol | TypeMismatch | NoRows | TooManyRows | PoolClosed | PoolExhausted | InvalidUrl | CopyAborted | BadTxState

/// Common PostgreSQL, pool and transport failures.
export type Error = PgError | Closed | net.Error | tls.Error

/// RowStream.NextBatch can also reject a limit without consuming the row.
export type BatchError = Error | InvalidBatchLimit | BatchTooSmall

/// Returns the 5-character SQLSTATE code when e is a ServerError, else none.
export SqlState(e: &Error): ?str from e {
    return match e {
        ServerError(code, ..) { some(code.Str()) }
        _ { none }
    }
}

/// Reports whether e is a PostgreSQL unique_violation (SQLSTATE 23505).
export IsUniqueViolation(e: Error): bool {
    return match &e {
        ServerError(code, ..) { code.Str() == "23505" }
        _ { false }
    }
}

/// Reports whether e is a PostgreSQL foreign_key_violation (SQLSTATE 23503).
export IsForeignKeyViolation(e: Error): bool {
    return match &e {
        ServerError(code, ..) { code.Str() == "23503" }
        _ { false }
    }
}

/// Reports whether e is a PostgreSQL serialization_failure (SQLSTATE 40001).
export IsSerializationFailure(e: Error): bool {
    return match &e {
        ServerError(code, ..) { code.Str() == "40001" }
        _ { false }
    }
}

/// Reports whether e is a PostgreSQL deadlock_detected (SQLSTATE 40P01).
export IsDeadlock(e: Error): bool {
    return match &e {
        ServerError(code, ..) { code.Str() == "40P01" }
        _ { false }
    }
}

/// Reports whether e is a transient error suitable for safe transaction retry:
/// serialization failure (40001), deadlock (40P01), lock not available (55P03),
/// server restart/shutdown (57P01/57P02/57P03), connection exception (08*),
/// network Reset, or TimedOut.
export IsTransient(e: Error): bool {
    return match &e {
        ServerError(code, ..) {
            c := code.Str()
            c == "40001" || c == "40P01" || c == "55P03" || c == "57P01" || c == "57P02" || c == "57P03" || c.StartsWith("08")
        }
        net.Reset { true }
        time.TimedOut { true }
        _ { false }
    }
}
