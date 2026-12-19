// Why: Conn owns the live PostgreSQL v3.0 session state and drives query
// execution, LRU prepared statement reuse, explicit prepared statements,
// LISTEN/NOTIFY, out-of-band CancelRequest, and clean session teardown.
//
// What: PreparedStmt, Conn struct definition, Ping, ExecSimple, Exec, Query,
// QueryOne, QueryOpt, Prepare, ExecPrepared, QueryPrepared, Deallocate,
// Listen, Unlisten, WaitNotification, DrainNotifications, Cancel, Close,
// Abandon, and diagnostic accessors.
//
// How: all persistent buffers live on the caller's &Heap; every query result
// allocates solely in the caller's &Arena. Connection dialing and startup
// authentication live in handshake.mk.

import std.binary
import std.time

// OwnedNotification stores an async NotificationResponse on the connection Heap.
linear struct OwnedNotification {
    pid: i32
    channel: HeapText
    payload: HeapText
}

OwnedNotification.Free(self, a: &Alloc) {
    OwnedNotification(channel, payload, ..) := self
    channel.Free(a)
    payload.Free(a)
}

// OwnedServerParam stores a backend ParameterStatus (key, value) pair on Heap.
linear struct OwnedServerParam {
    key: HeapText
    value: HeapText
}

OwnedServerParam.Free(self, a: &Alloc) {
    OwnedServerParam(key, value) := self
    key.Free(a)
    value.Free(a)
}

// StmtNameBuf stores an inline server-side prepared statement name (`_mk_N`).
struct StmtNameBuf {
    buf: [32]u8
    len: u8
}

StmtNameBuf.From(s: str): StmtNameBuf {
    b := s.AsBytes()
    n := if b.Len() <= 32 { b.Len() } else { 32 }
    var buf: [32]u8 = [0; 32]
    (mut buf[0..n]).CopyFrom(b[0..n])
    return StmtNameBuf(buf, len: Trunc[u8](n))
}

StmtNameBuf.Str(&self): str from self {
    return str.From(self.buf[0..int(self.len)]) else { "" }
}

// PipeOp tracks one queued Extended Query command inside Conn.Pipeline.
struct PipeOp {
    want_rows: bool
    did_parse: bool
    did_describe: bool
    used_cached_formats: bool
    stmt_name: StmtNameBuf
    pending_closes: int
}

/// An explicitly prepared server-side statement returned by Conn.Prepare.
export plain view struct PreparedStmt {
    /// Server-side statement name (`_mkp_N`).
    export name: str
    cols: []ColDesc
    result_formats: []i16
}

/// Returns the result column metadata described by the server for this statement.
export PreparedStmt.Cols(&self): []ColDesc from self {
    return self.cols
}

/// A live PostgreSQL v3.0 client connection. Linear: end with Close or Abandon.
export linear view struct Conn {
    heap: &Heap
    transport: PgTransport
    wire: Wire
    stmt_cache: StmtCache
    host: HeapText
    port: u16
    notifs: HeapList[OwnedNotification]
    server_params: HeapList[OwnedServerParam]
    pipe_ops: HeapList[PipeOp]
    pipe_evicted: HeapList[CachedStmt]
    backend_pid: i32
    secret_key: i32
    tx_status: u8
    tainted: bool
    limits: Limits
    connect_timeout: time.Duration
    next_explicit_stmt: u64
}

FreeNotifList(list: HeapList[OwnedNotification], a: &Alloc) {
    var l := list
    for l.Len() > 0 {
        if n := l.Pop() {
            n.Free(a)
        }
    }
    l.FreeEmpty(a)
}

FreeParamList(list: HeapList[OwnedServerParam], a: &Alloc) {
    var l := list
    for l.Len() > 0 {
        if p := l.Pop() {
            p.Free(a)
        }
    }
    l.FreeEmpty(a)
}

ClearCachedStmtList(list: mut HeapList[CachedStmt], a: &Alloc) {
    for list.Len() > 0 {
        if st := list.Pop() {
            st.Free(a)
        }
    }
}

FreeCachedStmtList(list: HeapList[CachedStmt], a: &Alloc) {
    var l := list
    ClearCachedStmtList(mut l, a)
    l.FreeEmpty(a)
}

