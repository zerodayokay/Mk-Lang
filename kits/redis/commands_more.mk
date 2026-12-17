// Why: splitting Sets, Sorted Sets, Streams, and Lua Scripting into a focused
// companion file keeps every module compact, readable, and well under 1,200 lines.
//
// What: typed structs (ZMember, ZAddOpts, SScanPage, ZScanPage, StreamEntry,
// StreamResult, StreamPos, XAddOpts, XReadOpts), ScriptSha1, and Client methods
// for Sets, Sorted Sets, Streams, and Scripting (including EvalOrLoad auto-retry
// on NOSCRIPT).
//
// How: encodes commands directly into Client.tx, normalizes both RESP2 flat
// arrays and RESP3 Sets/Maps/nested pairs seamlessly, and computes Lua SHA-1
// digests in pure safe Mk via std.hash.Sha1 without allocations.

import std.encoding
import std.hash
import std.time

const LowerHexDigits: str = "0123456789abcdef"

/// One member-score pair in a Redis Sorted Set (ZSET).
export struct ZMember {
    export score: f64
    export member: str
}

/// Optional flags for ZADD. Zero-valid.
export struct ZAddOpts {
    /// Only add new elements; do not update existing ones (NX).
    export nx: bool
    /// Only update existing elements; do not add new ones (XX).
    export xx: bool
    /// Only update existing elements if new score > current score (GT).
    export gt: bool
    /// Only update existing elements if new score < current score (LT).
    export lt: bool
    /// Return total elements changed (added + updated) instead of added only (CH).
    export ch: bool
}

/// One page returned by Client.SScan.
export struct SScanPage {
    export cursor: str
    export members: []str
}

/// Reports whether the cursor reached "0" (scan complete). O(1).
export SScanPage.Done(&self): bool {
    return self.cursor == "0"
}

/// One page returned by Client.ZScan.
export struct ZScanPage {
    export cursor: str
    export members: []ZMember
}

/// Reports whether the cursor reached "0" (scan complete). O(1).
export ZScanPage.Done(&self): bool {
    return self.cursor == "0"
}

/// One entry in a Redis Stream (`id` plus its ordered field-value pairs).
export struct StreamEntry {
    export id: str
    export values: []FieldValue
}

/// Entries returned for one stream by XREAD / XREADGROUP.
export struct StreamResult {
    export stream: str
    export entries: []StreamEntry
}

/// Stream name and starting ID (e.g. "0-0", "$", ">") for XREAD / XREADGROUP.
export struct StreamPos {
    export stream: str
    export id: str
}

/// Options for Client.XAdd. Zero-valid (none id uses auto-generated "*").
export struct XAddOpts {
    /// Explicit entry ID, or none for auto-generated "*".
    export id: ?str
    /// Optional MAXLEN trim limit (<= 0 omits MAXLEN).
    export max_len: i64
    /// When true with max_len > 0, uses approximate trimming (`MAXLEN ~ N`).
    export approx: bool
    /// When true, does not create the stream if it does not exist (`NOMKSTREAM`).
    export nomkstream: bool
}

/// Options for Client.XRead and Client.XReadGroup. Zero-valid.
export struct XReadOpts {
    /// Maximum entries per stream (`COUNT`, <= 0 omits COUNT).
    export count: i64
    /// Optional blocking timeout (`BLOCK ms`); `some(time.Millis(0))` blocks indefinitely.
    export block: ?time.Duration
    /// For XREADGROUP only: do not add messages to PEL (`NOACK`).
    export noack: bool
}

// EncodeZAddInto encodes ZADD with flags and members directly into dst.
EncodeZAddInto(
    alloc: &Alloc,
    dst: mut HeapList[u8],
    key: str,
    members: []ZMember,
    opts: &ZAddOpts,
): OutOfMemory!void {
    var argc := 2 + 2 * members.Len()
    if opts.nx {
        argc += 1
    } else if opts.xx {
        argc += 1
    }
    if opts.gt {
        argc += 1
    } else if opts.lt {
        argc += 1
    }
    if opts.ch {
        argc += 1
    }
    try AppendArrayHeader(alloc, dst, argc)
    try AppendBulkStr(alloc, dst, "ZADD")
    try AppendBulkStr(alloc, dst, key)
    if opts.nx {
        try AppendBulkStr(alloc, dst, "NX")
    } else if opts.xx {
        try AppendBulkStr(alloc, dst, "XX")
    }
    if opts.gt {
        try AppendBulkStr(alloc, dst, "GT")
    } else if opts.lt {
        try AppendBulkStr(alloc, dst, "LT")
    }
    if opts.ch {
        try AppendBulkStr(alloc, dst, "CH")
    }
    for m in members {
        try AppendBulkF64(alloc, dst, m.score)
        try AppendBulkStr(alloc, dst, m.member)
    }
}

