// Why: reading a report one row at a time should keep neither the whole
// response nor every decoded row in memory.
//
// What: Conn.Stream, Conn.StreamProc, Tx.Stream and a linear RowStream.
//
// How: the connection is unavailable until the final DONE and message
// boundary. Decoded events borrow the caller's row arena. A separate
// copy of the current descriptor is reused across result sets.

import std.time

/// One event in wire order. Begin and End also delimit empty result sets.
/// A procedure can send Status and Output after its last result set.
/// Count represents a counted statement that returned no columns.
export enum ResultItem {
    Begin(cols: []Column)
    Data(row: Row)
    End(rows_affected: i64)
    Count(rows_affected: i64)
    Info(info: ServerInfo)
    Status(code: i32)
    Output(param: ReturnParam)
}

// Keep the schema in two reusable arrays with no references into the
// current row or into the stream itself. A row receives one contiguous
// name block and one descriptor array, including for an empty name.
struct StoredColumn {
    layout: Column
    end: int
}

Column.Named(&self, name: str): Column from name {
    return Column(
        name,
        tds_type: self.tds_type,
        nullable: self.nullable,
        max_len: self.max_len,
        precision: self.precision,
        scale: self.scale,
        is_plp: self.is_plp,
        collation: self.collation,
    )
}

struct ResultSchema {
    cols: List[StoredColumn]
    names: List[u8]
}

ResultSchema.Set(mut self, cols: []Column): OutOfMemory!void {
    self.cols.Clear()
    self.names.Clear()
    try self.cols.Reserve(cols.Len())
    for col in cols {
        try self.names.Extend(col.name.AsBytes())
        try self.cols.Push(StoredColumn(layout: col.Named(""), end: self.names.Len()))
    }
}

ResultSchema.Copy(&self, a: &Arena): OutOfMemory![]Column from a {
    names := try a.BytesUninit(self.names.Len())
    names.CopyFrom(self.names.Items())
    var cols := try List[Column].WithCapacity(a, self.cols.Len())
    var start := 0
    for c in self.cols.Items() {
        name := str.From(names[start..c.end]).Must()
        try cols.Push(c.layout.Named(name))
        start = c.end
    }
    return cols.Done()[..]
}

/// Exclusive loan of the connection and a borrow of the query arena.
/// Read through none or call Finish for reuse. Always call Close.
export linear view struct RowStream {
    conn: mut Conn
    storage: &Arena
    packets: PacketWindow
    schema: ResultSchema
    max_token: int
    in_set: bool
    rows_affected: i64
    first_error: ?ServerError
    saw_error: bool
    saw_attention: bool
    final_done: bool
    complete: bool
    failed: bool
}

Conn.StartStream(
    mut self,
    a: &Arena,
    sc: &Arena,
    io: Io,
    kind: u8,
    payload: []u8,
    max_token_bytes: int,
): Error!RowStream from self, a {
    if self.closed || self.broken {
        fail Closed
    }
    if max_token_bytes <= 0 {
        fail Protocol(detail: "stream token budget must be positive")
    }
    size := self.limits.max_packet_bytes
    buf := try a.BytesUninit(if size > 2048 { 2048 } else { size })
    packets := PacketWindow(
        buf, max_packet: size, token: List[u8].New(a), remaining: self.limits.max_message_bytes, ..zero
    )
    try self.SendRequest(sc, io, kind, payload)
    self.broken = true
    return RowStream(
        conn: self,
        storage: a,
        packets,
        schema: ResultSchema(cols: List[StoredColumn].New(a), names: List[u8].New(a)),
        max_token: max_token_bytes,
        ..zero
    )
}