// StoreServerParam records or updates one backend ParameterStatus key/value pair.
StoreServerParam(
    list: mut HeapList[OwnedServerParam],
    a: &Alloc,
    k: str,
    v: str,
): OutOfMemory!void {
    items := list.ItemsMut()
    for i in 0..items.Len() {
        if items[i].key.Str() == k {
            try items[i].value.Set(a, v)
            return
        }
    }
    var kt := HeapText.New(a)
    onerr kt.Free(a)
    try kt.Push(a, k)
    var vt := HeapText.New(a)
    onerr vt.Free(a)
    try vt.Push(a, v)
    item := OwnedServerParam(key: kt, value: vt)
    list.Push(a, item) else {
        item.Free(a)
        fail OutOfMemory
    }
}

// StoreNotification appends an async NotificationResponse, respecting max_notifications.
StoreNotification(
    list: mut HeapList[OwnedNotification],
    a: &Alloc,
    max_n: int,
    pid: i32,
    channel: str,
    payload: str,
): OutOfMemory!void {
    if max_n > 0 && list.Len() >= max_n {
        dropped := list.Remove(0)
        dropped.Free(a)
    }
    var ch := HeapText.New(a)
    onerr ch.Free(a)
    try ch.Push(a, channel)
    var pl := HeapText.New(a)
    onerr pl.Free(a)
    try pl.Push(a, payload)
    item := OwnedNotification(pid, channel: ch, payload: pl)
    list.Push(a, item) else {
        item.Free(a)
        fail OutOfMemory
    }
}

/// Reports whether this connection is running over TLS.
export Conn.IsTls(&self): bool {
    return self.transport.IsTls()
}

/// Returns the server backend process ID from BackendKeyData.
export Conn.BackendPid(&self): i32 {
    return self.backend_pid
}

/// Returns the last ReadyForQuery transaction status byte ('I', 'T', or 'E').
export Conn.TxStatus(&self): u8 {
    return self.tx_status
}

/// Reports whether the connection is tainted by an interrupted or desynchronized exchange.
export Conn.IsTainted(&self): bool {
    return self.tainted
}

/// Looks up a backend ParameterStatus value (e.g., "server_version", "TimeZone").
export Conn.ServerParam(&self, name: str): ?str from self {
    items := self.server_params.Items()
    for i in 0..items.Len() {
        if items[i].key.Str() == name {
            return some(items[i].value.Str())
        }
    }
    return none
}

/// Returns LRU prepared statement cache counters for diagnostics and testing.
export Conn.StmtCacheStats(&self): (entries: int, hits: u64, misses: u64, evictions: u64) {
    return (
        entries: self.stmt_cache.Len(),
        hits: self.stmt_cache.hits,
        misses: self.stmt_cache.misses,
        evictions: self.stmt_cache.evictions,
    )
}

/// Clears the client-side statement cache, queuing server-side Close messages.
export Conn.ClearStmtCache(mut self) {
    self.stmt_cache.Clear(self.heap.Alloc(), true)
}

// NextMsg reads the next synchronous backend message, handling async 'N', 'S', 'A' frames.
Conn.NextMsg(mut self, io: Io): Error!(tag: u8, body: []u8) from self {
    alloc := self.heap.Alloc()
    for {
        (tag, body) := self.wire.ReadMsg(alloc, io, &self.transport) else e {
            self.tainted = true
            fail e
        }
        if tag == b'N' {
            continue
        }
        if tag == b'S' {
            var pos := 0
            k := ReadCStr(body, mut pos) else e {
                self.tainted = true
                fail e
            }
            v := ReadCStr(body, mut pos) else e {
                self.tainted = true
                fail e
            }
            StoreServerParam(mut self.server_params, alloc, k, v) else e {
                self.tainted = true
                fail e
            }
            continue
        }
        if tag == b'A' {
            if body.Len() < 4 {
                self.tainted = true
                fail Protocol(detail: "truncated NotificationResponse")
            }
            npid := GetBeI32(body, 0)
            var pos := 4
            ch := ReadCStr(body, mut pos) else e {
                self.tainted = true
                fail e
            }
            pl := ReadCStr(body, mut pos) else e {
                self.tainted = true
                fail e
            }
            StoreNotification(
                mut self.notifs,
                alloc,
                self.limits.max_notifications,
                npid,
                ch,
                pl,
            ) else e {
                self.tainted = true
                fail e
            }
            continue
        }
        return (tag, body)
    }
}

