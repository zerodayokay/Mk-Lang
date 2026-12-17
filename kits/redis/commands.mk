// Why: everyday Redis usage should be ergonomic, strongly typed, and zero-overhead
// without callers manually assembling RESP arrays or parsing wire frames.
//
// What: typed option/result structs (SetOpts, Ttl, PTtl, ScanOpts, ScanPage,
// KeyValue, KeyBytes, FieldValue, FieldBytes, HScanPage) and full typed commands
// on Client for Server, Strings, Keys, Hashes, and Lists.
//
// How: each method encodes directly into Client.tx with zero per-command heap
// allocations and normalizes RESP2 and RESP3 replies identically (for example
// HGETALL accepts both RESP3 Maps and RESP2 flat arrays).

import std.time

/// Options for Client.Set / SetBytes / Pipeline.Set / Tx.Set. Zero-valid.
export struct SetOpts {
    /// Expire after whole seconds (rounded up if sub-second positive).
    export ex: ?time.Duration
    /// Expire after milliseconds (takes precedence if both ex and px are set).
    export px: ?time.Duration
    /// Only set the key if it does not already exist (NX).
    export nx: bool
    /// Only set the key if it already exists (XX).
    export xx: bool
    /// Retain the existing TTL associated with the key (KEEPTTL).
    export keep_ttl: bool
}

/// Result of Client.Ttl: key missing (-2), no expiration (-1), or remaining seconds.
export enum Ttl {
    NoExpire
    Missing
    Seconds(secs: i64)
}

/// Result of Client.PTtl: key missing (-2), no expiration (-1), or remaining milliseconds.
export enum PTtl {
    NoExpire
    Missing
    Millis(ms: i64)
}

/// Options for SCAN, HSCAN, SSCAN, and ZSCAN. Zero-valid (`Zero[ScanOpts]()`).
export struct ScanOpts {
    /// Optional MATCH glob pattern (none omits MATCH).
    export pattern: ?str
    /// Optional COUNT hint (<= 0 omits COUNT).
    export count: i64
    /// Optional TYPE filter for SCAN (none omits TYPE).
    export key_type: ?str
}

/// One page returned by Client.Scan.
export struct ScanPage {
    /// Cursor to pass to the next Scan call; "0" means iteration finished.
    export cursor: str
    /// Keys returned in this page.
    export keys: []str
}

/// Reports whether the cursor reached "0" (scan complete). O(1).
export ScanPage.Done(&self): bool {
    return self.cursor == "0"
}

/// A string key-value pair (used by MSET, BLPOP, BRPOP).
export struct KeyValue {
    export key: str
    export value: str
}

/// A binary-safe key-value pair.
export struct KeyBytes {
    export key: str
    export value: []u8
}

/// A hash or stream field-value pair (string value).
export struct FieldValue {
    export field: str
    export value: str
}

/// A binary-safe hash field-value pair.
export struct FieldBytes {
    export field: str
    export value: []u8
}

/// One page returned by Client.HScan.
export struct HScanPage {
    export cursor: str
    export entries: []FieldValue
}

/// Reports whether the cursor reached "0" (scan complete). O(1).
export HScanPage.Done(&self): bool {
    return self.cursor == "0"
}

// DurationSecs converts d to positive whole seconds (at least 1 when d > 0).
DurationSecs(d: time.Duration): i64 {
    ns := d.Nanos()
    if ns <= 0 {
        return 0
    }
    s := ns / 1_000_000_000
    return if ns % 1_000_000_000 == 0 { s } else { s + 1 }
}

// DurationMillis converts d to positive whole milliseconds (at least 1 when d > 0).
DurationMillis(d: time.Duration): i64 {
    ns := d.Nanos()
    if ns <= 0 {
        return 0
    }
    ms := ns / 1_000_000
    return if ns % 1_000_000 == 0 { ms } else { ms + 1 }
}

// EncodeSetInto validates SetOpts and writes a SET command directly into dst.
EncodeSetInto(
    alloc: &Alloc,
    dst: mut HeapList[u8],
    key: str,
    value: []u8,
    opts: &SetOpts,
): Error!void {
    if opts.nx && opts.xx {
        fail ProtocolError(detail: "SetOpts cannot combine nx and xx")
    }
    var argc := 3
    var use_px := false
    var use_ex := false
    var ttl_val: i64 = 0
    if d := opts.px {
        ttl_val = DurationMillis(d)
        if ttl_val <= 0 {
            fail ProtocolError(detail: "SetOpts px duration must be positive")
        }
        use_px = true
        argc += 2
    }
    if d := opts.ex {
        ex_secs := DurationSecs(d)
        if ex_secs <= 0 {
            fail ProtocolError(detail: "SetOpts ex duration must be positive")
        }
        if !use_px {
            ttl_val = ex_secs
            use_ex = true
            argc += 2
        }
    }
    if opts.keep_ttl {
        if use_px || use_ex {
            fail ProtocolError(detail: "SetOpts cannot combine keep_ttl with ex or px")
        }
        argc += 1
    }
    if opts.nx || opts.xx {
        argc += 1
    }
    try AppendArrayHeader(alloc, dst, argc)
    try AppendBulkStr(alloc, dst, "SET")
    try AppendBulkStr(alloc, dst, key)
    try AppendBulkBytes(alloc, dst, value)
    if use_px {
        try AppendBulkStr(alloc, dst, "PX")
        try AppendBulkI64(alloc, dst, ttl_val)
    } else if use_ex {
        try AppendBulkStr(alloc, dst, "EX")
        try AppendBulkI64(alloc, dst, ttl_val)
    } else if opts.keep_ttl {
        try AppendBulkStr(alloc, dst, "KEEPTTL")
    }
    if opts.nx {
        try AppendBulkStr(alloc, dst, "NX")
    } else if opts.xx {
        try AppendBulkStr(alloc, dst, "XX")
    }
}

