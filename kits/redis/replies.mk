// Why: reporting and cache clients can have thousands of replies in
// flight. The client should not retain every decoded tree until the end.
//
// What: Replies and Pipeline.Flush, plus cumulative RESP wire accounting.
//
// How: a linear loan prevents interleaved commands. The decoder charges
// consumed frames, including skipped push messages and attributes. It
// never charges bytes merely prefetched for the next command.

// Nonnegative values count remaining bytes. Only bounded operations
// translate an exhausted allowance into ReplyLimit. This lets all reads
// share a decoder without widening the error set of ordinary commands.
const UnlimitedReplies: int = -1
const AllowanceExceeded: int = -2

RespReader.ExceedAllowance(mut self): FrameTooLarge {
    self.left = AllowanceExceeded
    return FrameTooLarge
}

RespReader.ReplyFailure(&self, e: Error): ReplyError {
    match e {
        FrameTooLarge {
            if self.left == AllowanceExceeded {
                return ReplyLimit
            }
        }
        _ {}
    }
    return e
}

RespReader.Charge(mut self, bytes: int): FrameTooLarge!void {
    if self.left >= 0 {
        if bytes > self.left {
            fail self.ExceedAllowance()
        }
        self.left -= bytes
    }
}

// The shortest frame is three bytes. Reject an impossible element
// count before reserving slots for the children. Pairs cost at least six.
RespReader.CheckChildren(mut self, n: int, minimum: int): FrameTooLarge!void {
    if self.left >= 0 && n > self.left / minimum {
        fail self.ExceedAllowance()
    }
}

/// Ordered replies to a flushed pipeline. End the client loan with
/// Close or Discard. Each decoded value borrows only its own arena.
export linear mut view struct Replies {
    client: mut Client
    count: int
    failed: Cell[bool]
}

/// Send queued commands once, returning a reader in command order.
/// The nonnegative allowance covers all reply wire bytes. Too small
/// even for the minimum headers gives ReplyLimit before sending. On
/// failure use Pipeline.Discard. Work is linear in the request size.
/// No reply array is allocated.
export Pipeline.Flush(self, io: Io, max_bytes: int): ReplyError!Replies from self {
    try CheckAllowance(self.count, max_bytes)
    if self.count > 0 {
        try self.client.SendBatch(io, max_bytes)
    }
    Pipeline(client, count) := self
    return Replies(client, count, failed: Cell[bool].New(false))
}

/// Replies yet to be returned, including command errors. O(1), no allocation.
export Replies.Remaining(&self): int {
    return self.count
}

Client.ReadLimitedReply(mut self, a: &Arena, io: Io): ReplyError!Value from a {
    return self.ReadNonPushReply(a, io) else e fail self.rx.ReplyFailure(e)
}

/// Decode one command result into a, or none after the last result.
/// A server error is a value. Use Value.Check or a typed getter to
/// classify it. Work and storage are linear in the decoded frames.
/// Any read error leaves the client dirty. Reset a after the last use
/// of the value or after failure, which can leave partial data in a.
export Replies.Next(mut self, a: &Arena, io: Io): ReplyError!?Value from a {
    if self.failed.Load() {
        fail DirtyConn
    }
    if self.count == 0 {
        return none
    }
    onerr self.failed.Store(true)
    v := try self.client.ReadLimitedReply(a, io)
    self.count -= 1
    if self.count == 0 {
        self.client.EndBatch()
    }
    return some(v)
}

/// Drain unread results under the same allowance and consume the loan.
/// Cost is linear in unread frames. A scratch arena holds one result
/// at a time. Unread Redis command errors are skipped. On failure use
/// Discard. Call Next for every result if command errors matter.
export Replies.Close(self, io: Io): ReplyError!void {
    if self.failed.Load() {
        fail DirtyConn
    }
    if self.count > 0 {
        self.failed.Store(true)
        var scratch := try Arena.New(self.client.heap)
        defer scratch.Free()
        for _ in 0..self.count {
            _ = try self.client.ReadLimitedReply(&scratch, io)
            scratch.Reset()
        }
        self.client.EndBatch()
    }
    Replies(..) := self
}

/// End the loan in O(1) without I/O. An unread or failed batch keeps
/// the client dirty. Pool release then discards that connection.
export Replies.Discard(self) {
    Replies(..) := self
}
