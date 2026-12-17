// Why: Redis Pub/Sub streams asynchronous messages and subscription acks on a
// dedicated connection, encoding them as RESP3 '>' push frames or RESP2 '*'
// arrays depending on the negotiated protocol.
//
// What: PubSubEvent, linear PubSub (Subscribe, PSubscribe, SSubscribe,
// Unsubscribe, PUnsubscribe, SUnsubscribe, Ping, NextEvent, Close, Abandon),
// Client.IntoPubSub, ConnectPubSub, ConnectPubSubUrl, and publishing commands
// Client.Publish / PublishBytes / SPublish.
//
// How: IntoPubSub moves a Client by value so it cannot accidentally mix normal
// request/reply commands with a subscribed stream. NextEvent peeks the next
// frame before setting dirty so idle deadline/cancellation timeouts remain
// cancel-safe, then normalizes both RESP2 arrays and RESP3 push frames into
// one typed PubSubEvent enum.

/// A normalized Pub/Sub event decoded from either RESP2 arrays or RESP3 push frames.
export enum PubSubEvent {
    /// Standard channel message (`PUBLISH` -> `SUBSCRIBE`).
    Message(channel: str, payload: []u8)
    /// Pattern-matched channel message (`PUBLISH` -> `PSUBSCRIBE`).
    PMessage(pattern: str, channel: str, payload: []u8)
    /// Sharded channel message (`SPUBLISH` -> `SSUBSCRIBE`).
    SMessage(channel: str, payload: []u8)
    /// Subscription confirmation with active subscription count.
    Subscribed(channel: str, count: i64)
    /// Unsubscription confirmation with remaining active subscription count.
    Unsubscribed(channel: str, count: i64)
    /// Reply to PubSub.Ping.
    Pong(payload: []u8)
}

/// Dedicated Redis Pub/Sub connection. Linear: end with Close(io) or Abandon().
export linear view struct PubSub {
    client: Client
}

/// Converts a Client into a dedicated PubSub connection (moving self).
export Client.IntoPubSub(self): PubSub {
    return PubSub(client: self)
}

/// Connects to Redis according to cfg and enters Pub/Sub mode.
export ConnectPubSub(h: &Heap, a: &Arena, io: Io, cfg: &Config): Error!PubSub from h {
    client := try Connect(h, a, io, cfg)
    return client.IntoPubSub()
}

/// Parses url_str, connects to Redis, and enters Pub/Sub mode.
export ConnectPubSubUrl(h: &Heap, a: &Arena, io: Io, url_str: str): Error!PubSub from h {
    client := try ConnectUrl(h, a, io, url_str)
    return client.IntoPubSub()
}

/// Publishes a UTF-8 message to channel (`PUBLISH`), returning receiver count.
export Client.Publish(mut self, io: Io, channel: str, message: str): Error!i64 {
    return try self.PublishBytes(io, channel, message.AsBytes())
}

/// Publishes binary bytes to channel (`PUBLISH`), returning receiver count.
export Client.PublishBytes(mut self, io: Io, channel: str, message: []u8): Error!i64 {
    if self.dirty {
        fail DirtyConn
    }
    self.tx.Clear()
    alloc := self.heap.Alloc()
    try AppendArrayHeader(alloc, mut self.tx, 3)
    try AppendBulkStr(alloc, mut self.tx, "PUBLISH")
    try AppendBulkStr(alloc, mut self.tx, channel)
    try AppendBulkBytes(alloc, mut self.tx, message)
    return try self.SendAndExpectInt(io)
}

/// Publishes a message to a sharded channel (`SPUBLISH`), returning receiver count.
export Client.SPublish(mut self, io: Io, channel: str, message: str): Error!i64 {
    if self.dirty {
        fail DirtyConn
    }
    self.tx.Clear()
    alloc := self.heap.Alloc()
    try AppendArrayHeader(alloc, mut self.tx, 3)
    try AppendBulkStr(alloc, mut self.tx, "SPUBLISH")
    try AppendBulkStr(alloc, mut self.tx, channel)
    try AppendBulkStr(alloc, mut self.tx, message)
    return try self.SendAndExpectInt(io)
}