// FlushTx flushes self.wire.tx_buf, marking the connection tainted on write failure.
Conn.FlushTx(mut self, io: Io): Error!void {
    self.wire.Flush(io, &self.transport) else e {
        self.tainted = true
        fail e
    }
}

// DrainUntilReady consumes backend messages until ReadyForQuery ('Z').
Conn.DrainUntilReady(mut self, io: Io): Error!void {
    self.tainted = true
    for {
        (tag, body) := try self.NextMsg(io)
        if tag == b'Z' {
            if body.Len() != 1 {
                fail Protocol(detail: "invalid ReadyForQuery length")
            }
            status := body[0]
            self.tx_status = status
            self.tainted = false
            return
        }
    }
}

// ParseRowDesc decodes a RowDescription ('T') body into a slice of ColDesc in a.
ParseRowDesc(a: &Arena, body: []u8, max_cols: int): Error![]ColDesc from a {
    if body.Len() < 2 {
        fail Protocol(detail: "truncated RowDescription")
    }
    ncols := int(GetBeI16(body, 0))
    if ncols < 0 || ncols > max_cols {
        fail Protocol(detail: "RowDescription column count exceeds max_columns")
    }
    var cols := List[ColDesc].New(a)
    var pos := 2
    for _ in 0..ncols {
        name := try ReadCStr(body, mut pos)
        if pos + 18 > body.Len() {
            fail Protocol(detail: "truncated RowDescription field")
        }
        table_oid := GetBe32(body, pos)
        attr_num := GetBeI16(body, pos + 4)
        type_oid := GetBe32(body, pos + 6)
        type_size := GetBeI16(body, pos + 10)
        type_mod := GetBeI32(body, pos + 12)
        format := GetBeI16(body, pos + 16)
        pos += 18
        try cols.Push(ColDesc(
            name: try a.Dup(name),
            table_oid,
            attr_num,
            type_oid,
            type_size,
            type_mod,
            format,
        ))
    }
    return cols.Done()[..]
}

// ReadField and SkipDataRow follow the same framing as AppendDataRow.
// Rows beyond the first still have to be well formed.
ReadField(cur: mut binary.Cursor): Error!?[]u8 from cur.data {
    size := cur.I32() else fail Protocol(detail: "truncated DataRow cell length")
    if size == -1 {
        return none
    }
    field := cur.Take(int(size)) else fail Protocol(detail: "invalid DataRow cell length")
    return some(field)
}

CheckCount(body: []u8, n: int, max_cols: int): Error!void {
    count := binary.Big.I16(body, 0) else fail Protocol(detail: "truncated DataRow")
    if n > max_cols || n < 0 || int(count) != n {
        fail Protocol(detail: "DataRow column count mismatch")
    }
}

SkipDataRow(body: []u8, n: int, max_cols: int): Error!void {
    try CheckCount(body, n, max_cols)
    var cur := binary.Cursor.New(body[2..], binary.Big)
    for _ in 0..n {
        _ = try ReadField(mut cur)
    }
    if cur.Remaining() != 0 {
        fail Protocol(detail: "trailing DataRow bytes")
    }
}

// AppendDataRow copies body once into a and appends ncols ?[]u8 cell views to cells.
AppendDataRow(
    a: &Arena into cells,
    body: []u8,
    expected_cols: int,
    max_cols: int,
    cells: mut List[?[]u8],
): Error!void {
    try CheckCount(body, expected_cols, max_cols)
    copy := try a.BytesUninit(body.Len())
    copy.CopyFrom(body)
    var cur := binary.Cursor.New(copy[2..], binary.Big)
    for _ in 0..expected_cols {
        try cells.Push(try ReadField(mut cur))
    }
    if cur.Remaining() != 0 {
        fail Protocol(detail: "trailing DataRow bytes")
    }
}

