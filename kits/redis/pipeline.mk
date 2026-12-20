// Why: batching N Redis commands into a single write flush and buffered decode
// loop cuts network round-trips from N to 1, giving 10x-50x higher throughput.
//
// What: Pipeline (linear view struct borrowing mut Client), Client.Pipeline,
// typed queueing methods (Cmd, CmdStr, Ping, Get, Set, SetBytes, Del, Incr,
// IncrBy, Expire, HGet, HSet, LPush, RPush, SAdd, ZAdd), Len, Bytes, Flush, Exec, ExecBounded and Discard.
//
// How: queueing methods append binary-safe RESP commands directly into
// Client.tx with zero syscalls; Exec performs one WriteAll flush followed by N
// buffered ReadNonPushReply reads, preserving per-command Redis errors as
// Value.ServerErr inside the returned []Value slice.

import std.time

/// A batched Redis command pipeline borrowing a Client exclusively until
/// consumed by Exec, ExecBounded, Flush or Discard. A failed queueing
/// operation preserves the preceding commands and their count.
export linear view struct Pipeline {
    client: mut Client
    count: int
}

/// Starts a new command pipeline on self. While the Pipeline lives, self is
/// exclusively borrowed so no interleaved commands can corrupt the batch.
export Client.Pipeline(mut self): Pipeline from self {
    self.tx.Clear()
    return Pipeline(client: self, count: 0)
}

/// Returns the number of commands currently queued in this pipeline. O(1).
export Pipeline.Len(&self): int {
    return self.count
}

/// Queues an arbitrary command with typed Arg values (zero syscalls).
export Pipeline.Cmd(mut self, args: []Arg): Error!void {
    if args.Len() == 0 {
        fail ProtocolError(detail: "empty Redis command in pipeline")
    }
    try EncodeCommand(self.client.heap.Alloc(), mut self.client.tx, args)
    self.count += 1
}

/// Queues an arbitrary command with string arguments (zero syscalls).
export Pipeline.CmdStr(mut self, args: []str): Error!void {
    if args.Len() == 0 {
        fail ProtocolError(detail: "empty Redis command in pipeline")
    }
    try EncodeStrCommand(self.client.heap.Alloc(), mut self.client.tx, args)
    self.count += 1
}

/// Queues PING.
export Pipeline.Ping(mut self): OutOfMemory!void {
    alloc := self.client.heap.Alloc()
    mark := self.client.tx.Len()
    onerr self.client.tx.Truncate(mark)
    try AppendArrayHeader(alloc, mut self.client.tx, 1)
    try AppendBulkStr(alloc, mut self.client.tx, "PING")
    self.count += 1
}

/// Queues `GET key`.
export Pipeline.Get(mut self, key: str): OutOfMemory!void {
    alloc := self.client.heap.Alloc()
    mark := self.client.tx.Len()
    onerr self.client.tx.Truncate(mark)
    try AppendArrayHeader(alloc, mut self.client.tx, 2)
    try AppendBulkStr(alloc, mut self.client.tx, "GET")
    try AppendBulkStr(alloc, mut self.client.tx, key)
    self.count += 1
}

/// Queues `SET key value [opts]`.
export Pipeline.Set(mut self, key: str, value: str, opts: &SetOpts): Error!void {
    try self.SetBytes(key, value.AsBytes(), opts)
}

/// Queues binary-safe `SET key bytes [opts]`.
export Pipeline.SetBytes(mut self, key: str, value: []u8, opts: &SetOpts): Error!void {
    mark := self.client.tx.Len()
    onerr self.client.tx.Truncate(mark)
    try EncodeSetInto(self.client.heap.Alloc(), mut self.client.tx, key, value, opts)
    self.count += 1
}

/// Queues `DEL keys...`. No-op if keys is empty.
export Pipeline.Del(mut self, keys: []str): OutOfMemory!void {
    if keys.Len() == 0 {
        return
    }
    mark := self.client.tx.Len()
    onerr self.client.tx.Truncate(mark)
    try EncodeCmdKeys(self.client.heap.Alloc(), mut self.client.tx, "DEL", keys)
    self.count += 1
}

/// Queues `INCR key`.
export Pipeline.Incr(mut self, key: str): OutOfMemory!void {
    alloc := self.client.heap.Alloc()
    mark := self.client.tx.Len()
    onerr self.client.tx.Truncate(mark)
    try AppendArrayHeader(alloc, mut self.client.tx, 2)
    try AppendBulkStr(alloc, mut self.client.tx, "INCR")
    try AppendBulkStr(alloc, mut self.client.tx, key)
    self.count += 1
}

/// Queues `INCRBY key delta`.
export Pipeline.IncrBy(mut self, key: str, delta: i64): OutOfMemory!void {
    alloc := self.client.heap.Alloc()
    mark := self.client.tx.Len()
    onerr self.client.tx.Truncate(mark)
    try AppendArrayHeader(alloc, mut self.client.tx, 3)
    try AppendBulkStr(alloc, mut self.client.tx, "INCRBY")
    try AppendBulkStr(alloc, mut self.client.tx, key)
    try AppendBulkI64(alloc, mut self.client.tx, delta)
    self.count += 1
}

/// Queues `EXPIRE key ttl`.
export Pipeline.Expire(mut self, key: str, ttl: time.Duration): OutOfMemory!void {
    alloc := self.client.heap.Alloc()
    mark := self.client.tx.Len()
    onerr self.client.tx.Truncate(mark)
    try AppendArrayHeader(alloc, mut self.client.tx, 3)
    try AppendBulkStr(alloc, mut self.client.tx, "EXPIRE")
    try AppendBulkStr(alloc, mut self.client.tx, key)
    try AppendBulkI64(alloc, mut self.client.tx, DurationSecs(ttl))
    self.count += 1
}

