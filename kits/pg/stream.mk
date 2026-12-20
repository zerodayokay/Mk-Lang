// Why: reports need to process many rows without keeping them all.
// Early exit and a late server error both need a path back to ReadyForQuery.
//
// What: RowStream, Conn.Stream, Tx.Stream, Row.Copy and the result protocol
// shared with the existing materializing queries.
//
// How: a stream holds the exclusive connection loan. Each call copies into
// a caller-selected arena. A row that would exceed the byte limit stays in
// the wire buffer, whose single-message bound applies independently.

// This execution always used Execute(0) and Sync. No PortalSuspended or
// second result is expected. NextMsg handles all async messages.
Conn.ResultPart(mut self, io: Io): Error!(body: ?[]u8, tag: str) from self {
    (tag, body) := try self.NextMsg(io)
    if tag == b'D' {
        return (body: some(body), tag: "")
    }
    if tag == b'C' {
        var pos := 0
        name := try ReadCStr(body, mut pos)
        if pos != body.Len() {
            fail Protocol(detail: "trailing CommandComplete bytes")
        }
        return (body: none, tag: name)
    }
    if tag == b'I' && body.Len() == 0 {
        return (body: none, tag: "")
    }
    if tag == b'E' {
        err := ParseServerError(body)
        try self.DrainUntilReady(io)
        fail err
    }
    fail Protocol(detail: "expected DataRow or CommandComplete")
}

Conn.EndResult(mut self, io: Io): Error!void {
    (tag, body) := try self.NextMsg(io)
    if tag == b'E' {
        err := ParseServerError(body)
        try self.DrainUntilReady(io)
        fail err
    }
    if tag != b'Z' || body.Len() != 1 || (body[0] != b'I' && body[0] != b'T' && body[0] != b'E') {
        fail Protocol(detail: "expected ReadyForQuery")
    }
    status := body[0]
    self.tx_status = status
    self.tainted = false
}

/// A single extended query in progress. End the exclusive connection
/// loan with Close or Abandon. Column metadata borrows the query arena.
export linear mut view struct RowStream {
    conn: mut Conn
    cols: []ColDesc
    done: bool
    failed: Cell[bool]
}

/// Execute sql and read the descriptor into a. Holds no rows. Uses the
/// same cache and wire limits as Query. Interrupted exchanges taint Conn.
export Conn.Stream(
    mut self,
    a: &Arena,
    io: Io,
    sql: str,
    params: []Param,
): Error!RowStream from self, a {
    cols := try self.StartExtended(a, io, sql, params, true)
    return RowStream(conn: self, cols, failed: Cell[bool].New(false), ..zero)
}

/// Like Conn.Stream inside this transaction. End the stream before
/// using the transaction again, including for Commit or Rollback.
export Tx.Stream(
    mut self,
    a: &Arena,
    io: Io,
    sql: str,
    params: []Param,
): Error!RowStream from self, a {
    return try self.conn.Stream(a, io, sql, params)
}

/// Borrow the query's column descriptors in result order. O(1), no allocation.
export RowStream.Cols(&self): []ColDesc from self.cols {
    return self.cols
}

/// A batch borrows the stream's descriptors and the supplied row arena.
/// The byte count covers DataRow bodies, including lengths and nulls.
export plain view struct RowBatch {
    cols: []ColDesc
    cells: []?[]u8
    count: int
    bytes: int
}

/// Number of rows in this batch. O(1), no allocation.
export RowBatch.Len(&self): int {
    return self.count
}

/// Sum of DataRow body lengths. O(1), no allocation.
export RowBatch.Bytes(&self): int {
    return self.bytes
}

/// Borrow row i in wire order, in O(1) without allocation.
/// Panics unless 0 <= i < Len().
export RowBatch.Row(&self, i: int): Row from self {
    Assert(i >= 0 && i < self.count)
    n := self.cols.Len()
    return Row(cols: self.cols, cells: self.cells[i * n..(i + 1) * n])
}