/// Checks connection health with a minimal protocol Sync round-trip.
export Conn.Ping(mut self, io: Io): Error!void {
    if self.tainted {
        fail Closed
    }
    alloc := self.heap.Alloc()
    self.wire.ClearTx()
    onerr self.wire.ClearTx()
    try self.wire.WriteSync(alloc)
    self.tainted = true
    try self.FlushTx(io)
    var saved_err: ?Error = none
    for {
        (tag, body) := try self.NextMsg(io)
        if tag == b'E' {
            if saved_err.IsNone() {
                saved_err = some(ParseServerError(body))
            }
        } else if tag == b'Z' {
            if body.Len() != 1 {
                fail Protocol(detail: "invalid ReadyForQuery length")
            }
            status := body[0]
            self.tx_status = status
            self.tainted = false
            if e := saved_err {
                fail e
            }
            return
        }
    }
}

/// Executes a Simple Query ('Q') and returns its final CommandComplete ExecTag.
/// Suitable for DDL, multi-statement scripts, and parameter-free commands.
export Conn.ExecSimple(mut self, a: &Arena, io: Io, sql: str): Error!ExecTag from a {
    if self.tainted {
        fail Closed
    }
    alloc := self.heap.Alloc()
    self.wire.ClearTx()
    onerr self.wire.ClearTx()
    try self.wire.WriteQuery(alloc, sql)
    self.tainted = true
    try self.FlushTx(io)
    var tag := ExecTag(tag: "", rows_affected: 0)
    var saved_err: ?Error = none
    for {
        (tag: mtag, body) := try self.NextMsg(io)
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
            self.tx_status = status
            self.tainted = false
            if e := saved_err {
                fail e
            }
            return tag
        }
    }
}

// StartExtended sends one execution and consumes the description up to
// BindComplete. The caller must keep reading through ReadyForQuery.
Conn.StartExtended(
    mut self,
    a: &Arena,
    io: Io,
    sql: str,
    params: []Param,
    want_rows: bool,
): Error![]ColDesc from a {
    if self.tainted {
        fail Closed
    }
    alloc := self.heap.Alloc()
    var scratch := try a.Sub()
    defer scratch.Free()

    param_oids := try scratch.Slice[u32](params.Len())
    for i, p in params {
        param_oids[i] = ParamOid(&p)
    }

    self.wire.ClearTx()
    onerr self.wire.ClearTx()
    n_closes := try self.stmt_cache.WritePendingCloses(alloc, mut self.wire)

    var cache_idx := -1
    var is_hit := false
    var parse_sent := false
    var stmt_name: str = ""
    if idx := self.stmt_cache.Lookup(sql, param_oids[..]) {
        cache_idx = idx
        is_hit = true
    }

    var cols_list := List[ColDesc].New(a)
    if is_hit {
        entry := &self.stmt_cache.entries.Items()[cache_idx]
        stmt_name = try scratch.Dup(entry.name.Str())
        if want_rows {
            ecols := entry.cols.Items()
            efmts := entry.result_formats.Items()
            for i in 0..ecols.Len() {
                fmt_code := if i < efmts.Len() { efmts[i] } else { 0 }
                try cols_list.Push(try ecols[i].ToArena(a, fmt_code))
            }
        }
        try self.wire.WriteBind(alloc, "", stmt_name, params, entry.result_formats.Items())
        try self.wire.WriteExecute(alloc, "", 0)
        try self.wire.WriteSync(alloc)
    } else {
        if self.limits.max_prepared > 0 {
            if victim := self.stmt_cache.PeekLruVictimName() {
                try self.wire.WriteClose(alloc, b'S', victim)
            }
            stmt_name = try self.stmt_cache.PeekNextName(&scratch)
        }
        parse_sent = true
        try self.wire.WriteParse(alloc, stmt_name, sql, param_oids[..])
        try self.wire.WriteDescribe(alloc, b'S', stmt_name)
        var text_fmt: [1]i16 = [0]
        try self.wire.WriteBind(alloc, "", stmt_name, params, &text_fmt)
        try self.wire.WriteExecute(alloc, "", 0)
        try self.wire.WriteSync(alloc)
    }

    self.tainted = true
    try self.FlushTx(io)
    self.stmt_cache.DropPendingCloses(alloc, n_closes)
    if !is_hit && self.limits.max_prepared > 0 {
        _ = try self.stmt_cache.CommitInsert(alloc, sql, param_oids[..], false)
    }

    var cols := cols_list.Done()[..]
    var parse_ok := !parse_sent
    max_cols := self.limits.max_columns
    for {
        (tag, body) := try self.NextMsg(io)
        if tag == b'1' {
            parse_ok = true
        } else if tag == b'2' {
            if !parse_ok || body.Len() != 0 {
                fail Protocol(detail: "invalid BindComplete")
            }
            return cols
        } else if tag == b'3' || tag == b't' {
            continue
        } else if tag == b'n' || tag == b'T' {
            if tag == b'T' {
                cols = try ParseRowDesc(a, body, max_cols)
            }
            if stmt_name.Len() > 0 && !is_hit {
                try self.stmt_cache.SetColsByName(alloc, stmt_name, cols)
            }
        } else if tag == b'E' {
            err := ParseServerError(body)
            if !parse_ok && stmt_name.Len() > 0 {
                self.stmt_cache.RemoveByName(alloc, stmt_name)
            }
            try self.DrainUntilReady(io)
            fail err
        } else {
            fail Protocol(detail: "expected BindComplete")
        }
    }
}

