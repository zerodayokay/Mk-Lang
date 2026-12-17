// Why: high-throughput workloads often issue dozens or thousands of queries
// back-to-back; PostgreSQL Extended Query pipelining batches all Bind/Execute
// frames into one network flush and one Sync round-trip.
//
// What: PipelineResult enum, linear Pipeline (PushExec, PushQuery, Len, Sync,
// Discard), and Conn.Pipeline.
//
// How: Pipeline queues wire frames directly into Conn.wire.tx_buf and tracks
// per-op expectations in Conn.pipe_ops, integrating with Conn.stmt_cache so
// repeated SQL within a single pipeline parses at most once.

/// One item in the result slice returned by Pipeline.Sync.
export enum PipelineResult {
    Exec(tag: ExecTag)
    Query(rows: Rows)
}

/// A linear batch of pipelined PostgreSQL Extended Queries sharing one Sync RTT.
/// End with Sync or Discard.
export linear mut view struct Pipeline {
    conn: mut Conn
}

/// Starts a new Extended Query pipeline on this connection.
export Conn.Pipeline(mut self): Pipeline from self {
    self.wire.ClearTx()
    self.pipe_ops.Clear()
    ClearCachedStmtList(mut self.pipe_evicted, self.heap.Alloc())
    return Pipeline(conn: self)
}

/// Returns the number of queued operations in this pipeline.
export Pipeline.Len(&self): int {
    return self.conn.pipe_ops.Len()
}

/// Queues a parameterized SQL command in the pipeline (returns PipelineResult.Exec).
export Pipeline.PushExec(mut self, a: &Arena, sql: str, params: []Param): Error!void {
    try self.conn.PushPipeOp(a, sql, params, false)
}

/// Queues a parameterized SQL query in the pipeline (returns PipelineResult.Query).
export Pipeline.PushQuery(mut self, a: &Arena, sql: str, params: []Param): Error!void {
    try self.conn.PushPipeOp(a, sql, params, true)
}

Conn.PushPipeOp(mut self, a: &Arena, sql: str, params: []Param, want_rows: bool): Error!void {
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

    var closes := self.stmt_cache.pending_closes.Len()
    try self.stmt_cache.FlushPendingCloses(alloc, mut self.wire)

    var did_parse := false
    var did_describe := false
    var used_cached_formats := false
    var stmt_name_buf := StmtNameBuf.From("")

    if idx := self.stmt_cache.Lookup(sql, param_oids[..]) {
        entry := &self.stmt_cache.entries.Items()[idx]
        stmt_name := try scratch.Dup(entry.name.Str())
        stmt_name_buf = StmtNameBuf.From(stmt_name)
        if entry.described {
            used_cached_formats = true
            try self.wire.WriteBind(alloc, "", stmt_name, params, entry.result_formats.Items())
        } else {
            var text_fmt: [1]i16 = [0]
            try self.wire.WriteBind(alloc, "", stmt_name, params, &text_fmt)
        }
        try self.wire.WriteExecute(alloc, "", 0)
    } else if self.limits.max_prepared > 0 {
        (idx: cache_idx, evicted) := try self.stmt_cache.InsertRetainingEvicted(
            alloc,
            sql,
            param_oids[..],
        )
        match evicted {
            some(ev) {
                if ev.described {
                    self.pipe_evicted.Push(alloc, ev) else {
                        ev.Free(alloc)
                        fail OutOfMemory
                    }
                } else {
                    ev.Free(alloc)
                }
            }
            none {}
        }
        closes += self.stmt_cache.pending_closes.Len()
        try self.stmt_cache.FlushPendingCloses(alloc, mut self.wire)
        stmt_name := try scratch.Dup(self.stmt_cache.entries.Items()[cache_idx].name.Str())
        stmt_name_buf = StmtNameBuf.From(stmt_name)
        did_parse = true
        did_describe = true
        try self.wire.WriteParse(alloc, stmt_name, sql, param_oids[..])
        try self.wire.WriteDescribe(alloc, b'S', stmt_name)
        var text_fmt: [1]i16 = [0]
        try self.wire.WriteBind(alloc, "", stmt_name, params, &text_fmt)
        try self.wire.WriteExecute(alloc, "", 0)
    } else {
        did_parse = true
        did_describe = true
        try self.wire.WriteParse(alloc, "", sql, param_oids[..])
        try self.wire.WriteDescribe(alloc, b'S', "")
        var text_fmt: [1]i16 = [0]
        try self.wire.WriteBind(alloc, "", "", params, &text_fmt)
        try self.wire.WriteExecute(alloc, "", 0)
    }

    try self.pipe_ops.Push(
        alloc,
        PipeOp(
            want_rows,
            did_parse,
            did_describe,
            used_cached_formats,
            stmt_name: stmt_name_buf,
            pending_closes: closes,
        ),
    )
}