// EncodeCmdKeys writes `<cmd> key0 key1 ...` into dst.
EncodeCmdKeys(alloc: &Alloc, dst: mut HeapList[u8], cmd: str, keys: []str): OutOfMemory!void {
    try AppendArrayHeader(alloc, dst, 1 + keys.Len())
    try AppendBulkStr(alloc, dst, cmd)
    for k in keys {
        try AppendBulkStr(alloc, dst, k)
    }
}

// EncodeCmdKeyArgs writes `<cmd> <key> arg0 arg1 ...` into dst.
EncodeCmdKeyArgs(
    alloc: &Alloc,
    dst: mut HeapList[u8],
    cmd: str,
    key: str,
    args: []str,
): OutOfMemory!void {
    try AppendArrayHeader(alloc, dst, 2 + args.Len())
    try AppendBulkStr(alloc, dst, cmd)
    try AppendBulkStr(alloc, dst, key)
    for x in args {
        try AppendBulkStr(alloc, dst, x)
    }
}

// DecodeStrArray converts a Value array/set into []str in a.
DecodeStrArray(a: &Arena, val: Value into a): Error![]str from a, val {
    items := try val.AsArray()
    var out := try List[str].WithCapacity(a, items.Len())
    for item in items {
        try out.Push(try item.AsStr())
    }
    return out.Done()[..]
}

// DecodeOptStrArray converts a Value array into []?str in a.
DecodeOptStrArray(a: &Arena, val: Value into a): Error![]?str from a, val {
    items := try val.AsArray()
    var out := try List[?str].WithCapacity(a, items.Len())
    for item in items {
        if item.IsNull() {
            try out.Push(none)
        } else {
            try out.Push(some(try item.AsStr()))
        }
    }
    return out.Done()[..]
}

// DecodeFieldValues decodes a RESP3 Map or RESP2 flat even-length Array into []FieldValue.
DecodeFieldValues(a: &Arena, val: Value into a): Error![]FieldValue from a, val {
    tag := val.KindTag()
    return match val {
        .Map(entries) {
            var out := try List[FieldValue].WithCapacity(a, entries.Len())
            for e in entries {
                try out.Push(FieldValue(field: try e.key.AsStr(), value: try e.value.AsStr()))
            }
            out.Done()[..]
        }
        .Array(items) {
            if items.Len() % 2 != 0 {
                fail UnexpectedReply(want: "even-length array", got: "odd-length array")
            }
            n := items.Len() / 2
            var out := try List[FieldValue].WithCapacity(a, n)
            for i in 0..n {
                try out.Push(FieldValue(
                    field: try items[2 * i].AsStr(),
                    value: try items[2 * i + 1].AsStr(),
                ))
            }
            out.Done()[..]
        }
        .Null {
            List[FieldValue].New(a).Done()[..]
        }
        .ServerErr(kind, message) { fail ClassifyServerError(kind, message) }
        _ { fail UnexpectedReply(want: "map or array", got: KindNameOf(tag)) }
    }
}

// ---------------------------------------------------------------------------
// Server commands
// ---------------------------------------------------------------------------

/// Sends PING and verifies the PONG reply.
export Client.Ping(mut self, io: Io): Error!void {
    if self.dirty {
        fail DirtyConn
    }
    self.tx.Clear()
    alloc := self.heap.Alloc()
    try AppendArrayHeader(alloc, mut self.tx, 1)
    try AppendBulkStr(alloc, mut self.tx, "PING")
    var scratch := try Arena.New(self.heap)
    defer scratch.Free()
    val := try self.SendAndRead(&scratch, io)
    s := try val.AsStr()
    if s != "PONG" {
        fail UnexpectedReply(want: "PONG", got: "string")
    }
}

/// Sends `PING msg` and returns the echoed payload in a.
export Client.PingMsg(mut self, a: &Arena, io: Io, msg: str): Error!str from a {
    args: [2]str = ["PING", msg]
    val := try self.DoStr(a, io, &args)
    return try val.AsStr()
}