// DecodeZMembers decodes both RESP3 nested pairs (`[[member, score], ...]`)
// and RESP2 flat arrays (`[member, score, ...]`) into []ZMember.
DecodeZMembers(a: &Arena, val: Value into a): Error![]ZMember from a, val {
    items := try val.AsArray()
    if items.Len() == 0 {
        return List[ZMember].New(a).Done()[..]
    }
    // Check whether elements are RESP3 2-element [member, score] arrays.
    nested := match items[0] {
        .Array(..) { true }
        _ { false }
    }
    if nested {
        var out := try List[ZMember].WithCapacity(a, items.Len())
        for item in items {
            pair := try item.AsArray()
            if pair.Len() != 2 {
                fail UnexpectedReply(want: "2-element zset pair", got: "array")
            }
            try out.Push(ZMember(member: try pair[0].AsStr(), score: try pair[1].AsF64()))
        }
        return out.Done()[..]
    }
    if items.Len() % 2 != 0 {
        fail UnexpectedReply(want: "even-length zset array", got: "odd-length array")
    }
    n := items.Len() / 2
    var out := try List[ZMember].WithCapacity(a, n)
    for i in 0..n {
        try out.Push(ZMember(
            member: try items[2 * i].AsStr(),
            score: try items[2 * i + 1].AsF64(),
        ))
    }
    return out.Done()[..]
}

// DecodeStreamEntries decodes an array of `[id, [k0, v0, ...]]` entries.
DecodeStreamEntries(a: &Arena, val: Value into a): Error![]StreamEntry from a, val {
    if val.IsNull() {
        return List[StreamEntry].New(a).Done()[..]
    }
    items := try val.AsArray()
    var out := try List[StreamEntry].WithCapacity(a, items.Len())
    for item in items {
        pair := try item.AsArray()
        if pair.Len() != 2 {
            fail UnexpectedReply(want: "2-element stream entry", got: "array")
        }
        id := try pair[0].AsStr()
        values := try DecodeFieldValues(a, pair[1])
        try out.Push(StreamEntry(id, values))
    }
    return out.Done()[..]
}

// DecodeStreamResults decodes XREAD / XREADGROUP replies in both RESP3 (Map of
// stream -> entries) and RESP2 (Array of [stream, entries]) forms.
DecodeStreamResults(a: &Arena, val: Value into a): Error![]StreamResult from a, val {
    tag := val.KindTag()
    return match val {
        .Null {
            List[StreamResult].New(a).Done()[..]
        }
        .Map(entries) {
            var out := try List[StreamResult].WithCapacity(a, entries.Len())
            for e in entries {
                stream := try e.key.AsStr()
                rows := try DecodeStreamEntries(a, e.value)
                try out.Push(StreamResult(stream, entries: rows))
            }
            out.Done()[..]
        }
        .Array(items) {
            var out := try List[StreamResult].WithCapacity(a, items.Len())
            for item in items {
                pair := try item.AsArray()
                if pair.Len() != 2 {
                    fail UnexpectedReply(want: "2-element stream result", got: "array")
                }
                stream := try pair[0].AsStr()
                rows := try DecodeStreamEntries(a, pair[1])
                try out.Push(StreamResult(stream, entries: rows))
            }
            out.Done()[..]
        }
        .ServerErr(kind, message) { fail ClassifyServerError(kind, message) }
        _ { fail UnexpectedReply(want: "stream map or array", got: KindNameOf(tag)) }
    }
}

// ---------------------------------------------------------------------------
// Set commands
// ---------------------------------------------------------------------------