enum Retain {
    Tag
    First
    All
}

// QueryOne and QueryOpt need only one copy, even if the server sends
// millions of rows. Keep reading to observe errors and recover the session.
Conn.RunExtended(
    mut self,
    a: &Arena,
    io: Io,
    sql: str,
    params: []Param,
    retain: Retain,
): Error!Rows from a {
    cols := try self.StartExtended(a, io, sql, params, retain != Retain.Tag)
    var cells := List[?[]u8].New(a)
    var num_rows := 0
    max_cols := self.limits.max_columns
    for {
        (body, tag) := try self.ResultPart(io)
        if row := body {
            if retain == Retain.Tag {
                continue
            }
            if retain == Retain.First && num_rows > 0 {
                try SkipDataRow(row, cols.Len(), max_cols)
                num_rows = 2
            } else {
                try AppendDataRow(a, row, cols.Len(), max_cols, mut cells)
                num_rows += 1
            }
        } else {
            completion := ParseExecTag(try a.Dup(tag))
            try self.EndResult(io)
            if retain == Retain.First && num_rows == 2 {
                fail TooManyRows
            }
            return Rows(cols, cells: cells.Done()[..], num_rows, tag: completion)
        }
    }
}

/// Executes a parameterized SQL command via Extended Query Protocol + LRU cache.
export Conn.Exec(mut self, a: &Arena, io: Io, sql: str, params: []Param): Error!ExecTag from a {
    rows := try self.RunExtended(a, io, sql, params, Retain.Tag)
    return rows.tag
}

/// Executes a parameterized SQL query via Extended Query Protocol + LRU cache.
export Conn.Query(mut self, a: &Arena, io: Io, sql: str, params: []Param): Error!Rows from a {
    return try self.RunExtended(a, io, sql, params, Retain.All)
}

/// Executes a parameterized SQL query expecting exactly one row.
/// Reads through ReadyForQuery, retaining descriptors and at most one row
/// in a. NoRows for zero rows or TooManyRows for more than one. A late
/// server error takes precedence. Work is linear in the complete result.
export Conn.QueryOne(mut self, a: &Arena, io: Io, sql: str, params: []Param): Error!Row from a {
    row := try self.QueryOpt(a, io, sql, params) else fail NoRows
    return row
}

/// Executes a parameterized SQL query expecting zero or one row.
/// Checks every row but retains at most one. A synchronized server error
/// takes precedence over TooManyRows. The returned data borrows a.
export Conn.QueryOpt(mut self, a: &Arena, io: Io, sql: str, params: []Param): Error!?Row from a {
    rows := try self.RunExtended(a, io, sql, params, Retain.First)
    if rows.num_rows == 0 {
        return none
    }
    return some(Row(cols: rows.cols, cells: rows.cells))
}