/// Flushes all queued pipeline messages plus Sync ('S'), reads every response in
/// order, and consumes Pipeline. On error, drains until ReadyForQuery and leaves
/// Pipeline owned by the caller to Discard.
export Pipeline.Sync(self, a: &Arena, io: Io): Error![]PipelineResult from a {
    res := try self.conn.FinishPipeline(a, io)
    Pipeline(..) := self
    return res
}

/// Discards an unsent (or failed) pipeline without sending anything on the wire.
export Pipeline.Discard(self) {
    alloc := self.conn.heap.Alloc()
    if !self.conn.tainted {
        // Remove any unsent tentative cache entries added by this pipeline.
        for i in 0..self.conn.pipe_ops.Len() {
            op := self.conn.pipe_ops.Items()[i]
            if op.did_parse && op.stmt_name.len > 0 {
                nm := op.stmt_name.Str()
                if idx := self.conn.stmt_cache.FindByName(nm) {
                    if !self.conn.stmt_cache.entries.Items()[idx].described {
                        self.conn.stmt_cache.RemoveByName(alloc, nm)
                    }
                }
            }
        }
        // Re-queue Close for evicted statements whose Close frame was never sent.
        for self.conn.pipe_evicted.Len() > 0 {
            if ev := self.conn.pipe_evicted.Pop() {
                self.conn.stmt_cache.QueueCloseName(alloc, ev.name.Str())
                ev.Free(alloc)
            }
        }
    } else {
        ClearCachedStmtList(mut self.conn.pipe_evicted, alloc)
    }
    self.conn.wire.ClearTx()
    self.conn.pipe_ops.Clear()
    Pipeline(..) := self
}

// PipeDescEntry caches RowDescription columns described earlier in the same pipeline.
view struct PipeDescEntry {
    name: StmtNameBuf
    cols: []ColDesc
}

CopyCachedCols(
    a: &Arena,
    entry: &CachedStmt,
    use_cached_formats: bool,
): OutOfMemory![]ColDesc from a {
    var cl := List[ColDesc].New(a)
    ecols := entry.cols.Items()
    efmts := entry.result_formats.Items()
    for ci in 0..ecols.Len() {
        fc := if use_cached_formats && ci < efmts.Len() { efmts[ci] } else { 0 }
        try cl.Push(try ecols[ci].ToArena(a, fc))
    }
    return cl.Done()[..]
}

// ResolvePipeCols resolves column metadata for a non-Describe PipeOp by stmt_name,
// checking active stmt_cache, evicted pipeline statements, and earlier pipeline describes.
ResolvePipeCols(
    a: &Arena,
    stmt_cache: &StmtCache,
    pipe_evicted: &HeapList[CachedStmt],
    pipe_descs: []PipeDescEntry,
    name: str,
    use_cached_formats: bool,
): OutOfMemory![]ColDesc from a {
    if name.Len() > 0 {
        if idx := stmt_cache.FindByName(name) {
            entry := &stmt_cache.entries.Items()[idx]
            if entry.described {
                return try CopyCachedCols(a, entry, use_cached_formats)
            }
        }
        ev_items := pipe_evicted.Items()
        for i in 0..ev_items.Len() {
            if ev_items[i].name.Str() == name && ev_items[i].described {
                return try CopyCachedCols(a, &ev_items[i], use_cached_formats)
            }
        }
        for i in 0..pipe_descs.Len() {
            if pipe_descs[i].name.Str() == name {
                var cl := List[ColDesc].New(a)
                for c in pipe_descs[i].cols {
                    try cl.Push(ColDesc(
                        name: try a.Dup(c.name),
                        table_oid: c.table_oid,
                        attr_num: c.attr_num,
                        type_oid: c.type_oid,
                        type_size: c.type_size,
                        type_mod: c.type_mod,
                        format: c.format,
                    ))
                }
                return cl.Done()[..]
            }
        }
    }
    return List[ColDesc].New(a).Done()[..]
}

