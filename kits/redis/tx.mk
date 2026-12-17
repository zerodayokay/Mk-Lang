// Why: Redis optimistic locking (WATCH + MULTI + EXEC) requires exclusive
// control of one connection so concurrent operations cannot slip into the
// transaction and aborted/failed transactions are always cleanly discarded.
//
// What: Client.Watch, Client.Unwatch, Client.Multi, and linear Tx with queued
// commands, Len, Exec (returning none on WATCH conflict abort), Discard, and
// DiscardOrIgnore (designed for `onerr tx.DiscardOrIgnore(io)`).
//
// How: Multi sends MULTI and verifies +OK before returning a Tx borrowing
// mut Client; every queued command verifies Redis's +QUEUED reply; Exec sends
// EXEC and decodes Null as none (conflict) or Array as some([]Value).

/// Watches keys for optimistic transaction locking (`WATCH`).
export Client.Watch(mut self, io: Io, keys: []str): Error!void {
    if keys.Len() == 0 {
        return
    }
    if self.dirty {
        fail DirtyConn
    }
    self.tx.Clear()
    try EncodeCmdKeys(self.heap.Alloc(), mut self.tx, "WATCH", keys)
    try self.SendAndExpectOk(io)
}

/// Clears all watched keys on this connection (`UNWATCH`).
export Client.Unwatch(mut self, io: Io): Error!void {
    if self.dirty {
        fail DirtyConn
    }
    self.tx.Clear()
    alloc := self.heap.Alloc()
    try AppendArrayHeader(alloc, mut self.tx, 1)
    try AppendBulkStr(alloc, mut self.tx, "UNWATCH")
    try self.SendAndExpectOk(io)
}

/// An active Redis MULTI/EXEC transaction borrowing Client exclusively.
/// Linear: end with Exec, Discard, or DiscardOrIgnore (e.g. `onerr tx.DiscardOrIgnore(io)`).
export linear view struct Tx {
    client: mut Client
    queued: int
}

/// Begins a Redis transaction (`MULTI`), verifying +OK before returning Tx.
export Client.Multi(mut self, io: Io): Error!Tx from self {
    if self.dirty {
        fail DirtyConn
    }
    self.tx.Clear()
    alloc := self.heap.Alloc()
    try AppendArrayHeader(alloc, mut self.tx, 1)
    try AppendBulkStr(alloc, mut self.tx, "MULTI")
    try self.SendAndExpectOk(io)
    return Tx(client: self, queued: 0)
}

/// Returns the number of commands queued inside this transaction. O(1).
export Tx.Len(&self): int {
    return self.queued
}

// SendQueued flushes self.client.tx and verifies Redis's +QUEUED acknowledgement.
Tx.SendQueued(mut self, io: Io): Error!void {
    var scratch := try Arena.New(self.client.heap)
    defer scratch.Free()
    val := try self.client.SendAndRead(&scratch, io)
    s := try val.AsStr()
    if s != "QUEUED" {
        fail UnexpectedReply(want: "QUEUED", got: "string")
    }
    self.queued += 1
}

/// Queues an arbitrary typed command inside the MULTI block and verifies +QUEUED.
export Tx.Cmd(mut self, io: Io, args: []Arg): Error!void {
    if args.Len() == 0 {
        fail ProtocolError(detail: "empty Redis command in transaction")
    }
    if self.client.dirty {
        fail DirtyConn
    }
    self.client.tx.Clear()
    try EncodeCommand(self.client.heap.Alloc(), mut self.client.tx, args)
    try self.SendQueued(io)
}

/// Queues an arbitrary string command inside the MULTI block and verifies +QUEUED.
export Tx.CmdStr(mut self, io: Io, args: []str): Error!void {
    if args.Len() == 0 {
        fail ProtocolError(detail: "empty Redis command in transaction")
    }
    if self.client.dirty {
        fail DirtyConn
    }
    self.client.tx.Clear()
    try EncodeStrCommand(self.client.heap.Alloc(), mut self.client.tx, args)
    try self.SendQueued(io)
}