/// Explicitly prepares a named statement on the server and describes its result columns.
export Conn.Prepare(
    mut self,
    a: &Arena,
    io: Io,
    sql: str,
    param_oids: []u32,
): Error!PreparedStmt from a {
    if self.tainted {
        fail Closed
    }
    alloc := self.heap.Alloc()
    id := self.next_explicit_stmt
    self.next_explicit_stmt += 1
    name := try a.Fmt("_mkp_{id}", (id))

    self.wire.ClearTx()
    onerr self.wire.ClearTx()
    try self.wire.WriteParse(alloc, name, sql, param_oids)
    try self.wire.WriteDescribe(alloc, b'S', name)
    try self.wire.WriteSync(alloc)
    self.tainted = true
    try self.FlushTx(io)

    var cols := List[ColDesc].New(a).Done()[..]
    var saved_err: ?Error = none
    max_cols := self.limits.max_columns
    for {
        (tag: mtag, body) := try self.NextMsg(io)
        if mtag == b'T' {
            cols = try ParseRowDesc(a, body, max_cols)
        } else if mtag == b'E' {
            if saved_err.IsNone() {
                saved_err = some(ParseServerError(body))
            }
        } else if mtag == b'Z' {
            if body.Len() != 1 {
                fail Protocol(detail: "invalid ReadyForQuery length")
            }
            status := body[0]
            self.tx_status = status
            self.tainted = false
            if e := saved_err {
                fail e
            }
            fmts := try a.Slice[i16](cols.Len())
            var final_cols := List[ColDesc].New(a)
            for i, c in cols {
                f := PreferBinaryResult(c.type_oid)
                fmts[i] = f
                var cc := c
                cc.format = f
                try final_cols.Push(cc)
            }
            return PreparedStmt(name, cols: final_cols.Done()[..], result_formats: fmts[..])
        }
    }
}

/// Executes an explicitly prepared statement and returns its ExecTag.
export Conn.ExecPrepared(
    mut self,
    a: &Arena,
    io: Io,
    stmt: &PreparedStmt,
    params: []Param,
): Error!ExecTag from a {
    rows := try self.RunPrepared(a, io, stmt, params, false)
    return rows.tag
}

/// Queries an explicitly prepared statement using binary result formats for known types.
export Conn.QueryPrepared(
    mut self,
    a: &Arena,
    io: Io,
    stmt: &PreparedStmt,
    params: []Param,
): Error!Rows from a {
    return try self.RunPrepared(a, io, stmt, params, true)
}

Conn.RunPrepared(
    mut self,
    a: &Arena,
    io: Io,
    stmt: &PreparedStmt,
    params: []Param,
    want_rows: bool,
): Error!Rows from a {
    if self.tainted {
        fail Closed
    }
    alloc := self.heap.Alloc()
    var cols := List[ColDesc].New(a)
    if want_rows {
        for c in stmt.cols {
            try cols.Push(ColDesc(
                name: try a.Dup(c.name),
                table_oid: c.table_oid,
                attr_num: c.attr_num,
                type_oid: c.type_oid,
                type_size: c.type_size,
                type_mod: c.type_mod,
                format: c.format,
            ))
        }
    }
    col_slice := cols.Done()[..]

    self.wire.ClearTx()
    onerr self.wire.ClearTx()
    try self.wire.WriteBind(alloc, "", stmt.name, params, stmt.result_formats)
    try self.wire.WriteExecute(alloc, "", 0)
    try self.wire.WriteSync(alloc)
    self.tainted = true
    try self.FlushTx(io)

    var cells := List[?[]u8].New(a)
    var num_rows := 0
    var tag := ExecTag(tag: "", rows_affected: 0)
    var saved_err: ?Error = none
    max_cols := self.limits.max_columns

    for {
        (tag: mtag, body) := try self.NextMsg(io)
        if mtag == b'D' {
            if want_rows {
                try AppendDataRow(a, body, col_slice.Len(), max_cols, mut cells)
                num_rows += 1
            }
        } else if mtag == b'C' {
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
            self.tx_status = status
            self.tainted = false
            if e := saved_err {
                fail e
            }
            return Rows(cols: col_slice, cells: cells.Done()[..], num_rows, tag)
        }
    }
}

/// Deallocates an explicitly prepared statement on the server.
export Conn.Deallocate(mut self, io: Io, stmt: &PreparedStmt): Error!void {
    if self.tainted {
        fail Closed
    }
    alloc := self.heap.Alloc()
    self.wire.ClearTx()
    onerr self.wire.ClearTx()
    try self.wire.WriteClose(alloc, b'S', stmt.name)
    try self.wire.WriteSync(alloc)
    self.tainted = true
    try self.FlushTx(io)
    var saved_err: ?Error = none
    for {
        (tag: mtag, body) := try self.NextMsg(io)
        if mtag == b'E' {
            if saved_err.IsNone() {
                saved_err = some(ParseServerError(body))
            }
        } else if mtag == b'Z' {
            if body.Len() != 1 {
                fail Protocol(detail: "invalid ReadyForQuery length")
            }
            status := body[0]
            self.tx_status = status
            self.tainted = false
            if e := saved_err {
                fail e
            }
            return
        }
    }
}