// A successful ReadMsg advances past exactly the five-byte header and
// body in rx_buf. Until the next read we can put this whole frame back.
// Notification and parameter messages from NextMsg stay consumed.
RowStream.Pull(
    mut self,
    a: &Arena into cells,
    io: Io,
    room: int,
    cells: mut List[?[]u8],
): Error!(accepted: bool, bytes: int) {
    if self.failed.Load() {
        fail Closed
    }
    if self.done {
        return (accepted: false, bytes: 0)
    }
    onerr self.failed.Store(true)
    max_cols := self.conn.limits.max_columns
    (body, tag: _) := try self.conn.ResultPart(io)
    if data := body {
        size := data.Len()
        if size > room {
            self.conn.wire.rx_pos -= size + 5
            return (accepted: false, bytes: size)
        }
        try AppendDataRow(a, data, self.cols.Len(), max_cols, cells)
        return (accepted: true, bytes: size)
    }
    try self.conn.EndResult(io)
    self.done = true
    return (accepted: false, bytes: 0)
}

/// Copy the next row into a, or return none after ReadyForQuery.
/// Work and storage are linear in that row's size and field count.
/// After an error, end the stream. An interrupted response is discarded.
export RowStream.Next(mut self, a: &Arena, io: Io): Error!?Row from self.cols, a {
    room := self.conn.limits.max_message_bytes
    var cells := List[?[]u8].New(a)
    part := try self.Pull(a, io, room, mut cells)
    if !part.accepted {
        return none
    }
    return some(Row(cols: self.cols, cells: cells.Done()[..]))
}

/// Read up to max_rows and max_bytes of DataRow bodies in wire order.
/// An empty batch indicates completion. The next row stays buffered if
/// it would exceed the byte limit. InvalidBatchLimit and BatchTooSmall
/// are retryable. Other errors end iteration. Storage in a is linear in
/// bytes, fields and rows returned. On failure a may hold a partial batch.
export RowStream.NextBatch(
    mut self,
    a: &Arena,
    io: Io,
    max_rows: int,
    max_bytes: int,
): BatchError!RowBatch from self.cols, a {
    if max_rows <= 0 || max_bytes <= 0 {
        fail InvalidBatchLimit
    }
    var room := max_bytes
    var count := 0
    var cells := List[?[]u8].New(a)
    for count < max_rows && room > 0 {
        part := try self.Pull(a, io, room, mut cells)
        if !part.accepted {
            if part.bytes > 0 && count == 0 {
                fail BatchTooSmall(need: part.bytes)
            }
            break
        }
        room -= part.bytes
        count += 1
    }
    return RowBatch(cols: self.cols, cells: cells.Done()[..], count, bytes: max_bytes - room)
}

// Consume rows without allocating result storage. Preserve late server
// errors, including one after the caller's last requested row.
Conn.DrainRows(mut self, io: Io, n: int): Error!void {
    max_cols := self.limits.max_columns
    for {
        (body, tag: _) := try self.ResultPart(io)
        if data := body {
            try SkipDataRow(data, n, max_cols)
        } else {
            try self.EndResult(io)
            return
        }
    }
}

/// Drain unread rows through ReadyForQuery and consume the stream on
/// success. Work is linear in unread data. Reports a late server error
/// after synchronization. If Close fails, call Abandon.
export RowStream.Close(self, io: Io): Error!void {
    if self.failed.Load() {
        if self.conn.tainted {
            fail Closed
        }
    } else if !self.done {
        // Close can return the linear handle to the caller on failure.
        // A second call must never read past a consumed ReadyForQuery.
        self.failed.Store(true)
        try self.conn.DrainRows(io, self.cols.Len())
    }
    RowStream(..) := self
}

/// Consume the stream in O(1), without I/O. The connection stays tainted
/// unless it already reached ReadyForQuery. Pool release drops it.
export RowStream.Abandon(self) {
    RowStream(..) := self
}

/// Copy descriptors, names and all non-null values into a. The result
/// depends only on a. Costs linear time and space in columns and bytes.
/// On OutOfMemory the source is unchanged and a can hold partial copies.
export Row.Copy(&self, a: &Arena): OutOfMemory!Row from a {
    var names := List[ColDesc].New(a)
    var values := List[?[]u8].New(a)
    for col in self.cols {
        try names.Push(ColDesc(
            name: try a.Dup(col.name),
            table_oid: col.table_oid,
            attr_num: col.attr_num,
            type_oid: col.type_oid,
            type_size: col.type_size,
            type_mod: col.type_mod,
            format: col.format,
        ))
    }
    for cell in self.cells {
        if data := cell {
            bytes := try a.BytesUninit(data.Len())
            bytes.CopyFrom(data)
            try values.Push(some(bytes[..]))
        } else {
            try values.Push(none)
        }
    }
    return Row(cols: names.Done()[..], cells: values.Done()[..])
}