// FinishPipeline flushes Conn.wire.tx_buf + Sync and reads responses for every PipeOp.
Conn.FinishPipeline(mut self, a: &Arena, io: Io): Error![]PipelineResult from a {
    alloc := self.heap.Alloc()
    if self.tainted {
        self.pipe_ops.Clear()
        ClearCachedStmtList(mut self.pipe_evicted, alloc)
        self.wire.ClearTx()
        fail Closed
    }
    nops := self.pipe_ops.Len()
    if nops == 0 {
        self.wire.ClearTx()
        ClearCachedStmtList(mut self.pipe_evicted, alloc)
        return List[PipelineResult].New(a).Done()[..]
    }
    try self.wire.WriteSync(alloc)
    self.tainted = true
    try self.FlushTx(io)

    var results := List[PipelineResult].New(a)
    var pipe_descs := List[PipeDescEntry].New(a)
    max_cols := self.limits.max_columns

    for idx in 0..nops {
        op := self.pipe_ops.Items()[idx]
        op_name := op.stmt_name.Str()
        var cols := List[ColDesc].New(a).Done()[..]
        if !op.did_describe && op.want_rows {
            cols = try ResolvePipeCols(
                a,
                &self.stmt_cache,
                &self.pipe_evicted,
                pipe_descs.Items(),
                op_name,
                op.used_cached_formats,
            )
        }
        var cells := List[?[]u8].New(a)
        var num_rows := 0
        var tag := ExecTag(tag: "", rows_affected: 0)
        var op_done := false

        for !op_done {
            (tag: mtag, body) := try self.NextMsg(io)
            if mtag == b'1' || mtag == b'2' || mtag == b'3' || mtag == b't' {
                continue
            }
            if mtag == b'n' {
                if op.did_describe && op.stmt_name.len > 0 {
                    var empty_cols: [0]ColDesc = []
                    try self.stmt_cache.SetColsByName(alloc, op_name, &empty_cols)
                    try pipe_descs.Push(PipeDescEntry(
                        name: op.stmt_name,
                        cols: List[ColDesc].New(a).Done()[..],
                    ))
                }
                continue
            }
            if mtag == b'T' {
                cols = try ParseRowDesc(a, body, max_cols)
                if op.did_describe && op.stmt_name.len > 0 {
                    try self.stmt_cache.SetColsByName(alloc, op_name, cols)
                    try pipe_descs.Push(PipeDescEntry(name: op.stmt_name, cols))
                }
                continue
            }
            if mtag == b'D' {
                if op.want_rows {
                    try AppendDataRow(a, body, cols.Len(), max_cols, mut cells)
                    num_rows += 1
                }
                continue
            }
            if mtag == b'C' {
                var pos := 0
                raw_tag := try ReadCStr(body, mut pos)
                tag = ParseExecTag(try a.Dup(raw_tag))
                op_done = true
                continue
            }
            if mtag == b'I' {
                op_done = true
                continue
            }
            if mtag == b'E' {
                err := ParseServerError(body)
                try self.DrainUntilReady(io)
                self.stmt_cache.Clear(alloc, true)
                self.pipe_ops.Clear()
                ClearCachedStmtList(mut self.pipe_evicted, alloc)
                fail err
            }
            if mtag == b'Z' {
                if body.Len() == 1 {
                    status := body[0]
                    self.tx_status = status
                }
                self.pipe_ops.Clear()
                ClearCachedStmtList(mut self.pipe_evicted, alloc)
                fail Protocol(detail: "premature ReadyForQuery during pipeline")
            }
        }
        if op.want_rows {
            try results.Push(PipelineResult.Query(rows: Rows(
                cols,
                cells: cells.Done()[..],
                num_rows,
                tag,
            )))
        } else {
            try results.Push(PipelineResult.Exec(tag))
        }
    }

    // Consume trailing ReadyForQuery ('Z') corresponding to Sync.
    for {
        (tag: mtag, body) := try self.NextMsg(io)
        if mtag == b'Z' {
            if body.Len() != 1 {
                self.pipe_ops.Clear()
                ClearCachedStmtList(mut self.pipe_evicted, alloc)
                fail Protocol(detail: "invalid ReadyForQuery length")
            }
            status := body[0]
            self.tx_status = status
            self.tainted = false
            self.pipe_ops.Clear()
            ClearCachedStmtList(mut self.pipe_evicted, alloc)
            return results.Done()[..]
        }
        if mtag == b'E' {
            err := ParseServerError(body)
            try self.DrainUntilReady(io)
            self.pipe_ops.Clear()
            ClearCachedStmtList(mut self.pipe_evicted, alloc)
            fail err
        }
    }
}