/// Adds members to set key (`SADD`), returning the number of newly added members.
export Client.SAdd(mut self, io: Io, key: str, members: []str): Error!i64 {
    if members.Len() == 0 {
        return 0
    }
    if self.dirty {
        fail DirtyConn
    }
    self.tx.Clear()
    try EncodeCmdKeyArgs(self.heap.Alloc(), mut self.tx, "SADD", key, members)
    return try self.SendAndExpectInt(io)
}

/// Removes members from set key (`SREM`), returning the count removed.
export Client.SRem(mut self, io: Io, key: str, members: []str): Error!i64 {
    if members.Len() == 0 {
        return 0
    }
    if self.dirty {
        fail DirtyConn
    }
    self.tx.Clear()
    try EncodeCmdKeyArgs(self.heap.Alloc(), mut self.tx, "SREM", key, members)
    return try self.SendAndExpectInt(io)
}

/// Returns all members of set key (`SMEMBERS`) across both RESP2 Arrays and RESP3 Sets.
export Client.SMembers(mut self, a: &Arena, io: Io, key: str): Error![]str from a {
    args: [2]str = ["SMEMBERS", key]
    val := try self.DoStr(a, io, &args)
    return try DecodeStrArray(a, val)
}

/// Reports whether member belongs to set key (`SISMEMBER`).
export Client.SIsMember(mut self, io: Io, key: str, member: str): Error!bool {
    if self.dirty {
        fail DirtyConn
    }
    self.tx.Clear()
    alloc := self.heap.Alloc()
    try AppendArrayHeader(alloc, mut self.tx, 3)
    try AppendBulkStr(alloc, mut self.tx, "SISMEMBER")
    try AppendBulkStr(alloc, mut self.tx, key)
    try AppendBulkStr(alloc, mut self.tx, member)
    return try self.SendAndExpectBool(io)
}

/// Returns the cardinality of set key (`SCARD`).
export Client.SCard(mut self, io: Io, key: str): Error!i64 {
    if self.dirty {
        fail DirtyConn
    }
    self.tx.Clear()
    alloc := self.heap.Alloc()
    try AppendArrayHeader(alloc, mut self.tx, 2)
    try AppendBulkStr(alloc, mut self.tx, "SCARD")
    try AppendBulkStr(alloc, mut self.tx, key)
    return try self.SendAndExpectInt(io)
}

/// Incrementally iterates members of set key (`SSCAN`).
export Client.SScan(
    mut self,
    a: &Arena,
    io: Io,
    key: str,
    cursor: str,
    opts: &ScanOpts,
): Error!SScanPage from a {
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
    try AppendBulkStr(alloc, mut self.tx, "SSCAN")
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
        fail UnexpectedReply(want: "2-element sscan array", got: "array")
    }
    next_cursor := try pair[0].AsStr()
    members := try DecodeStrArray(a, pair[1])
    return SScanPage(cursor: next_cursor, members)
}

// ---------------------------------------------------------------------------
// Sorted Set commands
// ---------------------------------------------------------------------------

/// Adds or updates scored members in sorted set key (`ZADD`).
export Client.ZAdd(
    mut self,
    io: Io,
    key: str,
    members: []ZMember,
    opts: &ZAddOpts,
): Error!i64 {
    if members.Len() == 0 {
        return 0
    }
    if self.dirty {
        fail DirtyConn
    }
    self.tx.Clear()
    try EncodeZAddInto(self.heap.Alloc(), mut self.tx, key, members, opts)
    return try self.SendAndExpectInt(io)
}

/// Removes members from sorted set key (`ZREM`), returning the count removed.
export Client.ZRem(mut self, io: Io, key: str, members: []str): Error!i64 {
    if members.Len() == 0 {
        return 0
    }
    if self.dirty {
        fail DirtyConn
    }
    self.tx.Clear()
    try EncodeCmdKeyArgs(self.heap.Alloc(), mut self.tx, "ZREM", key, members)
    return try self.SendAndExpectInt(io)
}

/// Returns members in the inclusive rank range `[start..=stop]` (`ZRANGE`).
export Client.ZRange(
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
    try AppendBulkStr(alloc, mut self.tx, "ZRANGE")
    try AppendBulkStr(alloc, mut self.tx, key)
    try AppendBulkI64(alloc, mut self.tx, start)
    try AppendBulkI64(alloc, mut self.tx, stop)
    val := try self.SendAndRead(a, io)
    return try DecodeStrArray(a, val)
}