/// Start a SQL batch or parameterized query. The positive byte budget
/// bounds each wire token including the descriptor for one result set.
/// The connection's existing packet, message and column limits still apply.
/// The query arena holds a packet window, reusable token bytes and descriptors.
export Conn.Stream(
    mut self,
    a: &Arena,
    io: Io,
    sql: str,
    params: []Param,
    max_token_bytes: int,
): Error!RowStream from self, a {
    var sc := try a.Sub()
    defer sc.Free()
    if params.Len() == 0 {
        batch := try EncodeSqlBatch(&sc, self.tx_desc, sql, self.limits)
        return try self.StartStream(a, &sc, io, PktSqlBatch, batch, max_token_bytes)
    }
    rpc := try EncodeSpExecuteSql(&sc, self.tx_desc, sql, params, self.limits)
    return try self.StartStream(a, &sc, io, PktRpcRequest, rpc, max_token_bytes)
}

/// Call a stored procedure under the same bounds as Stream. Read to
/// completion for every output parameter and the return status.
export Conn.StreamProc(
    mut self,
    a: &Arena,
    io: Io,
    proc_name: str,
    params: []NamedParam,
    max_token_bytes: int,
): Error!RowStream from self, a {
    var sc := try a.Sub()
    defer sc.Free()
    rpc := try EncodeCallProc(&sc, self.tx_desc, proc_name, params, self.limits)
    return try self.StartStream(a, &sc, io, PktRpcRequest, rpc, max_token_bytes)
}

/// Stream a query under the current transaction descriptor. Close the
/// stream before committing or rolling back.
export Tx.Stream(
    mut self,
    a: &Arena,
    io: Io,
    sql: str,
    params: []Param,
    max_token_bytes: int,
): Error!RowStream from self, a {
    if !self.active {
        fail BadTxState
    }
    return try self.conn.Stream(a, io, sql, params, max_token_bytes)
}

RowStream.Step(mut self, a: &Arena, io: Io): Error!?ResultItem from a {
    try io.Sleep(time.Nanos(0))
    if !try self.packets.More(&self.conn.net, io) {
        if !self.final_done {
            fail Protocol(detail: "TDS response missing final DONE/DONEPROC token")
        }
        if self.saw_error && self.first_error.IsNone() && !self.saw_attention {
            fail Protocol(detail: "SQL Server reported failure without an error token")
        }
        self.complete = true
        self.conn.last_used_at = time.Now(io)
        self.conn.broken = false
        if err := self.first_error {
            fail err
        }
        if self.saw_attention {
            fail CanceledByAttn
        }
        return none
    }
    if self.final_done {
        fail Protocol(detail: "tokens after final TDS result")
    }
    self.packets.token.Clear()
    var r := TokReader(
        data: b"",
        pos: 0,
        feed: some(TokenFeed(
            packets: mut self.packets,
            conn: &self.conn.net,
            io,
            room: self.max_token,
        )),
    )
    token := try r.ReadU8()
    lim := self.conn.limits
    match token {
        TokColMetadata {
            if self.in_set {
                fail Protocol(detail: "missing DONE between result sets")
            }
            cols := try ReadColumns(mut r, a, lim) else return none
            try self.schema.Set(cols)
            self.in_set = true
            return some(ResultItem.Begin(cols))
        }
        TokRow | TokNbcRow {
            if !self.in_set {
                fail Protocol(detail: "TDS row without column metadata")
            }
            cols := try self.schema.Copy(a)
            row := try ReadRow(mut r, a, cols, token == TokNbcRow, lim)
            return some(ResultItem.Data(row))
        }
        TokDone | TokDoneProc | TokDoneInProc {
            (status, rows) := try ReadDone(mut r, mut self.rows_affected)
            self.saw_error = self.saw_error || (status & (DoneError | DoneSrvError)) != 0
            self.saw_attention = self.saw_attention || (status & DoneAttn) != 0
            self.final_done = token != TokDoneInProc && (status & DoneMore) == 0
            if self.in_set {
                self.in_set = false
                return some(ResultItem.End(rows_affected: rows))
            }
            if (status & DoneCount) != 0 {
                return some(ResultItem.Count(rows_affected: rows))
            }
        }
        TokReturnValue {
            return some(ResultItem.Output(param: try ReadOutput(mut r, a, lim)))
        }
        TokReturnStatus {
            return some(ResultItem.Status(code: Trunc[i32](try r.ReadU32LE())))
        }
        TokInfo {
            return some(ResultItem.Info(info: try ReadNotice(mut r, a)))
        }
        TokError {
            err := try ReadFailure(mut r, a)
            if self.first_error.IsNone() {
                self.first_error = some(err)
            }
        }
        TokEnvChange {
            var tmp := try a.Sub()
            defer tmp.Free()
            var st := SessionState(
                packet_size: self.conn.packet_size,
                tx_desc: self.conn.tx_desc,
                collation: self.conn.collation,
                new_database: "",
                routed_host: "",
                ..zero
            )
            try DecodeEnvChange(mut r, &tmp, mut st)
            self.conn.ApplySession(&st)
        }
        _ { try SkipAuxiliary(mut r, token) }
    }
    return none
}

