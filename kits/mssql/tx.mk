// Why: SQL Server transactions must be managed via native TDS TRANS_MGR_REQ
// (0x0E) messages and carry the server-issued TransactionDescriptor inside
// ALL_HEADERS on every statement, with linear ownership preventing leaked open
// transactions on error paths.
//
// What: Tx (linear view struct), Conn.Begin, Conn.BeginOpts, Tx.ExecBatch,
// Tx.Exec, Tx.Query, Tx.QueryMulti, Tx.QueryOne, Tx.QueryOpt, Tx.CallProc,
// Tx.Savepoint, Tx.RollbackTo, Tx.Commit, Tx.Rollback, Tx.RollbackOrIgnore,
// WithTx, and WithTxOpts.
//
// How: pure zero-unsafe Mk borrowing mut Conn exclusively until Commit,
// Rollback, or RollbackOrIgnore consumes Tx; obeys E0411 so `onerr tx.RollbackOrIgnore`
// pairs cleanly with `try tx.Commit`.

/// An active SQL Server transaction exclusively borrowing its Conn.
/// Linear: end with Commit, Rollback, or RollbackOrIgnore.
export linear view struct Tx {
    conn: mut Conn
    active: bool
}

/// Starts a transaction with the session's default isolation level via TDS
/// TRANS_MGR_REQ (TM_BEGIN_XACT).
export Conn.Begin(mut self, a: &Arena, io: Io): Error!Tx from self {
    return try self.BeginOpts(a, io, Isolation.Default)
}

/// Starts a transaction with explicit Isolation level via TDS TRANS_MGR_REQ.
export Conn.BeginOpts(mut self, a: &Arena, io: Io, iso: Isolation): Error!Tx from self {
    if self.closed || self.broken {
        fail Closed
    }
    if self.in_tx || self.tx_desc != 0 {
        fail BadTxState
    }
    var sc := try a.Sub()
    defer sc.Free()
    req := try EncodeTransMgrBegin(&sc, self.tx_desc, iso)
    _ = try self.RoundTrip(&sc, io, PktTransMgrReq, req)
    self.in_tx = true
    return Tx(conn: self, active: true)
}

/// Executes a raw SQL batch inside this transaction.
export Tx.ExecBatch(mut self, a: &Arena, io: Io, sql: str): Error!ExecResult from a {
    if !self.active {
        fail BadTxState
    }
    return try self.conn.ExecBatch(a, io, sql)
}

/// Executes a parameterized statement inside this transaction.
export Tx.Exec(mut self, a: &Arena, io: Io, sql: str, params: []Param): Error!ExecResult from a {
    if !self.active {
        fail BadTxState
    }
    return try self.conn.Exec(a, io, sql, params)
}

/// Runs a parameterized query inside this transaction.
export Tx.Query(mut self, a: &Arena, io: Io, sql: str, params: []Param): Error!Rows from a {
    if !self.active {
        fail BadTxState
    }
    return try self.conn.Query(a, io, sql, params)
}

/// Runs a multi-result query inside this transaction.
export Tx.QueryMulti(
    mut self,
    a: &Arena,
    io: Io,
    sql: str,
    params: []Param,
): Error![]ResultSet from a {
    if !self.active {
        fail BadTxState
    }
    return try self.conn.QueryMulti(a, io, sql, params)
}

/// Runs a single-row query inside this transaction.
export Tx.QueryOne(mut self, a: &Arena, io: Io, sql: str, params: []Param): Error!Row from a {
    if !self.active {
        fail BadTxState
    }
    return try self.conn.QueryOne(a, io, sql, params)
}

/// Runs an optional single-row query inside this transaction.
export Tx.QueryOpt(mut self, a: &Arena, io: Io, sql: str, params: []Param): Error!?Row from a {
    if !self.active {
        fail BadTxState
    }
    return try self.conn.QueryOpt(a, io, sql, params)
}

/// Invokes a stored procedure inside this transaction.
export Tx.CallProc(
    mut self,
    a: &Arena,
    io: Io,
    proc_name: str,
    params: []NamedParam,
): Error!ProcResult from a {
    if !self.active {
        fail BadTxState
    }
    return try self.conn.CallProc(a, io, proc_name, params)
}