/// Returns members with scores in `[start..=stop]` (`ZRANGE ... WITHSCORES`)
/// across both RESP2 flat arrays and RESP3 nested pairs.
export Client.ZRangeWithScores(
    mut self,
    a: &Arena,
    io: Io,
    key: str,
    start: i64,
    stop: i64,
): Error![]ZMember from a {
    if self.dirty {
        fail DirtyConn
    }
    self.tx.Clear()
    alloc := self.heap.Alloc()
    try AppendArrayHeader(alloc, mut self.tx, 5)
    try AppendBulkStr(alloc, mut self.tx, "ZRANGE")
    try AppendBulkStr(alloc, mut self.tx, key)
    try AppendBulkI64(alloc, mut self.tx, start)
    try AppendBulkI64(alloc, mut self.tx, stop)
    try AppendBulkStr(alloc, mut self.tx, "WITHSCORES")
    val := try self.SendAndRead(a, io)
    return try DecodeZMembers(a, val)
}

/// Returns the score of member in sorted set key (`ZSCORE`), or none if absent.
export Client.ZScore(mut self, io: Io, key: str, member: str): Error!?f64 {
    if self.dirty {
        fail DirtyConn
    }
    self.tx.Clear()
    alloc := self.heap.Alloc()
    try AppendArrayHeader(alloc, mut self.tx, 3)
    try AppendBulkStr(alloc, mut self.tx, "ZSCORE")
    try AppendBulkStr(alloc, mut self.tx, key)
    try AppendBulkStr(alloc, mut self.tx, member)
    var scratch := try Arena.New(self.heap)
    defer scratch.Free()
    val := try self.SendAndRead(&scratch, io)
    if val.IsNull() {
        return none
    }
    return some(try val.AsF64())
}

/// Returns the 0-based ascending rank of member (`ZRANK`), or none if absent.
export Client.ZRank(mut self, io: Io, key: str, member: str): Error!?i64 {
    if self.dirty {
        fail DirtyConn
    }
    self.tx.Clear()
    alloc := self.heap.Alloc()
    try AppendArrayHeader(alloc, mut self.tx, 3)
    try AppendBulkStr(alloc, mut self.tx, "ZRANK")
    try AppendBulkStr(alloc, mut self.tx, key)
    try AppendBulkStr(alloc, mut self.tx, member)
    var scratch := try Arena.New(self.heap)
    defer scratch.Free()
    val := try self.SendAndRead(&scratch, io)
    if val.IsNull() {
        return none
    }
    return some(try val.AsInt())
}

/// Returns the cardinality of sorted set key (`ZCARD`).
export Client.ZCard(mut self, io: Io, key: str): Error!i64 {
    if self.dirty {
        fail DirtyConn
    }
    self.tx.Clear()
    alloc := self.heap.Alloc()
    try AppendArrayHeader(alloc, mut self.tx, 2)
    try AppendBulkStr(alloc, mut self.tx, "ZCARD")
    try AppendBulkStr(alloc, mut self.tx, key)
    return try self.SendAndExpectInt(io)
}

/// Increments the score of member by delta (`ZINCRBY`), returning the new score.
export Client.ZIncrBy(mut self, io: Io, key: str, delta: f64, member: str): Error!f64 {
    if self.dirty {
        fail DirtyConn
    }
    self.tx.Clear()
    alloc := self.heap.Alloc()
    try AppendArrayHeader(alloc, mut self.tx, 4)
    try AppendBulkStr(alloc, mut self.tx, "ZINCRBY")
    try AppendBulkStr(alloc, mut self.tx, key)
    try AppendBulkF64(alloc, mut self.tx, delta)
    try AppendBulkStr(alloc, mut self.tx, member)
    return try self.SendAndExpectF64(io)
}