// QuoteIdent wraps ident in double quotes, doubling embedded quotes for SQL safety.
QuoteIdent(a: &Arena, ident: str): Error!str from a {
    if ident.Len() == 0 {
        fail Protocol(detail: "empty SQL identifier")
    }
    var out := Text.New(a)
    try out.Push("\"")
    for ch in ident.Scalars() {
        if ch == '\0' {
            fail Protocol(detail: "NUL byte in SQL identifier")
        }
        if ch == '"' {
            try out.Push("\"\"")
        } else {
            try out.PushChar(ch)
        }
    }
    try out.Push("\"")
    return out.Done()
}

/// Subscribes this connection to asynchronous NOTIFY events on channel.
export Conn.Listen(mut self, a: &Arena, io: Io, channel: str): Error!void {
    var scratch := try a.Sub()
    defer scratch.Free()
    q := try QuoteIdent(&scratch, channel)
    sql := try scratch.Fmt("LISTEN {q}", (q))
    _ = try self.ExecSimple(&scratch, io, sql)
}

/// Unsubscribes from channel (pass "*" for UNLISTEN *).
export Conn.Unlisten(mut self, a: &Arena, io: Io, channel: str): Error!void {
    var scratch := try a.Sub()
    defer scratch.Free()
    sql := if channel == "*" {
        "UNLISTEN *"
    } else {
        q := try QuoteIdent(&scratch, channel)
        try scratch.Fmt("UNLISTEN {q}", (q))
    }
    _ = try self.ExecSimple(&scratch, io, sql)
}

/// Returns the next buffered notification, or waits on the socket until one arrives.
export Conn.WaitNotification(mut self, a: &Arena, io: Io): Error!Notification from a {
    if self.tainted {
        fail Closed
    }
    alloc := self.heap.Alloc()
    if self.notifs.Len() > 0 {
        n := self.notifs.Remove(0)
        defer n.Free(alloc)
        return Notification(
            pid: n.pid,
            channel: try a.Dup(n.channel.Str()),
            payload: try a.Dup(n.payload.Str()),
        )
    }
    for {
        (tag, body) := self.wire.ReadMsg(alloc, io, &self.transport) else e {
            self.tainted = true
            fail e
        }
        if tag == b'A' {
            if body.Len() < 4 {
                self.tainted = true
                fail Protocol(detail: "truncated NotificationResponse")
            }
            npid := GetBeI32(body, 0)
            var pos := 4
            ch := ReadCStr(body, mut pos) else e {
                self.tainted = true
                fail e
            }
            pl := ReadCStr(body, mut pos) else e {
                self.tainted = true
                fail e
            }
            ch_dup := a.Dup(ch) else e {
                self.tainted = true
                fail e
            }
            pl_dup := a.Dup(pl) else e {
                self.tainted = true
                fail e
            }
            return Notification(pid: npid, channel: ch_dup, payload: pl_dup)
        }
        if tag == b'N' {
            continue
        }
        if tag == b'S' {
            var pos := 0
            k := ReadCStr(body, mut pos) else e {
                self.tainted = true
                fail e
            }
            v := ReadCStr(body, mut pos) else e {
                self.tainted = true
                fail e
            }
            StoreServerParam(mut self.server_params, alloc, k, v) else e {
                self.tainted = true
                fail e
            }
            continue
        }
        if tag == b'E' {
            self.tainted = true
            fail ParseServerError(body)
        }
        self.tainted = true
        fail Protocol(detail: "unexpected message while waiting for notification")
    }
}

/// Drains and returns all notifications already buffered during earlier queries.
export Conn.DrainNotifications(mut self, a: &Arena): OutOfMemory![]Notification from a {
    alloc := self.heap.Alloc()
    var out := List[Notification].New(a)
    for self.notifs.Len() > 0 {
        n := self.notifs.Remove(0)
        defer n.Free(alloc)
        try out.Push(Notification(
            pid: n.pid,
            channel: try a.Dup(n.channel.Str()),
            payload: try a.Dup(n.payload.Str()),
        ))
    }
    return out.Done()[..]
}