/// Sends `ECHO msg` and returns the echoed payload in a.
export Client.Echo(mut self, a: &Arena, io: Io, msg: str): Error!str from a {
    args: [2]str = ["ECHO", msg]
    val := try self.DoStr(a, io, &args)
    return try val.AsStr()
}

/// Returns the number of keys in the currently selected database (DBSIZE).
export Client.DbSize(mut self, io: Io): Error!i64 {
    if self.dirty {
        fail DirtyConn
    }
    self.tx.Clear()
    alloc := self.heap.Alloc()
    try AppendArrayHeader(alloc, mut self.tx, 1)
    try AppendBulkStr(alloc, mut self.tx, "DBSIZE")
    return try self.SendAndExpectInt(io)
}

/// Deletes every key in the currently selected database (FLUSHDB).
export Client.FlushDb(mut self, io: Io): Error!void {
    if self.dirty {
        fail DirtyConn
    }
    self.tx.Clear()
    alloc := self.heap.Alloc()
    try AppendArrayHeader(alloc, mut self.tx, 1)
    try AppendBulkStr(alloc, mut self.tx, "FLUSHDB")
    try self.SendAndExpectOk(io)
}

/// Switches the active logical database (`SELECT db`) and updates Client.Db().
export Client.SelectDb(mut self, io: Io, db: int): Error!void {
    if self.dirty {
        fail DirtyConn
    }
    self.tx.Clear()
    alloc := self.heap.Alloc()
    try AppendArrayHeader(alloc, mut self.tx, 2)
    try AppendBulkStr(alloc, mut self.tx, "SELECT")
    try AppendBulkI64(alloc, mut self.tx, i64(db))
    try self.SendAndExpectOk(io)
    self.db = db
}

/// Returns server diagnostic information (`INFO` or `INFO section`) in a.
export Client.Info(mut self, a: &Arena, io: Io, section: str): Error!str from a {
    if section.Len() == 0 {
        args: [1]str = ["INFO"]
        val := try self.DoStr(a, io, &args)
        return try val.AsStr()
    }
    args: [2]str = ["INFO", section]
    val := try self.DoStr(a, io, &args)
    return try val.AsStr()
}

// ---------------------------------------------------------------------------
// String commands
// ---------------------------------------------------------------------------

/// Fetches the UTF-8 string value of key, or none when the key does not exist.
export Client.Get(mut self, a: &Arena, io: Io, key: str): Error!?str from a {
    args: [2]str = ["GET", key]
    val := try self.DoStr(a, io, &args)
    if val.IsNull() {
        return none
    }
    return some(try val.AsStr())
}

/// Fetches the raw binary value of key, or none when the key does not exist.
export Client.GetBytes(mut self, a: &Arena, io: Io, key: str): Error!?[]u8 from a {
    args: [2]str = ["GET", key]
    val := try self.DoStr(a, io, &args)
    if val.IsNull() {
        return none
    }
    return some(try val.AsBytes())
}

/// Sets key to a UTF-8 string value with SetOpts; returns true if set, false
/// if skipped due to NX or XX.
export Client.Set(mut self, io: Io, key: str, value: str, opts: &SetOpts): Error!bool {
    return try self.SetBytes(io, key, value.AsBytes(), opts)
}

/// Sets key to raw bytes with SetOpts; returns true if set, false if skipped
/// due to NX or XX.
export Client.SetBytes(mut self, io: Io, key: str, value: []u8, opts: &SetOpts): Error!bool {
    if self.dirty {
        fail DirtyConn
    }
    self.tx.Clear()
    try EncodeSetInto(self.heap.Alloc(), mut self.tx, key, value, opts)
    var scratch := try Arena.New(self.heap)
    defer scratch.Free()
    val := try self.SendAndRead(&scratch, io)
    if val.IsNull() {
        return false
    }
    if val.IsOk() {
        return true
    }
    fail UnexpectedReply(want: "OK or null", got: KindNameOf(val.KindTag()))
}

/// Sets key to value with a TTL (`SET key value EX|PX ...`).
export Client.SetEx(mut self, io: Io, key: str, value: str, ttl: time.Duration): Error!void {
    opts := SetOpts(px: some(ttl), ..zero)
    _ = try self.SetBytes(io, key, value.AsBytes(), &opts)
}

/// Sets key only if it does not already exist (`SET key value NX`).
export Client.SetNx(mut self, io: Io, key: str, value: str): Error!bool {
    opts := SetOpts(nx: true, ..zero)
    return try self.SetBytes(io, key, value.AsBytes(), &opts)
}

