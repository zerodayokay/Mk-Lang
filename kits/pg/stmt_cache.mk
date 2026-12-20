// Why: repeating Parse and Describe on every parameterized query wastes server
// CPU and forces text wire format; a bounded per-connection LRU statement cache
// lets repeated queries reuse server-side prepared statements with binary results.
//
// What: OwnedColDesc, CachedStmt, and StmtCache (Lookup, Insert, SetCols,
// RemoveByName, DrainPendingCloses, Clear, Free).
//
// How: 16 slot hints speed up repeated lookups by (sql, param_oids).
// Check the full key, then scan the dense array on a miss. The LRU clock
// and the pending Close list remain independent of those hints.

// OwnedColDesc is a heap-owned copy of ColDesc stored in StmtCache.
linear struct OwnedColDesc {
    name: HeapText
    table_oid: u32
    attr_num: i16
    type_oid: u32
    type_size: i16
    type_mod: i32
    format: i16
}

OwnedColDesc.From(a: &Alloc, c: &ColDesc): OutOfMemory!OwnedColDesc {
    var name := HeapText.New(a)
    name.Push(a, c.name) else {
        name.Free(a)
        fail OutOfMemory
    }
    return OwnedColDesc(
        name,
        table_oid: c.table_oid,
        attr_num: c.attr_num,
        type_oid: c.type_oid,
        type_size: c.type_size,
        type_mod: c.type_mod,
        format: c.format,
    )
}

OwnedColDesc.ToArena(&self, ar: &Arena, fmt_override: i16): OutOfMemory!ColDesc from ar {
    return ColDesc(
        name: try ar.Dup(self.name.Str()),
        table_oid: self.table_oid,
        attr_num: self.attr_num,
        type_oid: self.type_oid,
        type_size: self.type_size,
        type_mod: self.type_mod,
        format: fmt_override,
    )
}

OwnedColDesc.Free(self, a: &Alloc) {
    OwnedColDesc(name, ..) := self
    name.Free(a)
}

// CachedStmt holds one LRU prepared statement entry on the connection heap.
linear struct CachedStmt {
    hash: u64
    sql: HeapText
    param_oids: HeapList[u32]
    name: HeapText
    cols: HeapList[OwnedColDesc]
    result_formats: HeapList[i16]
    described: bool
    last_used: u64
}

CachedStmt.Free(self, a: &Alloc) {
    CachedStmt(sql, param_oids, name, cols, result_formats, ..) := self
    sql.Free(a)
    param_oids.Free(a)
    name.Free(a)
    var c := cols
    for c.Len() > 0 {
        if col := c.Pop() {
            col.Free(a)
        }
    }
    c.FreeEmpty(a)
    result_formats.Free(a)
}

// HashStmtKey computes a 64-bit FNV-1a digest over (sql, param_oids).
HashStmtKey(sql: str, param_oids: []u32): u64 {
    var h: u64 = 14695981039346656037
    for b in sql.AsBytes() {
        h = (h ^ u64(b)) *% 1099511628211
    }
    h = (h ^ 0xFF) *% 1099511628211
    for oid in param_oids {
        h = (h ^ u64(oid)) *% 1099511628211
    }
    return h
}

OidsEqual(a: []u32, b: []u32): bool {
    if a.Len() != b.Len() {
        return false
    }
    for i in 0..a.Len() {
        if a[i] != b[i] {
            return false
        }
    }
    return true
}

// FormatStmtName builds "_mk_<id>" into a HeapText without allocating an Arena.
FormatStmtName(a: &Alloc, id: u64): OutOfMemory!HeapText {
    var out := HeapText.New(a)
    out.Push(a, "_mk_") else {
        out.Free(a)
        fail OutOfMemory
    }
    var digits: [24]u8 = [0; 24]
    var n := 0
    var v := id
    if v == 0 {
        digits[0] = b'0'
        n = 1
    } else {
        for v > 0 {
            digits[n] = b'0' + Trunc[u8](v % 10)
            v /= 10
            n += 1
        }
    }
    // Reverse digits into ordered slice.
    var rev: [24]u8 = [0; 24]
    for i in 0..n {
        rev[i] = digits[n - 1 - i]
    }
    s := str.From(rev[0..n]).Must()
    out.Push(a, s) else {
        out.Free(a)
        fail OutOfMemory
    }
    return out
}