/// Read one event or return none after the final result. Call with a fresh
/// or reset row arena to bound retained storage. The event borrows a.
/// Copy a row to keep it across arena resets. An error ends iteration.
export RowStream.Next(mut self, a: &Arena, io: Io): Error!?ResultItem from a {
    if self.failed {
        fail Closed
    }
    onerr { self.failed = true }
    for !self.complete {
        item := self.Step(a, io) else e {
            match e {
                Canceled {
                    if !self.packets.partial {
                        if self.conn.SendAttentionAndDrain(a, io, self.max_token) {
                            self.conn.broken = false
                            fail CanceledByAttn
                        }
                    }
                }
                _ {}
            }
            fail e
        }
        if item.IsSome() {
            return item
        }
    }
    return none
}

/// Sum of counted statements consumed so far. Read after none or Finish
/// for the final count. O(1) with no allocation.
export RowStream.RowsAffected(&self): i64 {
    return self.rows_affected
}

/// Read and discard the remaining events, reporting late errors. Takes
/// time linear in unread data and resets scratch storage after each event.
export RowStream.Finish(mut self, io: Io): Error!void {
    if self.failed {
        fail Closed
    }
    if self.complete {
        return
    }
    var sc := try self.storage.Sub()
    defer sc.Free()
    for !self.complete {
        _ = try self.Next(&sc, io)
        sc.Reset()
    }
}

/// Release the connection loan without I/O. An unfinished response leaves
/// the connection broken, so pool release will drop it. O(1).
export RowStream.Close(self) {
    RowStream(..) := self
}

// Values holding slices need a new backing store. Keep the other cases
// explicit so a new value kind must choose its own retention policy.
CopyField(a: &Arena, value: Value): OutOfMemory!Value from a {
    return match value {
        .Null { Value.Null }
        .Bool(v) { Value.Bool(v) }
        .U8(v) { Value.U8(v) }
        .I16(v) { Value.I16(v) }
        .I32(v) { Value.I32(v) }
        .I64(v) { Value.I64(v) }
        .F32(v) { Value.F32(v) }
        .F64(v) { Value.F64(v) }
        .Uuid(v) { Value.Uuid(v) }
        .Date(v) { Value.Date(v) }
        .Time(v) { Value.Time(v) }
        .DateTime2(v) { Value.DateTime2(v) }
        .DateTimeOffset(v) { Value.DateTimeOffset(v) }
        .Decimal(v) { Value.Decimal(v: try a.Dup(v)) }
        .Str(v) { Value.Str(v: try a.Dup(v)) }
        .Bytes(v) {
            b := try a.BytesUninit(v.Len())
            b.CopyFrom(v)
            Value.Bytes(v: b[..])
        }
    }
}

/// Copy the column descriptions and all fields into a. Work and storage
/// are linear in the number of columns and the bytes of names and fields.
export Row.Copy(&self, a: &Arena): OutOfMemory!Row from a {
    var cols := try List[Column].WithCapacity(a, self.cols.Len())
    var vals := try List[Value].WithCapacity(a, self.values.Len())
    for col in self.cols {
        try cols.Push(col.Named(try a.Dup(col.name)))
    }
    for val in self.values {
        try vals.Push(try CopyField(a, val))
    }
    return Row(cols: cols.Done()[..], values: vals.Done()[..])
}