/// Fetches multiple keys in one round-trip (`MGET`), returning none for missing keys.
export Client.MGet(mut self, a: &Arena, io: Io, keys: []str): Error![]?str from a {
    if keys.Len() == 0 {
        return List[?str].New(a).Done()[..]
    }
    if self.dirty {
        fail DirtyConn
    }
    self.tx.Clear()
    try EncodeCmdKeys(self.heap.Alloc(), mut self.tx, "MGET", keys)
    val := try self.SendAndRead(a, io)
    return try DecodeOptStrArray(a, val)
}

/// Fetches multiple keys as raw bytes (`MGET`), returning none for missing keys.
export Client.MGetBytes(mut self, a: &Arena, io: Io, keys: []str): Error![]?[]u8 from a {
    if keys.Len() == 0 {
        return List[?[]u8].New(a).Done()[..]
    }
    if self.dirty {
        fail DirtyConn
    }
    self.tx.Clear()
    try EncodeCmdKeys(self.heap.Alloc(), mut self.tx, "MGET", keys)
    val := try self.SendAndRead(a, io)
    items := try val.AsArray()
    var out := try List[?[]u8].WithCapacity(a, items.Len())
    for item in items {
        if item.IsNull() {
            try out.Push(none)
        } else {
            try out.Push(some(try item.AsBytes()))
        }
    }
    return out.Done()[..]
}

/// Atomically sets all key-value pairs (`MSET`).
export Client.MSet(mut self, io: Io, pairs: []KeyValue): Error!void {
    if pairs.Len() == 0 {
        return
    }
    if self.dirty {
        fail DirtyConn
    }
    self.tx.Clear()
    alloc := self.heap.Alloc()
    try AppendArrayHeader(alloc, mut self.tx, 1 + 2 * pairs.Len())
    try AppendBulkStr(alloc, mut self.tx, "MSET")
    for p in pairs {
        try AppendBulkStr(alloc, mut self.tx, p.key)
        try AppendBulkStr(alloc, mut self.tx, p.value)
    }
    try self.SendAndExpectOk(io)
}

/// Increments the integer stored at key by 1 (`INCR`) and returns the new value.
export Client.Incr(mut self, io: Io, key: str): Error!i64 {
    if self.dirty {
        fail DirtyConn
    }
    self.tx.Clear()
    alloc := self.heap.Alloc()
    try AppendArrayHeader(alloc, mut self.tx, 2)
    try AppendBulkStr(alloc, mut self.tx, "INCR")
    try AppendBulkStr(alloc, mut self.tx, key)
    return try self.SendAndExpectInt(io)
}

/// Increments the integer stored at key by delta (`INCRBY`).
export Client.IncrBy(mut self, io: Io, key: str, delta: i64): Error!i64 {
    if self.dirty {
        fail DirtyConn
    }
    self.tx.Clear()
    alloc := self.heap.Alloc()
    try AppendArrayHeader(alloc, mut self.tx, 3)
    try AppendBulkStr(alloc, mut self.tx, "INCRBY")
    try AppendBulkStr(alloc, mut self.tx, key)
    try AppendBulkI64(alloc, mut self.tx, delta)
    return try self.SendAndExpectInt(io)
}

/// Increments the float stored at key by delta (`INCRBYFLOAT`).
export Client.IncrByFloat(mut self, io: Io, key: str, delta: f64): Error!f64 {
    if self.dirty {
        fail DirtyConn
    }
    self.tx.Clear()
    alloc := self.heap.Alloc()
    try AppendArrayHeader(alloc, mut self.tx, 3)
    try AppendBulkStr(alloc, mut self.tx, "INCRBYFLOAT")
    try AppendBulkStr(alloc, mut self.tx, key)
    try AppendBulkF64(alloc, mut self.tx, delta)
    return try self.SendAndExpectF64(io)
}

/// Decrements the integer stored at key by 1 (`DECR`).
export Client.Decr(mut self, io: Io, key: str): Error!i64 {
    if self.dirty {
        fail DirtyConn
    }
    self.tx.Clear()
    alloc := self.heap.Alloc()
    try AppendArrayHeader(alloc, mut self.tx, 2)
    try AppendBulkStr(alloc, mut self.tx, "DECR")
    try AppendBulkStr(alloc, mut self.tx, key)
    return try self.SendAndExpectInt(io)
}

/// Decrements the integer stored at key by delta (`DECRBY`).
export Client.DecrBy(mut self, io: Io, key: str, delta: i64): Error!i64 {
    if self.dirty {
        fail DirtyConn
    }
    self.tx.Clear()
    alloc := self.heap.Alloc()
    try AppendArrayHeader(alloc, mut self.tx, 3)
    try AppendBulkStr(alloc, mut self.tx, "DECRBY")
    try AppendBulkStr(alloc, mut self.tx, key)
    try AppendBulkI64(alloc, mut self.tx, delta)
    return try self.SendAndExpectInt(io)
}