/// Returns the wire protocol negotiated on the underlying connection. O(1).
export PubSub.Protocol(&self): Protocol {
    return self.client.protocol
}

// SendControl writes a Pub/Sub control command without waiting synchronously
// for its reply (confirmations arrive in order through NextEvent so in-flight
// published messages are never lost).
PubSub.SendControl(mut self, io: Io, cmd: str, targets: []str): Error!void {
    if self.client.dirty {
        fail DirtyConn
    }
    self.client.tx.Clear()
    try EncodeCmdKeys(self.client.heap.Alloc(), mut self.client.tx, cmd, targets)
    self.client.dirty = true
    self.client.transport.WriteAll(io, self.client.tx.Items()) else e {
        self.client.tx.Clear()
        fail e
    }
    self.client.tx.Clear()
    self.client.dirty = false
}

/// Subscribes to one or more exact channels (`SUBSCRIBE`).
export PubSub.Subscribe(mut self, io: Io, channels: []str): Error!void {
    if channels.Len() == 0 {
        return
    }
    try self.SendControl(io, "SUBSCRIBE", channels)
}

/// Subscribes to one or more glob channel patterns (`PSUBSCRIBE`).
export PubSub.PSubscribe(mut self, io: Io, patterns: []str): Error!void {
    if patterns.Len() == 0 {
        return
    }
    try self.SendControl(io, "PSUBSCRIBE", patterns)
}

/// Subscribes to one or more sharded channels (`SSUBSCRIBE`).
export PubSub.SSubscribe(mut self, io: Io, channels: []str): Error!void {
    if channels.Len() == 0 {
        return
    }
    try self.SendControl(io, "SSUBSCRIBE", channels)
}

/// Unsubscribes from channels (`UNSUBSCRIBE`; empty slice unsubscribes all).
export PubSub.Unsubscribe(mut self, io: Io, channels: []str): Error!void {
    try self.SendControl(io, "UNSUBSCRIBE", channels)
}

/// Unsubscribes from patterns (`PUNSUBSCRIBE`; empty slice unsubscribes all).
export PubSub.PUnsubscribe(mut self, io: Io, patterns: []str): Error!void {
    try self.SendControl(io, "PUNSUBSCRIBE", patterns)
}

/// Unsubscribes from sharded channels (`SUNSUBSCRIBE`; empty slice unsubscribes all).
export PubSub.SUnsubscribe(mut self, io: Io, channels: []str): Error!void {
    try self.SendControl(io, "SUNSUBSCRIBE", channels)
}

/// Sends a Pub/Sub `PING [payload]`; the server's Pong arrives via NextEvent.
export PubSub.Ping(mut self, io: Io, payload: str): Error!void {
    if self.client.dirty {
        fail DirtyConn
    }
    self.client.tx.Clear()
    alloc := self.client.heap.Alloc()
    if payload.Len() == 0 {
        try AppendArrayHeader(alloc, mut self.client.tx, 1)
        try AppendBulkStr(alloc, mut self.client.tx, "PING")
    } else {
        try AppendArrayHeader(alloc, mut self.client.tx, 2)
        try AppendBulkStr(alloc, mut self.client.tx, "PING")
        try AppendBulkStr(alloc, mut self.client.tx, payload)
    }
    self.client.dirty = true
    self.client.transport.WriteAll(io, self.client.tx.Items()) else e {
        self.client.tx.Clear()
        fail e
    }
    self.client.tx.Clear()
    self.client.dirty = false
}

// ChannelOrEmpty decodes an optional channel name (UNSUBSCRIBE all sends Null).
ChannelOrEmpty(v: Value): Error!str from v {
    if v.IsNull() {
        return ""
    }
    return try v.AsStr()
}