/// Incrementally iterates members and scores of sorted set key (`ZSCAN`).
export Client.ZScan(
    mut self,
    a: &Arena,
    io: Io,
    key: str,
    cursor: str,
    opts: &ScanOpts,
): Error!ZScanPage from a {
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
    try AppendBulkStr(alloc, mut self.tx, "ZSCAN")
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
        fail UnexpectedReply(want: "2-element zscan array", got: "array")
    }
    next_cursor := try pair[0].AsStr()
    members := try DecodeZMembers(a, pair[1])
    return ZScanPage(cursor: next_cursor, members)
}

// ---------------------------------------------------------------------------
// Stream commands
// ---------------------------------------------------------------------------

/// Appends an entry to stream (`XADD`), returning the assigned entry ID in a.
export Client.XAdd(
    mut self,
    a: &Arena,
    io: Io,
    stream: str,
    opts: &XAddOpts,
    values: []FieldValue,
): Error!str from a {
    if values.Len() == 0 {
        fail ProtocolError(detail: "XADD requires at least one field-value pair")
    }
    if self.dirty {
        fail DirtyConn
    }
    self.tx.Clear()
    alloc := self.heap.Alloc()
    var argc := 3 + 2 * values.Len()
    if opts.nomkstream {
        argc += 1
    }
    if opts.max_len > 0 {
        argc += if opts.approx { 3 } else { 2 }
    }
    try AppendArrayHeader(alloc, mut self.tx, argc)
    try AppendBulkStr(alloc, mut self.tx, "XADD")
    try AppendBulkStr(alloc, mut self.tx, stream)
    if opts.nomkstream {
        try AppendBulkStr(alloc, mut self.tx, "NOMKSTREAM")
    }
    if opts.max_len > 0 {
        try AppendBulkStr(alloc, mut self.tx, "MAXLEN")
        if opts.approx {
            try AppendBulkStr(alloc, mut self.tx, "~")
        }
        try AppendBulkI64(alloc, mut self.tx, opts.max_len)
    }
    entry_id := OptStrText(opts.id)
    try AppendBulkStr(alloc, mut self.tx, if entry_id.Len() > 0 { entry_id } else { "*" })
    for f in values {
        try AppendBulkStr(alloc, mut self.tx, f.field)
        try AppendBulkStr(alloc, mut self.tx, f.value)
    }
    val := try self.SendAndRead(a, io)
    return try val.AsStr()
}

/// Returns entries between start and end inclusive (`XRANGE`, optional count > 0).
export Client.XRange(
    mut self,
    a: &Arena,
    io: Io,
    stream: str,
    start: str,
    end: str,
    count: i64,
): Error![]StreamEntry from a {
    if self.dirty {
        fail DirtyConn
    }
    self.tx.Clear()
    alloc := self.heap.Alloc()
    argc := if count > 0 { 6 } else { 4 }
    try AppendArrayHeader(alloc, mut self.tx, argc)
    try AppendBulkStr(alloc, mut self.tx, "XRANGE")
    try AppendBulkStr(alloc, mut self.tx, stream)
    try AppendBulkStr(alloc, mut self.tx, start)
    try AppendBulkStr(alloc, mut self.tx, end)
    if count > 0 {
        try AppendBulkStr(alloc, mut self.tx, "COUNT")
        try AppendBulkI64(alloc, mut self.tx, count)
    }
    val := try self.SendAndRead(a, io)
    return try DecodeStreamEntries(a, val)
}

/// Reads entries from one or more streams (`XREAD`) across both RESP2 and RESP3.
export Client.XRead(
    mut self,
    a: &Arena,
    io: Io,
    streams: []StreamPos,
    opts: &XReadOpts,
): Error![]StreamResult from a {
    if streams.Len() == 0 {
        return List[StreamResult].New(a).Done()[..]
    }
    if self.dirty {
        fail DirtyConn
    }
    self.tx.Clear()
    alloc := self.heap.Alloc()
    var argc := 2 + 2 * streams.Len()
    if opts.count > 0 {
        argc += 2
    }
    if opts.block.IsSome() {
        argc += 2
    }
    try AppendArrayHeader(alloc, mut self.tx, argc)
    try AppendBulkStr(alloc, mut self.tx, "XREAD")
    if opts.count > 0 {
        try AppendBulkStr(alloc, mut self.tx, "COUNT")
        try AppendBulkI64(alloc, mut self.tx, opts.count)
    }
    if d := opts.block {
        try AppendBulkStr(alloc, mut self.tx, "BLOCK")
        try AppendBulkI64(alloc, mut self.tx, DurationMillis(d))
    }
    try AppendBulkStr(alloc, mut self.tx, "STREAMS")
    for s in streams {
        try AppendBulkStr(alloc, mut self.tx, s.stream)
    }
    for s in streams {
        try AppendBulkStr(alloc, mut self.tx, s.id)
    }
    val := try self.SendAndRead(a, io)
    return try DecodeStreamResults(a, val)
}