/// Appends value to the string stored at key (`APPEND`), returning the new length.
export Client.Append(mut self, io: Io, key: str, value: str): Error!i64 {
    if self.dirty {
        fail DirtyConn
    }
    self.tx.Clear()
    alloc := self.heap.Alloc()
    try AppendArrayHeader(alloc, mut self.tx, 3)
    try AppendBulkStr(alloc, mut self.tx, "APPEND")
    try AppendBulkStr(alloc, mut self.tx, key)
    try AppendBulkStr(alloc, mut self.tx, value)
    return try self.SendAndExpectInt(io)
}

/// Returns the byte length of the string stored at key (`STRLEN`).
export Client.StrLen(mut self, io: Io, key: str): Error!i64 {
    if self.dirty {
        fail DirtyConn
    }
    self.tx.Clear()
    alloc := self.heap.Alloc()
    try AppendArrayHeader(alloc, mut self.tx, 2)
    try AppendBulkStr(alloc, mut self.tx, "STRLEN")
    try AppendBulkStr(alloc, mut self.tx, key)
    return try self.SendAndExpectInt(io)
}

// ---------------------------------------------------------------------------
// Key commands
// ---------------------------------------------------------------------------

/// Deletes keys synchronously (`DEL`) and returns the count removed.
export Client.Del(mut self, io: Io, keys: []str): Error!i64 {
    if keys.Len() == 0 {
        return 0
    }
    if self.dirty {
        fail DirtyConn
    }
    self.tx.Clear()
    try EncodeCmdKeys(self.heap.Alloc(), mut self.tx, "DEL", keys)
    return try self.SendAndExpectInt(io)
}

/// Deletes keys asynchronously (`UNLINK`) and returns the count unlinked.
export Client.Unlink(mut self, io: Io, keys: []str): Error!i64 {
    if keys.Len() == 0 {
        return 0
    }
    if self.dirty {
        fail DirtyConn
    }
    self.tx.Clear()
    try EncodeCmdKeys(self.heap.Alloc(), mut self.tx, "UNLINK", keys)
    return try self.SendAndExpectInt(io)
}

/// Returns how many of keys currently exist (`EXISTS`).
export Client.Exists(mut self, io: Io, keys: []str): Error!i64 {
    if keys.Len() == 0 {
        return 0
    }
    if self.dirty {
        fail DirtyConn
    }
    self.tx.Clear()
    try EncodeCmdKeys(self.heap.Alloc(), mut self.tx, "EXISTS", keys)
    return try self.SendAndExpectInt(io)
}

/// Sets a timeout on key in whole seconds (`EXPIRE`), returning true if applied.
export Client.Expire(mut self, io: Io, key: str, ttl: time.Duration): Error!bool {
    if self.dirty {
        fail DirtyConn
    }
    self.tx.Clear()
    alloc := self.heap.Alloc()
    try AppendArrayHeader(alloc, mut self.tx, 3)
    try AppendBulkStr(alloc, mut self.tx, "EXPIRE")
    try AppendBulkStr(alloc, mut self.tx, key)
    try AppendBulkI64(alloc, mut self.tx, DurationSecs(ttl))
    return try self.SendAndExpectBool(io)
}

/// Sets a timeout on key in milliseconds (`PEXPIRE`), returning true if applied.
export Client.PExpire(mut self, io: Io, key: str, ttl: time.Duration): Error!bool {
    if self.dirty {
        fail DirtyConn
    }
    self.tx.Clear()
    alloc := self.heap.Alloc()
    try AppendArrayHeader(alloc, mut self.tx, 3)
    try AppendBulkStr(alloc, mut self.tx, "PEXPIRE")
    try AppendBulkStr(alloc, mut self.tx, key)
    try AppendBulkI64(alloc, mut self.tx, DurationMillis(ttl))
    return try self.SendAndExpectBool(io)
}

/// Returns the remaining time to live of key in seconds (`TTL`).
export Client.Ttl(mut self, io: Io, key: str): Error!Ttl {
    if self.dirty {
        fail DirtyConn
    }
    self.tx.Clear()
    alloc := self.heap.Alloc()
    try AppendArrayHeader(alloc, mut self.tx, 2)
    try AppendBulkStr(alloc, mut self.tx, "TTL")
    try AppendBulkStr(alloc, mut self.tx, key)
    n := try self.SendAndExpectInt(io)
    if n == -2 {
        return Ttl.Missing
    }
    if n == -1 {
        return Ttl.NoExpire
    }
    return Ttl.Seconds(secs: n)
}

/// Returns the remaining time to live of key in milliseconds (`PTTL`).
export Client.PTtl(mut self, io: Io, key: str): Error!PTtl {
    if self.dirty {
        fail DirtyConn
    }
    self.tx.Clear()
    alloc := self.heap.Alloc()
    try AppendArrayHeader(alloc, mut self.tx, 2)
    try AppendBulkStr(alloc, mut self.tx, "PTTL")
    try AppendBulkStr(alloc, mut self.tx, key)
    n := try self.SendAndExpectInt(io)
    if n == -2 {
        return PTtl.Missing
    }
    if n == -1 {
        return PTtl.NoExpire
    }
    return PTtl.Millis(ms: n)
}