/// Queues `GET key` inside the transaction.
export Tx.Get(mut self, io: Io, key: str): Error!void {
    if self.client.dirty {
        fail DirtyConn
    }
    self.client.tx.Clear()
    alloc := self.client.heap.Alloc()
    try AppendArrayHeader(alloc, mut self.client.tx, 2)
    try AppendBulkStr(alloc, mut self.client.tx, "GET")
    try AppendBulkStr(alloc, mut self.client.tx, key)
    try self.SendQueued(io)
}

/// Queues `SET key value [opts]` inside the transaction.
export Tx.Set(mut self, io: Io, key: str, value: str, opts: &SetOpts): Error!void {
    if self.client.dirty {
        fail DirtyConn
    }
    self.client.tx.Clear()
    try EncodeSetInto(self.client.heap.Alloc(), mut self.client.tx, key, value.AsBytes(), opts)
    try self.SendQueued(io)
}

/// Queues `DEL keys...` inside the transaction.
export Tx.Del(mut self, io: Io, keys: []str): Error!void {
    if keys.Len() == 0 {
        return
    }
    if self.client.dirty {
        fail DirtyConn
    }
    self.client.tx.Clear()
    try EncodeCmdKeys(self.client.heap.Alloc(), mut self.client.tx, "DEL", keys)
    try self.SendQueued(io)
}

/// Queues `INCR key` inside the transaction.
export Tx.Incr(mut self, io: Io, key: str): Error!void {
    if self.client.dirty {
        fail DirtyConn
    }
    self.client.tx.Clear()
    alloc := self.client.heap.Alloc()
    try AppendArrayHeader(alloc, mut self.client.tx, 2)
    try AppendBulkStr(alloc, mut self.client.tx, "INCR")
    try AppendBulkStr(alloc, mut self.client.tx, key)
    try self.SendQueued(io)
}

/// Queues `INCRBY key delta` inside the transaction.
export Tx.IncrBy(mut self, io: Io, key: str, delta: i64): Error!void {
    if self.client.dirty {
        fail DirtyConn
    }
    self.client.tx.Clear()
    alloc := self.client.heap.Alloc()
    try AppendArrayHeader(alloc, mut self.client.tx, 3)
    try AppendBulkStr(alloc, mut self.client.tx, "INCRBY")
    try AppendBulkStr(alloc, mut self.client.tx, key)
    try AppendBulkI64(alloc, mut self.client.tx, delta)
    try self.SendQueued(io)
}

/// Queues `HGET key field` inside the transaction.
export Tx.HGet(mut self, io: Io, key: str, field: str): Error!void {
    if self.client.dirty {
        fail DirtyConn
    }
    self.client.tx.Clear()
    alloc := self.client.heap.Alloc()
    try AppendArrayHeader(alloc, mut self.client.tx, 3)
    try AppendBulkStr(alloc, mut self.client.tx, "HGET")
    try AppendBulkStr(alloc, mut self.client.tx, key)
    try AppendBulkStr(alloc, mut self.client.tx, field)
    try self.SendQueued(io)
}

/// Queues `HSET key field value` inside the transaction.
export Tx.HSet(mut self, io: Io, key: str, field: str, value: str): Error!void {
    if self.client.dirty {
        fail DirtyConn
    }
    self.client.tx.Clear()
    alloc := self.client.heap.Alloc()
    try AppendArrayHeader(alloc, mut self.client.tx, 4)
    try AppendBulkStr(alloc, mut self.client.tx, "HSET")
    try AppendBulkStr(alloc, mut self.client.tx, key)
    try AppendBulkStr(alloc, mut self.client.tx, field)
    try AppendBulkStr(alloc, mut self.client.tx, value)
    try self.SendQueued(io)
}