/// Returns the number of entries in stream (`XLEN`).
export Client.XLen(mut self, io: Io, stream: str): Error!i64 {
    if self.dirty {
        fail DirtyConn
    }
    self.tx.Clear()
    alloc := self.heap.Alloc()
    try AppendArrayHeader(alloc, mut self.tx, 2)
    try AppendBulkStr(alloc, mut self.tx, "XLEN")
    try AppendBulkStr(alloc, mut self.tx, stream)
    return try self.SendAndExpectInt(io)
}

/// Creates a consumer group on stream (`XGROUP CREATE stream group id [MKSTREAM]`).
/// Fails with BusyGroup when the group already exists.
export Client.XGroupCreate(
    mut self,
    io: Io,
    stream: str,
    group: str,
    id: str,
    mkstream: bool,
): Error!void {
    if self.dirty {
        fail DirtyConn
    }
    self.tx.Clear()
    alloc := self.heap.Alloc()
    argc := if mkstream { 6 } else { 5 }
    try AppendArrayHeader(alloc, mut self.tx, argc)
    try AppendBulkStr(alloc, mut self.tx, "XGROUP")
    try AppendBulkStr(alloc, mut self.tx, "CREATE")
    try AppendBulkStr(alloc, mut self.tx, stream)
    try AppendBulkStr(alloc, mut self.tx, group)
    try AppendBulkStr(alloc, mut self.tx, id)
    if mkstream {
        try AppendBulkStr(alloc, mut self.tx, "MKSTREAM")
    }
    try self.SendAndExpectOk(io)
}

/// Reads entries as a consumer group member (`XREADGROUP GROUP group consumer ...`).
export Client.XReadGroup(
    mut self,
    a: &Arena,
    io: Io,
    group: str,
    consumer: str,
    streams: []StreamPos,
    opts: &XReadOpts,
): Error![]StreamResult from a {
    if streams.Len() == 0 {
        return List[StreamResult].New(a).Done()[..]
    }
    if self.dirty {
        fail DirtyConn
    }
    self.tx.Clear()
    alloc := self.heap.Alloc()
    var argc := 5 + 2 * streams.Len()
    if opts.count > 0 {
        argc += 2
    }
    if opts.block.IsSome() {
        argc += 2
    }
    if opts.noack {
        argc += 1
    }
    try AppendArrayHeader(alloc, mut self.tx, argc)
    try AppendBulkStr(alloc, mut self.tx, "XREADGROUP")
    try AppendBulkStr(alloc, mut self.tx, "GROUP")
    try AppendBulkStr(alloc, mut self.tx, group)
    try AppendBulkStr(alloc, mut self.tx, consumer)
    if opts.count > 0 {
        try AppendBulkStr(alloc, mut self.tx, "COUNT")
        try AppendBulkI64(alloc, mut self.tx, opts.count)
    }
    if d := opts.block {
        try AppendBulkStr(alloc, mut self.tx, "BLOCK")
        try AppendBulkI64(alloc, mut self.tx, DurationMillis(d))
    }
    if opts.noack {
        try AppendBulkStr(alloc, mut self.tx, "NOACK")
    }
    try AppendBulkStr(alloc, mut self.tx, "STREAMS")
    for s in streams {
        try AppendBulkStr(alloc, mut self.tx, s.stream)
    }
    for s in streams {
        try AppendBulkStr(alloc, mut self.tx, s.id)
    }
    val := try self.SendAndRead(a, io)
    return try DecodeStreamResults(a, val)
}