/// Returns the Redis data type name of key (`TYPE`, e.g. "string", "hash", "none").
export Client.KeyType(mut self, a: &Arena, io: Io, key: str): Error!str from a {
    args: [2]str = ["TYPE", key]
    val := try self.DoStr(a, io, &args)
    return try val.AsStr()
}

/// Renames old_key to new_key (`RENAME`).
export Client.Rename(mut self, io: Io, old_key: str, new_key: str): Error!void {
    if self.dirty {
        fail DirtyConn
    }
    self.tx.Clear()
    alloc := self.heap.Alloc()
    try AppendArrayHeader(alloc, mut self.tx, 3)
    try AppendBulkStr(alloc, mut self.tx, "RENAME")
    try AppendBulkStr(alloc, mut self.tx, old_key)
    try AppendBulkStr(alloc, mut self.tx, new_key)
    try self.SendAndExpectOk(io)
}

/// Incrementally iterates the keyspace (`SCAN cursor [MATCH ...] [COUNT ...] [TYPE ...]`).
export Client.Scan(
    mut self,
    a: &Arena,
    io: Io,
    cursor: str,
    opts: &ScanOpts,
): Error!ScanPage from a {
    if self.dirty {
        fail DirtyConn
    }
    self.tx.Clear()
    alloc := self.heap.Alloc()
    pat := OptStrText(opts.pattern)
    ktype := OptStrText(opts.key_type)
    var argc := 2
    if pat.Len() > 0 {
        argc += 2
    }
    if opts.count > 0 {
        argc += 2
    }
    if ktype.Len() > 0 {
        argc += 2
    }
    try AppendArrayHeader(alloc, mut self.tx, argc)
    try AppendBulkStr(alloc, mut self.tx, "SCAN")
    try AppendBulkStr(alloc, mut self.tx, if cursor.Len() > 0 { cursor } else { "0" })
    if pat.Len() > 0 {
        try AppendBulkStr(alloc, mut self.tx, "MATCH")
        try AppendBulkStr(alloc, mut self.tx, pat)
    }
    if opts.count > 0 {
        try AppendBulkStr(alloc, mut self.tx, "COUNT")
        try AppendBulkI64(alloc, mut self.tx, opts.count)
    }
    if ktype.Len() > 0 {
        try AppendBulkStr(alloc, mut self.tx, "TYPE")
        try AppendBulkStr(alloc, mut self.tx, ktype)
    }
    val := try self.SendAndRead(a, io)
    pair := try val.AsArray()
    if pair.Len() != 2 {
        fail UnexpectedReply(want: "2-element scan array", got: "array")
    }
    next_cursor := try pair[0].AsStr()
    keys := try DecodeStrArray(a, pair[1])
    return ScanPage(cursor: next_cursor, keys)
}

// ---------------------------------------------------------------------------
// Hash commands
// ---------------------------------------------------------------------------

/// Fetches a string field from hash key (`HGET`), or none when missing.
export Client.HGet(mut self, a: &Arena, io: Io, key: str, field: str): Error!?str from a {
    args: [3]str = ["HGET", key, field]
    val := try self.DoStr(a, io, &args)
    if val.IsNull() {
        return none
    }
    return some(try val.AsStr())
}

/// Fetches a binary field from hash key (`HGET`), or none when missing.
export Client.HGetBytes(mut self, a: &Arena, io: Io, key: str, field: str): Error!?[]u8 from a {
    args: [3]str = ["HGET", key, field]
    val := try self.DoStr(a, io, &args)
    if val.IsNull() {
        return none
    }
    return some(try val.AsBytes())
}

/// Sets a single field in hash key (`HSET`), returning the number of newly added fields.
export Client.HSet(mut self, io: Io, key: str, field: str, value: str): Error!i64 {
    if self.dirty {
        fail DirtyConn
    }
    self.tx.Clear()
    alloc := self.heap.Alloc()
    try AppendArrayHeader(alloc, mut self.tx, 4)
    try AppendBulkStr(alloc, mut self.tx, "HSET")
    try AppendBulkStr(alloc, mut self.tx, key)
    try AppendBulkStr(alloc, mut self.tx, field)
    try AppendBulkStr(alloc, mut self.tx, value)
    return try self.SendAndExpectInt(io)
}

/// Sets multiple field-value pairs in hash key (`HSET`), returning newly added count.
export Client.HSetPairs(mut self, io: Io, key: str, pairs: []FieldValue): Error!i64 {
    if pairs.Len() == 0 {
        return 0
    }
    if self.dirty {
        fail DirtyConn
    }
    self.tx.Clear()
    alloc := self.heap.Alloc()
    try AppendArrayHeader(alloc, mut self.tx, 2 + 2 * pairs.Len())
    try AppendBulkStr(alloc, mut self.tx, "HSET")
    try AppendBulkStr(alloc, mut self.tx, key)
    for p in pairs {
        try AppendBulkStr(alloc, mut self.tx, p.field)
        try AppendBulkStr(alloc, mut self.tx, p.value)
    }
    return try self.SendAndExpectInt(io)
}