/// Queues `LPUSH key values...` inside the transaction.
export Tx.LPush(mut self, io: Io, key: str, values: []str): Error!void {
    if values.Len() == 0 {
        return
    }
    if self.client.dirty {
        fail DirtyConn
    }
    self.client.tx.Clear()
    try EncodeCmdKeyArgs(self.client.heap.Alloc(), mut self.client.tx, "LPUSH", key, values)
    try self.SendQueued(io)
}

/// Queues `RPUSH key values...` inside the transaction.
export Tx.RPush(mut self, io: Io, key: str, values: []str): Error!void {
    if values.Len() == 0 {
        return
    }
    if self.client.dirty {
        fail DirtyConn
    }
    self.client.tx.Clear()
    try EncodeCmdKeyArgs(self.client.heap.Alloc(), mut self.client.tx, "RPUSH", key, values)
    try self.SendQueued(io)
}

/// Queues `SADD key members...` inside the transaction.
export Tx.SAdd(mut self, io: Io, key: str, members: []str): Error!void {
    if members.Len() == 0 {
        return
    }
    if self.client.dirty {
        fail DirtyConn
    }
    self.client.tx.Clear()
    try EncodeCmdKeyArgs(self.client.heap.Alloc(), mut self.client.tx, "SADD", key, members)
    try self.SendQueued(io)
}

/// Queues `ZADD key [opts] score member ...` inside the transaction.
export Tx.ZAdd(
    mut self,
    io: Io,
    key: str,
    members: []ZMember,
    opts: &ZAddOpts,
): Error!void {
    if members.Len() == 0 {
        return
    }
    if self.client.dirty {
        fail DirtyConn
    }
    self.client.tx.Clear()
    try EncodeZAddInto(self.client.heap.Alloc(), mut self.client.tx, key, members, opts)
    try self.SendQueued(io)
}

// ExecTx sends EXEC and returns none on WATCH conflict abort or some([]Value)
// on commit.
Client.ExecTx(mut self, a: &Arena, io: Io): Error!?[]Value from a {
    if self.dirty {
        fail DirtyConn
    }
    self.tx.Clear()
    alloc := self.heap.Alloc()
    try AppendArrayHeader(alloc, mut self.tx, 1)
    try AppendBulkStr(alloc, mut self.tx, "EXEC")
    val := try self.SendAndRead(a, io)
    if val.IsNull() {
        return none
    }
    return some(try val.AsArray())
}

// DiscardTx sends DISCARD and verifies +OK.
Client.DiscardTx(mut self, io: Io): Error!void {
    if self.dirty {
        fail DirtyConn
    }
    self.tx.Clear()
    alloc := self.heap.Alloc()
    try AppendArrayHeader(alloc, mut self.tx, 1)
    try AppendBulkStr(alloc, mut self.tx, "DISCARD")
    try self.SendAndExpectOk(io)
}

/// Executes the transaction (`EXEC`). Returns none if the transaction was
/// aborted due to a WATCH key conflict, or some([]Value) containing each
/// queued command's result in order. Pair with `onerr tx.DiscardOrIgnore(io)`.
export Tx.Exec(self, a: &Arena, io: Io): Error!?[]Value from a {
    res := try self.client.ExecTx(a, io)
    Tx(..) := self
    return res
}

/// Explicitly aborts the transaction (`DISCARD`), returning any error.
export Tx.Discard(self, io: Io): Error!void {
    try self.client.DiscardTx(io)
    Tx(..) := self
}

/// Best-effort aborts the transaction with cancellation masked, ignoring any
/// error and marking the connection dirty if DISCARD failed. Ideal for
/// `onerr tx.DiscardOrIgnore(io)`.
export Tx.DiscardOrIgnore(self, io: Io) {
    Tx(client, ..) := self
    if !client.dirty {
        client.DiscardTx(io.NoCancel()) else {
            client.dirty = true
        }
    }
}