// StmtCache is a bounded LRU cache of server-side prepared statements.
linear struct StmtCache {
    entries: HeapList[CachedStmt]
    pending_closes: HeapList[HeapText]
    max_entries: int
    // A non-owning hint. Eviction and swap-remove may leave stale slots.
    hints: [16]u32
    next_id: u64
    clock: u64
    hits: u64
    misses: u64
    evictions: u64
}

StmtCache.New(a: &Alloc, max_entries: int): StmtCache {
    return StmtCache(
        entries: HeapList[CachedStmt].New(a),
        pending_closes: HeapList[HeapText].New(a),
        max_entries,
        hints: Zero(),
        next_id: 1,
        clock: 1,
        hits: 0,
        misses: 0,
        evictions: 0,
    )
}

StmtCache.Len(&self): int {
    return self.entries.Len()
}

// A hint only changes probe order, never identity or eviction. Check
// bounds and the complete key even on a matching hash. The dense scan
// remains the fallback on a collision, a miss, or a stale slot.
CachedStmt.Matches(&self, h: u64, sql: str, param_oids: []u32): bool {
    return self.hash == h && self.sql.Str() == sql && OidsEqual(self.param_oids.Items(), param_oids)
}

StmtCache.Find(&self, h: u64, sql: str, param_oids: []u32): ?int {
    items := self.entries.Items()
    slot := int(self.hints[Trunc[int](h & 15)])
    if slot < items.Len() && items[slot].Matches(h, sql, param_oids) {
        return some(slot)
    }
    for i in 0..items.Len() {
        if i != slot && items[i].Matches(h, sql, param_oids) {
            return some(i)
        }
    }
    return none
}

// Lookup searches for (sql, param_oids). On hit, update the hint and LRU.
StmtCache.Lookup(mut self, sql: str, param_oids: []u32): ?int {
    if self.max_entries <= 0 {
        return none
    }
    h := HashStmtKey(sql, param_oids)
    if i := self.Find(h, sql, param_oids) {
        self.clock += 1
        self.entries.ItemsMut()[i].last_used = self.clock
        self.hints[Trunc[int](h & 15)] = Trunc[u32](i)
        self.hits += 1
        return some(i)
    }
    self.misses += 1
    return none
}

// NextName allocates a fresh server-side statement name (`_mk_N`) on a.
StmtCache.NextName(mut self, a: &Alloc): OutOfMemory!HeapText {
    id := self.next_id
    self.next_id += 1
    return try FormatStmtName(a, id)
}

// PeekNextName formats the next server-side statement name (`_mk_N`) into ar
// without mutating StmtCache.
StmtCache.PeekNextName(&self, ar: &Arena): OutOfMemory!str from ar {
    return try ar.Fmt("_mk_{id}", (id: self.next_id))
}

// PeekLruVictimName returns the name of the entry that Insert would evict if full.
StmtCache.PeekLruVictimName(&self): ?str from self {
    if self.max_entries <= 0 || self.entries.Len() < self.max_entries {
        return none
    }
    var victim := 0
    var min_used := self.entries.Items()[0].last_used
    for i in 1..self.entries.Len() {
        u := self.entries.Items()[i].last_used
        if u < min_used {
            min_used = u
            victim = i
        }
    }
    return some(self.entries.Items()[victim].name.Str())
}

// Insert allocates a new `_mk_N` name and adds (sql, param_oids) to the cache,
// evicting the LRU entry when full and queuing the evicted name in pending_closes.
// Returns the inserted entry index (or -1 when caching is disabled).
StmtCache.Insert(
    mut self,
    a: &Alloc,
    sql: str,
    param_oids: []u32,
): OutOfMemory!int {
    return try self.CommitInsert(a, sql, param_oids, true)
}