/// Removes fields from hash key (`HDEL`), returning the count removed.
export Client.HDel(mut self, io: Io, key: str, names: []str): Error!i64 {
    if names.Len() == 0 {
        return 0
    }
    if self.dirty {
        fail DirtyConn
    }
    self.tx.Clear()
    try EncodeCmdKeyArgs(self.heap.Alloc(), mut self.tx, "HDEL", key, names)
    return try self.SendAndExpectInt(io)
}

/// Returns all field-value pairs of hash key (`HGETALL`) across both RESP2 and RESP3.
export Client.HGetAll(mut self, a: &Arena, io: Io, key: str): Error![]FieldValue from a {
    args: [2]str = ["HGETALL", key]
    val := try self.DoStr(a, io, &args)
    return try DecodeFieldValues(a, val)
}

/// Fetches multiple fields from hash key (`HMGET`), returning none for missing fields.
export Client.HMGet(mut self, a: &Arena, io: Io, key: str, names: []str): Error![]?str from a {
    if names.Len() == 0 {
        return List[?str].New(a).Done()[..]
    }
    if self.dirty {
        fail DirtyConn
    }
    self.tx.Clear()
    try EncodeCmdKeyArgs(self.heap.Alloc(), mut self.tx, "HMGET", key, names)
    val := try self.SendAndRead(a, io)
    return try DecodeOptStrArray(a, val)
}

/// Reports whether field exists in hash key (`HEXISTS`).
export Client.HExists(mut self, io: Io, key: str, field: str): Error!bool {
    if self.dirty {
        fail DirtyConn
    }
    self.tx.Clear()
    alloc := self.heap.Alloc()
    try AppendArrayHeader(alloc, mut self.tx, 3)
    try AppendBulkStr(alloc, mut self.tx, "HEXISTS")
    try AppendBulkStr(alloc, mut self.tx, key)
    try AppendBulkStr(alloc, mut self.tx, field)
    return try self.SendAndExpectBool(io)
}

/// Increments the integer stored at hash field by delta (`HINCRBY`).
export Client.HIncrBy(mut self, io: Io, key: str, field: str, delta: i64): Error!i64 {
    if self.dirty {
        fail DirtyConn
    }
    self.tx.Clear()
    alloc := self.heap.Alloc()
    try AppendArrayHeader(alloc, mut self.tx, 4)
    try AppendBulkStr(alloc, mut self.tx, "HINCRBY")
    try AppendBulkStr(alloc, mut self.tx, key)
    try AppendBulkStr(alloc, mut self.tx, field)
    try AppendBulkI64(alloc, mut self.tx, delta)
    return try self.SendAndExpectInt(io)
}

/// Returns the number of fields in hash key (`HLEN`).
export Client.HLen(mut self, io: Io, key: str): Error!i64 {
    if self.dirty {
        fail DirtyConn
    }
    self.tx.Clear()
    alloc := self.heap.Alloc()
    try AppendArrayHeader(alloc, mut self.tx, 2)
    try AppendBulkStr(alloc, mut self.tx, "HLEN")
    try AppendBulkStr(alloc, mut self.tx, key)
    return try self.SendAndExpectInt(io)
}

/// Incrementally iterates fields of hash key (`HSCAN`).
export Client.HScan(
    mut self,
    a: &Arena,
    io: Io,
    key: str,
    cursor: str,
    opts: &ScanOpts,
): Error!HScanPage from a {
    if self.dirty {
        fail DirtyConn
    }
    self.tx.Clear()
    alloc := self.heap.Alloc()
    pat := OptStrText(opts.pattern)
    var argc := 3
    if pat.Len() > 0 {
        argc += 2
    }
    if opts.count > 0 {
        argc += 2
    }
    try AppendArrayHeader(alloc, mut self.tx, argc)
    try AppendBulkStr(alloc, mut self.tx, "HSCAN")
    try AppendBulkStr(alloc, mut self.tx, key)
    try AppendBulkStr(alloc, mut self.tx, if cursor.Len() > 0 { cursor } else { "0" })
    if pat.Len() > 0 {
        try AppendBulkStr(alloc, mut self.tx, "MATCH")
        try AppendBulkStr(alloc, mut self.tx, pat)
    }
    if opts.count > 0 {
        try AppendBulkStr(alloc, mut self.tx, "COUNT")
        try AppendBulkI64(alloc, mut self.tx, opts.count)
    }
    val := try self.SendAndRead(a, io)
    pair := try val.AsArray()
    if pair.Len() != 2 {
        fail UnexpectedReply(want: "2-element hscan array", got: "array")
    }
    next_cursor := try pair[0].AsStr()
    entries := try DecodeFieldValues(a, pair[1])
    return HScanPage(cursor: next_cursor, entries)
}