/// Creates a named savepoint inside this transaction via TM_SAVE_XACT.
export Tx.Savepoint(mut self, a: &Arena, io: Io, name: str): Error!void {
    if !self.active {
        fail BadTxState
    }
    var sc := try a.Sub()
    defer sc.Free()
    req := try EncodeTransMgrSavepoint(&sc, self.conn.tx_desc, name)
    _ = try self.conn.RoundTrip(&sc, io, PktTransMgrReq, req)
}

/// Rolls back changes since savepoint `name` via TM_ROLLBACK_XACT while keeping
/// the outer transaction active.
export Tx.RollbackTo(mut self, a: &Arena, io: Io, name: str): Error!void {
    if !self.active {
        fail BadTxState
    }
    if name.Len() == 0 {
        fail BadTxState
    }
    var sc := try a.Sub()
    defer sc.Free()
    req := try EncodeTransMgrRollback(&sc, self.conn.tx_desc, name)
    _ = try self.conn.RoundTrip(&sc, io, PktTransMgrReq, req)
}

/// Commits the transaction via TM_COMMIT_XACT and consumes Tx.
/// Obeys E0411: if Commit fails, Tx remains live so `onerr tx.RollbackOrIgnore` runs.
export Tx.Commit(self, a: &Arena, io: Io): Error!void {
    if !self.active {
        fail BadTxState
    }
    var sc := try a.Sub()
    defer sc.Free()
    req := try EncodeTransMgrCommit(&sc, self.conn.tx_desc)
    _ = try self.conn.RoundTrip(&sc, io, PktTransMgrReq, req)
    Tx(conn, ..) := self
    conn.in_tx = false
    conn.tx_desc = 0
}

/// Rolls back the transaction via TM_ROLLBACK_XACT and consumes Tx.
export Tx.Rollback(self, a: &Arena, io: Io): Error!void {
    if !self.active {
        fail BadTxState
    }
    var sc := try a.Sub()
    defer sc.Free()
    req := try EncodeTransMgrRollback(&sc, self.conn.tx_desc, "")
    _ = try self.conn.RoundTrip(&sc, io, PktTransMgrReq, req)
    Tx(conn, ..) := self
    conn.in_tx = false
    conn.tx_desc = 0
}

/// Best-effort rollback for error paths (`onerr tx.RollbackOrIgnore(a, io)`).
/// Always consumes Tx and never fails; marks the connection broken if the wire
/// rollback fails so a Pool will discard rather than reuse a dirty session.
export Tx.RollbackOrIgnore(self, a: &Arena, io: Io) {
    Tx(conn, active) := self
    if !active {
        return
    }
    if conn.closed || conn.broken {
        conn.in_tx = false
        conn.tx_desc = 0
        return
    }
    var sc := a.Sub() else {
        conn.broken = true
        conn.in_tx = false
        return
    }
    defer sc.Free()
    req := EncodeTransMgrRollback(&sc, conn.tx_desc, "") else {
        conn.broken = true
        conn.in_tx = false
        return
    }
    _ = conn.RoundTrip(&sc, io.NoCancel(), PktTransMgrReq, req) else {
        conn.broken = true
    }
    conn.in_tx = false
    conn.tx_desc = 0
}

/// Runs `body` inside a transaction with default isolation, committing on
/// success or rolling back automatically on error.
export WithTx(
    conn: mut Conn,
    a: &Arena,
    io: Io,
    body: fn(mut Tx, &Arena, Io): Error!void,
): Error!void {
    var tx := try conn.Begin(a, io)
    onerr tx.RollbackOrIgnore(a, io)
    try body(mut tx, a, io)
    try tx.Commit(a, io)
}

/// Runs `body` with mutable context `ctx` inside a transaction with explicit
/// isolation, committing on success or rolling back automatically on error.
export WithTxOpts[C](
    conn: mut Conn,
    a: &Arena,
    io: Io,
    iso: Isolation,
    ctx: mut C,
    body: fn(mut C, mut Tx, &Arena, Io): Error!void,
): Error!void {
    var tx := try conn.BeginOpts(a, io, iso)
    onerr tx.RollbackOrIgnore(a, io)
    try body(ctx, mut tx, a, io)
    try tx.Commit(a, io)
}