// NormalizePubSubFrame converts a RESP3 Push, RESP2 Array, or RESP3 PONG
// reply into a single PubSubEvent.
NormalizePubSubFrame(val: Value): Error!PubSubEvent from val {
    tag := val.KindTag()
    match val {
        .Push(items) | .Array(items) {
            if items.Len() == 0 {
                fail ProtocolError(detail: "empty pub/sub frame")
            }
            kind := try items[0].AsStr()
            return match kind {
                "message" {
                    if items.Len() < 3 {
                        fail ProtocolError(detail: "short pub/sub message frame")
                    }
                    PubSubEvent.Message(
                        channel: try items[1].AsStr(),
                        payload: try items[2].AsBytes(),
                    )
                }
                "pmessage" {
                    if items.Len() < 4 {
                        fail ProtocolError(detail: "short pub/sub pmessage frame")
                    }
                    PubSubEvent.PMessage(
                        pattern: try items[1].AsStr(),
                        channel: try items[2].AsStr(),
                        payload: try items[3].AsBytes(),
                    )
                }
                "smessage" {
                    if items.Len() < 3 {
                        fail ProtocolError(detail: "short pub/sub smessage frame")
                    }
                    PubSubEvent.SMessage(
                        channel: try items[1].AsStr(),
                        payload: try items[2].AsBytes(),
                    )
                }
                "subscribe" | "psubscribe" | "ssubscribe" {
                    if items.Len() < 3 {
                        fail ProtocolError(detail: "short pub/sub subscribe frame")
                    }
                    PubSubEvent.Subscribed(
                        channel: try ChannelOrEmpty(items[1]),
                        count: try items[2].AsInt(),
                    )
                }
                "unsubscribe" | "punsubscribe" | "sunsubscribe" {
                    if items.Len() < 3 {
                        fail ProtocolError(detail: "short pub/sub unsubscribe frame")
                    }
                    PubSubEvent.Unsubscribed(
                        channel: try ChannelOrEmpty(items[1]),
                        count: try items[2].AsInt(),
                    )
                }
                "pong" | "PONG" {
                    payload := if items.Len() >= 2 { try items[1].AsBytes() } else { b"" }
                    PubSubEvent.Pong(payload)
                }
                _ {
                    fail UnexpectedReply(want: "pub/sub event", got: "array")
                }
            }
        }
        .SimpleStr(s) {
            if s == "PONG" {
                return PubSubEvent.Pong(payload: b"")
            }
            return PubSubEvent.Pong(payload: s.AsBytes())
        }
        .Bulk(b) {
            return PubSubEvent.Pong(payload: b)
        }
        .ServerErr(kind, message) {
            fail ClassifyServerError(kind, message)
        }
        _ {
            fail UnexpectedReply(want: "pub/sub event", got: KindNameOf(tag))
        }
    }
}

/// Reads the next Pub/Sub event into a, normalizing both RESP3 '>' push frames
/// and RESP2 '*' array frames. Cancel-safe while waiting for the next event's
/// first byte: a timeout/cancel before any byte arrives leaves the connection
/// clean and usable for subsequent NextEvent calls.
export PubSub.NextEvent(mut self, a: &Arena, io: Io): Error!PubSubEvent from a {
    if self.client.dirty {
        fail DirtyConn
    }
    alloc := self.client.heap.Alloc()
    tr := self.client.transport.Ref()
    // Peek first byte before setting dirty so an idle timeout/cancel leaves the
    // connection clean (net.Conn.Read and tls.Conn.Read consume nothing on Canceled).
    if self.client.rx.pos == self.client.rx.end {
        _ = self.client.rx.PeekByte(alloc, io, tr) else e {
            if !IsCanceledError(&e) {
                self.client.dirty = true
            }
            fail e
        }
    }
    self.client.dirty = true
    val := try self.client.rx.ReadValue(alloc, a, io, tr)
    self.client.dirty = false
    return try NormalizePubSubFrame(val)
}

/// Gracefully closes the Pub/Sub connection and releases heap buffers.
export PubSub.Close(self, io: Io) {
    PubSub(client) := self
    client.Close(io)
}

/// Immediately abandons the Pub/Sub connection and releases heap buffers.
export PubSub.Abandon(self) {
    PubSub(client) := self
    client.Abandon()
}