// CommitInsert inserts (sql, param_oids) under NextName, optionally queuing the
// evicted victim's name in pending_closes (false when caller already wrote Close).
StmtCache.CommitInsert(
    mut self,
    a: &Alloc,
    sql: str,
    param_oids: []u32,
    queue_evicted_close: bool,
): OutOfMemory!int {
    if self.max_entries <= 0 {
        return -1
    }
    var name := try self.NextName(a)
    var sql_copy := HeapText.New(a)
    sql_copy.Push(a, sql) else {
        sql_copy.Free(a)
        name.Free(a)
        fail OutOfMemory
    }
    var oids_copy := HeapList[u32].New(a)
    oids_copy.Extend(a, param_oids) else {
        sql_copy.Free(a)
        oids_copy.Free(a)
        name.Free(a)
        fail OutOfMemory
    }
    // Reserve space before eviction so push cannot fail after mutating entries.
    if self.entries.Len() < self.max_entries {
        self.entries.Reserve(a, self.entries.Len() + 1) else {
            sql_copy.Free(a)
            oids_copy.Free(a)
            name.Free(a)
            fail OutOfMemory
        }
    } else {
        var victim := 0
        var min_used := self.entries.Items()[0].last_used
        for i in 1..self.entries.Len() {
            u := self.entries.Items()[i].last_used
            if u < min_used {
                min_used = u
                victim = i
            }
        }
        evicted := self.entries.SwapRemove(victim)
        CachedStmt(
            sql: ev_sql,
            param_oids: ev_oids,
            name: ev_name,
            cols: ev_cols,
            result_formats: ev_fmts,
            ..
        ) := evicted
        ev_sql.Free(a)
        ev_oids.Free(a)
        var c := ev_cols
        for c.Len() > 0 {
            if col := c.Pop() {
                col.Free(a)
            }
        }
        c.FreeEmpty(a)
        ev_fmts.Free(a)
        self.evictions += 1
        if queue_evicted_close {
            self.pending_closes.Push(a, ev_name) else {
                ev_name.Free(a)
            }
        } else {
            ev_name.Free(a)
        }
    }

    self.clock += 1
    entry := CachedStmt(
        hash: HashStmtKey(sql, param_oids),
        sql: sql_copy,
        param_oids: oids_copy,
        name,
        cols: HeapList[OwnedColDesc].New(a),
        result_formats: HeapList[i16].New(a),
        described: false,
        last_used: self.clock,
    )
    self.entries.Push(a, entry) else {
        entry.Free(a)
        fail OutOfMemory
    }
    return self.entries.Len() - 1
}

// InsertRetainingEvicted inserts (sql, param_oids) like Insert, queuing the evicted
// statement's name in pending_closes while returning the full evicted CachedStmt so
// an active Pipeline can still decode earlier rows for that statement during Sync.
StmtCache.InsertRetainingEvicted(
    mut self,
    a: &Alloc,
    sql: str,
    param_oids: []u32,
): OutOfMemory!(idx: int, evicted: ?CachedStmt) {
    if self.max_entries <= 0 {
        return (idx: -1, evicted: none)
    }
    var name := try self.NextName(a)
    var sql_copy := HeapText.New(a)
    sql_copy.Push(a, sql) else {
        sql_copy.Free(a)
        name.Free(a)
        fail OutOfMemory
    }
    var oids_copy := HeapList[u32].New(a)
    oids_copy.Extend(a, param_oids) else {
        sql_copy.Free(a)
        oids_copy.Free(a)
        name.Free(a)
        fail OutOfMemory
    }
    evicted_out: ?CachedStmt = if self.entries.Len() < self.max_entries {
        self.entries.Reserve(a, self.entries.Len() + 1) else {
            sql_copy.Free(a)
            oids_copy.Free(a)
            name.Free(a)
            fail OutOfMemory
        }
        none
    } else {
        var victim := 0
        var min_used := self.entries.Items()[0].last_used
        for i in 1..self.entries.Len() {
            u := self.entries.Items()[i].last_used
            if u < min_used {
                min_used = u
                victim = i
            }
        }
        var close_copy := HeapText.New(a)
        close_copy.Push(a, self.entries.Items()[victim].name.Str()) else {
            close_copy.Free(a)
            sql_copy.Free(a)
            oids_copy.Free(a)
            name.Free(a)
            fail OutOfMemory
        }
        self.pending_closes.Push(a, close_copy) else {
            close_copy.Free(a)
            sql_copy.Free(a)
            oids_copy.Free(a)
            name.Free(a)
            fail OutOfMemory
        }
        self.evictions += 1
        some(self.entries.SwapRemove(victim))
    }

    self.clock += 1
    entry := CachedStmt(
        hash: HashStmtKey(sql, param_oids),
        sql: sql_copy,
        param_oids: oids_copy,
        name,
        cols: HeapList[OwnedColDesc].New(a),
        result_formats: HeapList[i16].New(a),
        described: false,
        last_used: self.clock,
    )
    self.entries.Push(a, entry) else {
        entry.Free(a)
        match evicted_out {
            some(ev) { ev.Free(a) }
            none {}
        }
        fail OutOfMemory
    }
    return (idx: self.entries.Len() - 1, evicted: evicted_out)
}