/// Copyable, Send + Share handle for cancelling a running query on another task.
export struct CancelToken {
    host: [256]u8
    host_len: u16
    port: u16
    backend_pid: i32
    secret_key: i32
    timeout: time.Duration
}

CancelToken.HostStr(&self): str from self {
    return str.From(self.host[0..int(self.host_len)]) else { "" }
}

/// Sends an out-of-band PostgreSQL CancelRequest using this CancelToken over a fresh connection.
export CancelToken.Cancel(&self, h: &Heap, io: Io): Error!void {
    if self.backend_pid == 0 {
        fail Protocol(detail: "backend did not provide BackendKeyData")
    }
    var a := try Arena.New(h)
    defer a.Free()
    c := try DialTarget(&a, io, self.HostStr(), self.port, self.timeout)
    pkt := CancelPacket(self.backend_pid, self.secret_key)
    c.WriteAll(io, &pkt) else e {
        c.Abandon()
        fail e
    }
    c.Close(io) else {
        c.Abandon()
    }
}

/// Returns a copyable, Send + Share CancelToken for cancelling queries from another task.
export Conn.CancelToken(&self): CancelToken {
    hb := self.host.Str().AsBytes()
    n := if hb.Len() <= 255 { hb.Len() } else { 255 }
    var hbuf: [256]u8 = [0; 256]
    (mut hbuf[0..n]).CopyFrom(hb[0..n])
    return CancelToken(
        host: hbuf,
        host_len: Trunc[u16](n),
        port: self.port,
        backend_pid: self.backend_pid,
        secret_key: self.secret_key,
        timeout: self.connect_timeout,
    )
}

/// Sends an out-of-band PostgreSQL CancelRequest for this connection's backend PID
/// and secret key over a fresh TCP/Unix connection.
export Conn.Cancel(&self, io: Io): Error!void {
    tok := self.CancelToken()
    try tok.Cancel(self.heap, io)
}

// RollbackBestEffort sends ROLLBACK with cancellation masked when in an active transaction.
Conn.RollbackBestEffort(mut self, io: Io) {
    if self.tainted || self.tx_status == b'I' {
        return
    }
    q := io.NoCancel()
    alloc := self.heap.Alloc()
    self.wire.ClearTx()
    self.wire.WriteQuery(alloc, "ROLLBACK") else {
        self.tainted = true
        return
    }
    self.tainted = true
    self.FlushTx(q) else return
    self.DrainUntilReady(q) else {}
}

/// Gracefully closes the PostgreSQL session by sending Terminate ('X'), closing
/// the underlying transport, and freeing all heap-owned buffers.
export Conn.Close(self, io: Io) {
    var c := self
    alloc := c.heap.Alloc()
    if !c.tainted {
        q := io.NoCancel()
        c.wire.ClearTx()
        c.wire.WriteTerminate(alloc) else {}
        c.wire.Flush(q, &c.transport) else {}
    }
    Conn(
        heap,
        transport,
        wire,
        stmt_cache,
        host,
        notifs,
        server_params,
        pipe_ops,
        pipe_evicted,
        ..
    ) := c
    _ = heap
    transport.Close(io)
    wire.Free(alloc)
    stmt_cache.Free(alloc)
    host.Free(alloc)
    FreeNotifList(notifs, alloc)
    FreeParamList(server_params, alloc)
    pipe_ops.Free(alloc)
    FreeCachedStmtList(pipe_evicted, alloc)
}

/// Releases the connection and all heap-owned buffers without network I/O.
export Conn.Abandon(self) {
    Conn(
        heap,
        transport,
        wire,
        stmt_cache,
        host,
        notifs,
        server_params,
        pipe_ops,
        pipe_evicted,
        ..
    ) := self
    alloc := heap.Alloc()
    transport.Abandon()
    wire.Free(alloc)
    stmt_cache.Free(alloc)
    host.Free(alloc)
    FreeNotifList(notifs, alloc)
    FreeParamList(server_params, alloc)
    pipe_ops.Free(alloc)
    FreeCachedStmtList(pipe_evicted, alloc)
}