// ---------------------------------------------------------------------------
// List commands
// ---------------------------------------------------------------------------

/// Prepends values to list key (`LPUSH`), returning the new list length.
export Client.LPush(mut self, io: Io, key: str, values: []str): Error!i64 {
    if values.Len() == 0 {
        return 0
    }
    if self.dirty {
        fail DirtyConn
    }
    self.tx.Clear()
    try EncodeCmdKeyArgs(self.heap.Alloc(), mut self.tx, "LPUSH", key, values)
    return try self.SendAndExpectInt(io)
}

/// Appends values to list key (`RPUSH`), returning the new list length.
export Client.RPush(mut self, io: Io, key: str, values: []str): Error!i64 {
    if values.Len() == 0 {
        return 0
    }
    if self.dirty {
        fail DirtyConn
    }
    self.tx.Clear()
    try EncodeCmdKeyArgs(self.heap.Alloc(), mut self.tx, "RPUSH", key, values)
    return try self.SendAndExpectInt(io)
}

/// Removes and returns the first element of list key (`LPOP`), or none if empty.
export Client.LPop(mut self, a: &Arena, io: Io, key: str): Error!?str from a {
    args: [2]str = ["LPOP", key]
    val := try self.DoStr(a, io, &args)
    if val.IsNull() {
        return none
    }
    return some(try val.AsStr())
}

/// Removes and returns the last element of list key (`RPOP`), or none if empty.
export Client.RPop(mut self, a: &Arena, io: Io, key: str): Error!?str from a {
    args: [2]str = ["RPOP", key]
    val := try self.DoStr(a, io, &args)
    if val.IsNull() {
        return none
    }
    return some(try val.AsStr())
}

/// Returns the inclusive slice `[start..=stop]` of list key (`LRANGE`).
export Client.LRange(
    mut self,
    a: &Arena,
    io: Io,
    key: str,
    start: i64,
    stop: i64,
): Error![]str from a {
    if self.dirty {
        fail DirtyConn
    }
    self.tx.Clear()
    alloc := self.heap.Alloc()
    try AppendArrayHeader(alloc, mut self.tx, 4)
    try AppendBulkStr(alloc, mut self.tx, "LRANGE")
    try AppendBulkStr(alloc, mut self.tx, key)
    try AppendBulkI64(alloc, mut self.tx, start)
    try AppendBulkI64(alloc, mut self.tx, stop)
    val := try self.SendAndRead(a, io)
    return try DecodeStrArray(a, val)
}

/// Returns the length of list key (`LLEN`).
export Client.LLen(mut self, io: Io, key: str): Error!i64 {
    if self.dirty {
        fail DirtyConn
    }
    self.tx.Clear()
    alloc := self.heap.Alloc()
    try AppendArrayHeader(alloc, mut self.tx, 2)
    try AppendBulkStr(alloc, mut self.tx, "LLEN")
    try AppendBulkStr(alloc, mut self.tx, key)
    return try self.SendAndExpectInt(io)
}

// BlockPop implements BLPOP and BRPOP.
Client.BlockPop(
    mut self,
    a: &Arena,
    io: Io,
    cmd: str,
    keys: []str,
    timeout_secs: f64,
): Error!?KeyValue from a {
    if keys.Len() == 0 {
        fail ProtocolError(detail: "BLPOP/BRPOP requires at least one key")
    }
    if self.dirty {
        fail DirtyConn
    }
    self.tx.Clear()
    alloc := self.heap.Alloc()
    try AppendArrayHeader(alloc, mut self.tx, 2 + keys.Len())
    try AppendBulkStr(alloc, mut self.tx, cmd)
    for k in keys {
        try AppendBulkStr(alloc, mut self.tx, k)
    }
    try AppendBulkF64(alloc, mut self.tx, timeout_secs)
    val := try self.SendAndRead(a, io)
    if val.IsNull() {
        return none
    }
    pair := try val.AsArray()
    if pair.Len() != 2 {
        fail UnexpectedReply(want: "2-element pop array", got: "array")
    }
    return some(KeyValue(key: try pair[0].AsStr(), value: try pair[1].AsStr()))
}

/// Blocking left pop across keys (`BLPOP`), returning none if timeout_secs expires.
export Client.BLPop(
    mut self,
    a: &Arena,
    io: Io,
    keys: []str,
    timeout_secs: f64,
): Error!?KeyValue from a {
    return try self.BlockPop(a, io, "BLPOP", keys, timeout_secs)
}

/// Blocking right pop across keys (`BRPOP`), returning none if timeout_secs expires.
export Client.BRPop(
    mut self,
    a: &Arena,
    io: Io,
    keys: []str,
    timeout_secs: f64,
): Error!?KeyValue from a {
    return try self.BlockPop(a, io, "BRPOP", keys, timeout_secs)
}