/// Acknowledges processed messages in a stream consumer group (`XACK`).
export Client.XAck(mut self, io: Io, stream: str, group: str, ids: []str): Error!i64 {
    if ids.Len() == 0 {
        return 0
    }
    if self.dirty {
        fail DirtyConn
    }
    self.tx.Clear()
    alloc := self.heap.Alloc()
    try AppendArrayHeader(alloc, mut self.tx, 3 + ids.Len())
    try AppendBulkStr(alloc, mut self.tx, "XACK")
    try AppendBulkStr(alloc, mut self.tx, stream)
    try AppendBulkStr(alloc, mut self.tx, group)
    for id in ids {
        try AppendBulkStr(alloc, mut self.tx, id)
    }
    return try self.SendAndExpectInt(io)
}

// ---------------------------------------------------------------------------
// Lua scripting commands
// ---------------------------------------------------------------------------

// Sha1HexStack formats the 20-byte SHA-1 digest of script into a 40-byte stack buffer.
Sha1HexStack(script: str, dst: mut [40]u8) {
    digest := hash.Sha1(script.AsBytes())
    hex := LowerHexDigits.AsBytes()
    for i in 0..20 {
        b := digest[i]
        dst[2 * i] = hex[int(b >> 4)]
        dst[2 * i + 1] = hex[int(b & 15)]
    }
}

/// Returns the lowercase 40-character SHA-1 digest Redis uses for EVALSHA in a.
export ScriptSha1(a: &Arena, script: str): OutOfMemory!str from a {
    digest := hash.Sha1(script.AsBytes())
    return try encoding.HexEncode(a, &digest)
}

// EvalExec sends EVAL or EVALSHA with keys and typed args.
Client.EvalExec(
    mut self,
    a: &Arena,
    io: Io,
    cmd: str,
    script_or_sha: str,
    keys: []str,
    args: []Arg,
): Error!Value from a {
    if self.dirty {
        fail DirtyConn
    }
    self.tx.Clear()
    alloc := self.heap.Alloc()
    try AppendArrayHeader(alloc, mut self.tx, 3 + keys.Len() + args.Len())
    try AppendBulkStr(alloc, mut self.tx, cmd)
    try AppendBulkStr(alloc, mut self.tx, script_or_sha)
    try AppendBulkI64(alloc, mut self.tx, i64(keys.Len()))
    for k in keys {
        try AppendBulkStr(alloc, mut self.tx, k)
    }
    for arg in args {
        try AppendArg(alloc, mut self.tx, arg)
    }
    return try self.SendAndRead(a, io)
}

/// Evaluates a Lua script server-side (`EVAL`).
export Client.Eval(
    mut self,
    a: &Arena,
    io: Io,
    script: str,
    keys: []str,
    args: []Arg,
): Error!Value from a {
    return try self.EvalExec(a, io, "EVAL", script, keys, args)
}

/// Evaluates a cached Lua script by its SHA-1 digest (`EVALSHA`).
/// Fails with NoScript if the script is not cached on the server.
export Client.EvalSha(
    mut self,
    a: &Arena,
    io: Io,
    sha1: str,
    keys: []str,
    args: []Arg,
): Error!Value from a {
    return try self.EvalExec(a, io, "EVALSHA", sha1, keys, args)
}

/// Loads a Lua script into the server script cache (`SCRIPT LOAD`) and returns
/// its 40-character SHA-1 digest in a.
export Client.ScriptLoad(mut self, a: &Arena, io: Io, script: str): Error!str from a {
    args: [3]str = ["SCRIPT", "LOAD", script]
    val := try self.DoStr(a, io, &args)
    return try val.AsStr()
}

/// Evaluates script via EVALSHA first; if Redis responds with NOSCRIPT,
/// automatically runs SCRIPT LOAD and retries EVALSHA once.
export Client.EvalOrLoad(
    mut self,
    a: &Arena,
    io: Io,
    script: str,
    keys: []str,
    args: []Arg,
): Error!Value from a {
    var sha_buf: [40]u8 = [0; 40]
    Sha1HexStack(script, mut sha_buf)
    sha := str.From(&sha_buf).Must()
    return self.EvalSha(a, io, sha, keys, args) else e {
        if !IsNoScript(e) {
            fail e
        }
        var scratch := try a.Sub()
        defer scratch.Free()
        loaded := try self.ScriptLoad(&scratch, io, script)
        return try self.EvalSha(a, io, loaded, keys, args)
    }
}
