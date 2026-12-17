// Why: database transactions must never leak open BEGIN blocks on early error
// exits, and callers need Savepoint support and idiomatic `onerr` rollback.
//
// What: TxOptions, linear Tx (Exec, Query, QueryOne, QueryOpt, Savepoint,
// RollbackTo, ReleaseSavepoint, Commit, Rollback, RollbackOrIgnore),
// Conn.Begin, Conn.BeginOpts, and WithTx.
//
// How: Tx is a `linear mut view struct` holding `mut Conn`, so Mk enforces
// exclusive access to the connection and requires every path to end Tx via
// Commit, Rollback, or RollbackOrIgnore (`onerr tx.RollbackOrIgnore(io)`).

/// Options passed to Conn.BeginOpts. Zero-valid: `TxOptions(..zero)` uses server defaults.
export struct TxOptions {
    /// Transaction isolation level (Default uses PostgreSQL's session default).
    export isolation: Isolation
    /// When true, issues `READ ONLY`.
    export read_only: bool
    /// When true (with Serializable + read_only), issues `DEFERRABLE`.
    export deferrable: bool
}

/// A linear PostgreSQL transaction borrowing its Conn exclusively.
/// End with Commit, Rollback, or RollbackOrIgnore (for `onerr`).
export linear mut view struct Tx {
    conn: mut Conn
}

/// Starts a transaction with server default isolation (`BEGIN`).
export Conn.Begin(mut self, a: &Arena, io: Io): Error!Tx from self {
    return try self.BeginOpts(a, io, TxOptions(..zero))
}

/// Starts a transaction with explicit isolation, read_only, and deferrable modes.
export Conn.BeginOpts(mut self, a: &Arena, io: Io, opts: TxOptions): Error!Tx from self {
    if self.tainted {
        fail Closed
    }
    if self.tx_status != b'I' {
        fail BadTxState
    }
    var scratch := try a.Sub()
    defer scratch.Free()
    var sql := Text.New(&scratch)
    try sql.Push("BEGIN")
    match opts.isolation {
        .Default {}
        .ReadUncommitted { try sql.Push(" ISOLATION LEVEL READ UNCOMMITTED") }
        .ReadCommitted { try sql.Push(" ISOLATION LEVEL READ COMMITTED") }
        .RepeatableRead { try sql.Push(" ISOLATION LEVEL REPEATABLE READ") }
        .Serializable { try sql.Push(" ISOLATION LEVEL SERIALIZABLE") }
    }
    if opts.read_only {
        try sql.Push(" READ ONLY")
    }
    if opts.deferrable {
        try sql.Push(" DEFERRABLE")
    }
    _ = try self.ExecSimple(&scratch, io, sql.Str())
    return Tx(conn: self)
}

/// Executes a parameterized SQL command within the transaction.
export Tx.Exec(mut self, a: &Arena, io: Io, sql: str, params: []Param): Error!ExecTag from a {
    return try self.conn.Exec(a, io, sql, params)
}

/// Executes a Simple Query ('Q') within the transaction.
export Tx.ExecSimple(mut self, a: &Arena, io: Io, sql: str): Error!ExecTag from a {
    return try self.conn.ExecSimple(a, io, sql)
}

/// Executes a parameterized SQL query within the transaction.
export Tx.Query(mut self, a: &Arena, io: Io, sql: str, params: []Param): Error!Rows from a {
    return try self.conn.Query(a, io, sql, params)
}

/// Executes a parameterized SQL query expecting exactly one row.
export Tx.QueryOne(mut self, a: &Arena, io: Io, sql: str, params: []Param): Error!Row from a {
    return try self.conn.QueryOne(a, io, sql, params)
}

/// Executes a parameterized SQL query expecting zero or one row.
export Tx.QueryOpt(mut self, a: &Arena, io: Io, sql: str, params: []Param): Error!?Row from a {
    return try self.conn.QueryOpt(a, io, sql, params)
}

/// Creates a named savepoint inside the transaction (`SAVEPOINT "name"`).
export Tx.Savepoint(mut self, a: &Arena, io: Io, name: str): Error!void {
    var scratch := try a.Sub()
    defer scratch.Free()
    q := try QuoteIdent(&scratch, name)
    sql := try scratch.Fmt("SAVEPOINT {q}", (q))
    _ = try self.conn.ExecSimple(&scratch, io, sql)
}

/// Rolls back work performed after the named savepoint (`ROLLBACK TO SAVEPOINT "name"`).
export Tx.RollbackTo(mut self, a: &Arena, io: Io, name: str): Error!void {
    var scratch := try a.Sub()
    defer scratch.Free()
    q := try QuoteIdent(&scratch, name)
    sql := try scratch.Fmt("ROLLBACK TO SAVEPOINT {q}", (q))
    _ = try self.conn.ExecSimple(&scratch, io, sql)
}

/// Releases a previously created savepoint (`RELEASE SAVEPOINT "name"`).
export Tx.ReleaseSavepoint(mut self, a: &Arena, io: Io, name: str): Error!void {
    var scratch := try a.Sub()
    defer scratch.Free()
    q := try QuoteIdent(&scratch, name)
    sql := try scratch.Fmt("RELEASE SAVEPOINT {q}", (q))
    _ = try self.conn.ExecSimple(&scratch, io, sql)
}

/// Commits the transaction (`COMMIT`) and consumes Tx.
/// On error, Tx remains owned by the caller so `onerr tx.RollbackOrIgnore(io)` cleans up.
export Tx.Commit(self, a: &Arena, io: Io): Error!void {
    _ = try self.conn.ExecSimple(a, io, "COMMIT")
    Tx(..) := self
}

/// Rolls back the transaction (`ROLLBACK`) and consumes Tx.
/// On error, Tx remains owned by the caller to consume with RollbackOrIgnore.
export Tx.Rollback(self, a: &Arena, io: Io): Error!void {
    _ = try self.conn.ExecSimple(a, io, "ROLLBACK")
    Tx(..) := self
}

/// Rolls back the transaction best-effort (ignoring errors, no arena required) and
/// consumes Tx. Designed for `onerr tx.RollbackOrIgnore(io)`.
export Tx.RollbackOrIgnore(self, io: Io) {
    self.conn.RollbackBestEffort(io)
    Tx(..) := self
}

/// Runs f inside a transaction on conn, committing on success and rolling back
/// automatically on any error.
export WithTx[T: Plain + Freeze](
    conn: mut Conn,
    a: &Arena,
    io: Io,
    opts: TxOptions,
    f: fn(tx: mut Tx, a: &Arena, io: Io): Error!T,
): Error!T {
    var tx := try conn.BeginOpts(a, io, opts)
    onerr tx.RollbackOrIgnore(io)
    res := try f(mut tx, a, io)
    try tx.Commit(a, io)
    return res
}