// SetCols records the described columns and computed binary/text result format codes.
StmtCache.SetCols(mut self, a: &Alloc, idx: int, cols: []ColDesc): OutOfMemory!void {
    if idx < 0 || idx >= self.entries.Len() {
        return
    }
    entry := mut self.entries.ItemsMut()[idx]
    for entry.cols.Len() > 0 {
        if old := entry.cols.Pop() {
            old.Free(a)
        }
    }
    entry.result_formats.Clear()
    for c in cols {
        owned := try OwnedColDesc.From(a, &c)
        entry.cols.Push(a, owned) else {
            owned.Free(a)
            fail OutOfMemory
        }
        try entry.result_formats.Push(a, PreferBinaryResult(c.type_oid))
    }
    entry.described = true
}

// FindByName returns the entry index whose statement name equals name.
StmtCache.FindByName(&self, name: str): ?int {
    items := self.entries.Items()
    for i in 0..items.Len() {
        if items[i].name.Str() == name {
            return some(i)
        }
    }
    return none
}

// SetColsByName records described columns for the statement named name if still cached.
StmtCache.SetColsByName(mut self, a: &Alloc, name: str, cols: []ColDesc): OutOfMemory!void {
    if idx := self.FindByName(name) {
        try self.SetCols(a, idx, cols)
    }
}

// RemoveByName removes an entry by statement name (e.g., on failed Parse or Deallocate).
StmtCache.RemoveByName(mut self, a: &Alloc, name: str) {
    if idx := self.FindByName(name) {
        old := self.entries.SwapRemove(idx)
        old.Free(a)
    }
}

// QueueCloseName queues a statement name for a future server-side Close frame.
StmtCache.QueueCloseName(mut self, a: &Alloc, name: str) {
    var nm := HeapText.New(a)
    nm.Push(a, name) else {
        nm.Free(a)
        return
    }
    self.pending_closes.Push(a, nm) else {
        nm.Free(a)
    }
}

// WritePendingCloses encodes Close ('C', 'S', name) frames for all pending_closes
// WITHOUT popping them, returning how many Close frames were written.
StmtCache.WritePendingCloses(&self, a: &Alloc, w: mut Wire): Error!int {
    items := self.pending_closes.Items()
    for i in 0..items.Len() {
        try w.WriteClose(a, b'S', items[i].Str())
    }
    return items.Len()
}

// DropPendingCloses removes and frees count pending_closes after FlushTx succeeds.
StmtCache.DropPendingCloses(mut self, a: &Alloc, count: int) {
    var rem := count
    for rem > 0 && self.pending_closes.Len() > 0 {
        if nm := self.pending_closes.Pop() {
            nm.Free(a)
        }
        rem -= 1
    }
}

// FlushPendingCloses writes PostgreSQL Close ('C', 'S', name) for all evicted entries.
StmtCache.FlushPendingCloses(mut self, a: &Alloc, w: mut Wire): Error!void {
    for self.pending_closes.Len() > 0 {
        if nm := self.pending_closes.Pop() {
            defer nm.Free(a)
            try w.WriteClose(a, b'S', nm.Str())
        }
    }
}

// Clear empties the cache, queuing server-side Close messages if queue_close is true.
StmtCache.Clear(mut self, a: &Alloc, queue_close: bool) {
    for self.entries.Len() > 0 {
        if ev := self.entries.Pop() {
            CachedStmt(sql, param_oids, name, cols, result_formats, ..) := ev
            sql.Free(a)
            param_oids.Free(a)
            var c := cols
            for c.Len() > 0 {
                if col := c.Pop() {
                    col.Free(a)
                }
            }
            c.FreeEmpty(a)
            result_formats.Free(a)
            if queue_close {
                self.pending_closes.Push(a, name) else {
                    name.Free(a)
                }
            } else {
                name.Free(a)
            }
        }
    }
}

StmtCache.Free(self, a: &Alloc) {
    StmtCache(entries, pending_closes, ..) := self
    var es := entries
    for es.Len() > 0 {
        if e := es.Pop() {
            e.Free(a)
        }
    }
    es.FreeEmpty(a)
    var pcs := pending_closes
    for pcs.Len() > 0 {
        if nm := pcs.Pop() {
            nm.Free(a)
        }
    }
    pcs.FreeEmpty(a)
}