/// Queues `HGET key field`.
export Pipeline.HGet(mut self, key: str, field: str): OutOfMemory!void {
    alloc := self.client.heap.Alloc()
    mark := self.client.tx.Len()
    onerr self.client.tx.Truncate(mark)
    try AppendArrayHeader(alloc, mut self.client.tx, 3)
    try AppendBulkStr(alloc, mut self.client.tx, "HGET")
    try AppendBulkStr(alloc, mut self.client.tx, key)
    try AppendBulkStr(alloc, mut self.client.tx, field)
    self.count += 1
}

/// Queues `HSET key field value`.
export Pipeline.HSet(mut self, key: str, field: str, value: str): OutOfMemory!void {
    alloc := self.client.heap.Alloc()
    mark := self.client.tx.Len()
    onerr self.client.tx.Truncate(mark)
    try AppendArrayHeader(alloc, mut self.client.tx, 4)
    try AppendBulkStr(alloc, mut self.client.tx, "HSET")
    try AppendBulkStr(alloc, mut self.client.tx, key)
    try AppendBulkStr(alloc, mut self.client.tx, field)
    try AppendBulkStr(alloc, mut self.client.tx, value)
    self.count += 1
}

/// Queues `LPUSH key values...`. No-op if values is empty.
export Pipeline.LPush(mut self, key: str, values: []str): OutOfMemory!void {
    if values.Len() == 0 {
        return
    }
    mark := self.client.tx.Len()
    onerr self.client.tx.Truncate(mark)
    try EncodeCmdKeyArgs(self.client.heap.Alloc(), mut self.client.tx, "LPUSH", key, values)
    self.count += 1
}

/// Queues `RPUSH key values...`. No-op if values is empty.
export Pipeline.RPush(mut self, key: str, values: []str): OutOfMemory!void {
    if values.Len() == 0 {
        return
    }
    mark := self.client.tx.Len()
    onerr self.client.tx.Truncate(mark)
    try EncodeCmdKeyArgs(self.client.heap.Alloc(), mut self.client.tx, "RPUSH", key, values)
    self.count += 1
}

/// Queues `SADD key members...`. No-op if members is empty.
export Pipeline.SAdd(mut self, key: str, members: []str): OutOfMemory!void {
    if members.Len() == 0 {
        return
    }
    mark := self.client.tx.Len()
    onerr self.client.tx.Truncate(mark)
    try EncodeCmdKeyArgs(self.client.heap.Alloc(), mut self.client.tx, "SADD", key, members)
    self.count += 1
}

/// Queues `ZADD key [opts] score member ...`. No-op if members is empty.
export Pipeline.ZAdd(
    mut self,
    key: str,
    members: []ZMember,
    opts: &ZAddOpts,
): OutOfMemory!void {
    if members.Len() == 0 {
        return
    }
    mark := self.client.tx.Len()
    onerr self.client.tx.Truncate(mark)
    try EncodeZAddInto(self.client.heap.Alloc(), mut self.client.tx, key, members, opts)
    self.count += 1
}

/// Number of encoded request bytes currently queued. O(1), no allocation.
/// Check this and Len between commands to choose when to flush.
export Pipeline.Bytes(&self): int {
    return self.client.tx.Len()
}

// Every command reply is at least three bytes long. Check this before
// reserving the result slice or sending the first command.
CheckAllowance(count: int, limit: int): ReplyLimit!void {
    if limit < 0 || count > limit / 3 {
        fail ReplyLimit
    }
}

Client.SendBatch(mut self, io: Io, limit: int): Error!void {
    if self.dirty {
        fail DirtyConn
    }
    self.dirty = true
    defer self.tx.Clear()
    try self.transport.WriteAll(io, self.tx.Items())
    self.rx.left = limit
}

Client.EndBatch(mut self) {
    self.rx.left = UnlimitedReplies
    self.dirty = false
    self.ShrinkIdleBuffers()
}

Client.ExecPipeline(mut self, count: int, a: &Arena, io: Io, limit: int): Error![]Value from a {
    if count == 0 {
        self.tx.Clear()
        return List[Value].New(a).Done()[..]
    }
    if self.dirty {
        fail DirtyConn
    }
    var out := try List[Value].WithCapacity(a, count)
    try self.SendBatch(io, limit)
    for _ in 0..count {
        v := try self.ReadNonPushReply(a, io)
        try out.Push(v)
    }
    self.EndBatch()
    return out.Done()[..]
}

/// Send once and return all replies in command order, allocated in a.
/// Redis command errors remain Value.ServerErr entries. On failure call
/// Discard. Use ExecBounded to limit total wire bytes across all replies.
export Pipeline.Exec(self, a: &Arena, io: Io): Error![]Value from a {
    res := try self.client.ExecPipeline(self.count, a, io, UnlimitedReplies)
    Pipeline(..) := self
    return res
}

/// Like Exec with a nonnegative cumulative limit on RESP reply bytes.
/// ReplyLimit before sending leaves the client clean. Any failure after
/// sending leaves it dirty. On failure call Discard. Work and storage in
/// a are linear in command count and decoded data, including value nodes.
export Pipeline.ExecBounded(self, a: &Arena, io: Io, max_bytes: int): ReplyError![]Value from a {
    try CheckAllowance(self.count, max_bytes)
    res := self.client.ExecPipeline(self.count, a, io, max_bytes) else e {
        fail self.client.rx.ReplyFailure(e)
    }
    Pipeline(..) := self
    return res
}

/// Clears any unsent queued commands and releases the borrow on Client.
export Pipeline.Discard(self) {
    Pipeline(client, ..) := self
    client.tx.Clear()
    client.ShrinkIdleBuffers()
}
