// Why: bulk data ingestion and extraction in PostgreSQL run orders of magnitude
// faster via COPY IN / COPY OUT streaming sub-protocols than row-by-row INSERTs.
//
// What: linear CopyIn (WriteChunk, Finish, Abort, Abandon) and linear CopyOut
// (NextChunk, Close, Abandon), plus Conn.CopyIn and Conn.CopyOut.
//
// How: CopyIn and CopyOut borrow `mut Conn` linearly so the connection cannot
// be used for other queries mid-stream and unclosed streams taint the connection.

/// A linear COPY IN stream (`COPY ... FROM STDIN`).
/// End with Finish, Abort, or Abandon.
export linear mut view struct CopyIn {
    conn: mut Conn
    export format: u8
    export num_cols: i16
}

/// A linear COPY OUT stream (`COPY ... TO STDOUT`).
/// End with Close or Abandon.
export linear mut view struct CopyOut {
    conn: mut Conn
    export format: u8
    export num_cols: i16
    done: bool
}

/// Initiates a `COPY ... FROM STDIN` streaming transfer on this connection.
export Conn.CopyIn(mut self, a: &Arena, io: Io, sql: str): Error!CopyIn from self {
    _ = a
    if self.tainted {
        fail Closed
    }
    alloc := self.heap.Alloc()
    self.wire.ClearTx()
    onerr self.wire.ClearTx()
    try self.wire.WriteQuery(alloc, sql)
    self.tainted = true
    try self.FlushTx(io)
    for {
        (tag, body) := try self.NextMsg(io)
        if tag == b'G' {
            if body.Len() < 3 {
                fail Protocol(detail: "truncated CopyInResponse")
            }
            fmt_code := body[0]
            ncols := GetBeI16(body, 1)
            return CopyIn(conn: self, format: fmt_code, num_cols: ncols)
        }
        if tag == b'E' {
            err := ParseServerError(body)
            try self.DrainUntilReady(io)
            fail err
        }
        if tag == b'Z' {
            if body.Len() != 1 {
                fail Protocol(detail: "invalid ReadyForQuery length")
            }
            status := body[0]
            self.tx_status = status
            self.tainted = false
            fail CopyAborted(reason: "statement did not initiate COPY IN")
        }
        fail CopyAborted(reason: "unexpected message starting COPY IN")
    }
}

/// Sends one CopyData ('d') chunk to the server.
export CopyIn.WriteChunk(mut self, io: Io, chunk: []u8): Error!void {
    if chunk.Len() == 0 {
        return
    }
    alloc := self.conn.heap.Alloc()
    self.conn.tainted = true
    self.conn.wire.ClearTx()
    onerr self.conn.wire.ClearTx()
    try self.conn.wire.WriteCopyData(alloc, chunk)
    try self.conn.FlushTx(io)
}

/// Sends CopyDone ('c'), waits for CommandComplete and ReadyForQuery, and consumes CopyIn.
export CopyIn.Finish(self, a: &Arena, io: Io): Error!ExecTag from a {
    alloc := self.conn.heap.Alloc()
    self.conn.tainted = true
    self.conn.wire.ClearTx()
    onerr self.conn.wire.ClearTx()
    try self.conn.wire.WriteCopyDone(alloc)
    try self.conn.FlushTx(io)
    var tag := ExecTag(tag: "", rows_affected: 0)
    var saved_err: ?Error = none
    for {
        (tag: mtag, body) := try self.conn.NextMsg(io)
        if mtag == b'C' {
            var pos := 0
            raw_tag := try ReadCStr(body, mut pos)
            tag = ParseExecTag(try a.Dup(raw_tag))
        } else if mtag == b'E' {
            if saved_err.IsNone() {
                saved_err = some(ParseServerError(body))
            }
        } else if mtag == b'Z' {
            if body.Len() != 1 {
                fail Protocol(detail: "invalid ReadyForQuery length")
            }
            status := body[0]
            self.conn.tx_status = status
            if e := saved_err {
                fail e
            }
            self.conn.tainted = false
            break
        }
    }
    CopyIn(..) := self
    return tag
}

/// Sends CopyFail ('f') with msg, drains the expected error and ReadyForQuery so
/// the connection stays synchronized and reusable, and consumes CopyIn.
export CopyIn.Abort(self, io: Io, msg: str): Error!void {
    alloc := self.conn.heap.Alloc()
    self.conn.tainted = true
    self.conn.wire.ClearTx()
    onerr self.conn.wire.ClearTx()
    try self.conn.wire.WriteCopyFail(alloc, msg)
    try self.conn.FlushTx(io)
    try self.conn.DrainUntilReady(io)
    CopyIn(..) := self
}

/// Abandons an active COPY IN without talking to the server, marking Conn tainted.
export CopyIn.Abandon(self) {
    self.conn.tainted = true
    CopyIn(..) := self
}

/// Initiates a `COPY ... TO STDOUT` streaming transfer on this connection.
export Conn.CopyOut(mut self, a: &Arena, io: Io, sql: str): Error!CopyOut from self {
    _ = a
    if self.tainted {
        fail Closed
    }
    alloc := self.heap.Alloc()
    self.wire.ClearTx()
    onerr self.wire.ClearTx()
    try self.wire.WriteQuery(alloc, sql)
    self.tainted = true
    try self.FlushTx(io)
    for {
        (tag, body) := try self.NextMsg(io)
        if tag == b'H' {
            if body.Len() < 3 {
                fail Protocol(detail: "truncated CopyOutResponse")
            }
            fmt_code := body[0]
            ncols := GetBeI16(body, 1)
            return CopyOut(conn: self, format: fmt_code, num_cols: ncols, done: false)
        }
        if tag == b'E' {
            err := ParseServerError(body)
            try self.DrainUntilReady(io)
            fail err
        }
        if tag == b'Z' {
            if body.Len() != 1 {
                fail Protocol(detail: "invalid ReadyForQuery length")
            }
            status := body[0]
            self.tx_status = status
            self.tainted = false
            fail CopyAborted(reason: "statement did not initiate COPY OUT")
        }
        fail CopyAborted(reason: "unexpected message starting COPY OUT")
    }
}

/// Reads the next CopyData ('d') chunk into a, or returns none at CopyDone ('c').
export CopyOut.NextChunk(mut self, a: &Arena, io: Io): Error!?[]u8 from a {
    if self.done {
        return none
    }
    for {
        (tag: mtag, body) := try self.conn.NextMsg(io)
        if mtag == b'd' {
            out := try a.BytesUninit(body.Len())
            out.CopyFrom(body)
            return some(out[..])
        }
        if mtag == b'c' {
            try self.conn.DrainUntilReady(io)
            self.done = true
            return none
        }
        if mtag == b'E' {
            err := ParseServerError(body)
            try self.conn.DrainUntilReady(io)
            self.done = true
            fail err
        }
        self.conn.tainted = true
        fail CopyAborted(reason: "unexpected message during COPY OUT")
    }
}

/// Drains any unread COPY OUT chunks through ReadyForQuery and consumes CopyOut.
export CopyOut.Close(self, io: Io): Error!void {
    if !self.done {
        try self.conn.DrainUntilReady(io)
    }
    CopyOut(..) := self
}

/// Abandons CopyOut without network I/O; marks Conn tainted if unread data remained.
export CopyOut.Abandon(self) {
    if !self.done {
        self.conn.tainted = true
    }
    CopyOut(..) := self
}
