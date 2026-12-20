// Why: a result can span thousands of packets and any field can cross
// a header. Reassembling the response keeps every preceding row alive.
//
// What: a reusable packet window, a token prefix and a cursor shared with
// the slice decoder.
//
// How: fill only the current token. Copy PLP payload bytes straight to
// their destination. The prefix keeps offsets valid across list growth.
// Packet, message and token bounds are checked independently.

import std.net

struct PacketWindow {
    buf: mut []u8
    pos: int
    end: int
    packet_left: int
    max_packet: int
    eom: bool
    partial: bool
    remaining: int
    token: List[u8]
}

PacketWindow.More(mut self, conn: &net.Conn, io: Io): Error!bool {
    for self.pos == self.end {
        if self.packet_left != 0 {
            n := if self.packet_left < self.buf.Len() { self.packet_left } else { self.buf.Len() }
            self.packet_left -= n
            self.pos = 0
            self.end = n
            try ReadExact(conn, io, mut self.buf[..n])
            return true
        }
        if self.eom {
            return false
        }
        var hdr: [8]u8 = [0; 8]
        try ReadExactTracked(conn, io, mut hdr, mut self.partial)
        if hdr[0] != PktTabularResult {
            fail Protocol(detail: "expected TABULAR_RESULT packet")
        }
        size := int(GetU16BE(&hdr, 2))
        if size < TdsHeaderSize || size > self.max_packet || size > TdsMaxPacketHard {
            fail Protocol(detail: "TDS packet length out of bounds")
        }
        n := size - TdsHeaderSize
        if n > self.remaining {
            fail Protocol(detail: "TDS message exceeds max_message_bytes")
        }
        self.eom = (hdr[1] & StatusEom) != 0
        if n == 0 && !self.eom {
            fail Protocol(detail: "empty TDS continuation packet")
        }
        self.remaining -= n
        self.packet_left = n
    }
    return true
}

struct TokenFeed {
    packets: mut PacketWindow
    conn: &net.Conn
    io: Io
    room: int
}

TokenFeed.Available(&self): int {
    var left := self.packets.end - self.packets.pos + self.packets.packet_left
    if !self.packets.eom {
        left += self.packets.remaining
    }
    return if self.room < left { self.room } else { left }
}

TokenFeed.Chunk(mut self, n: int): Error!int {
    if !try self.packets.More(self.conn, self.io) {
        fail Protocol(detail: "truncated TDS token")
    }
    avail := self.packets.end - self.packets.pos
    take := if n < avail { n } else { avail }
    self.room -= take
    return take
}

TokenFeed.Fill(mut self, n: int): Error!void {
    var left := n
    for left > 0 {
        take := try self.Chunk(left)
        begin := self.packets.pos
        try self.packets.token.Extend(self.packets.buf[begin..begin + take])
        self.packets.pos += take
        left -= take
    }
}

TokenFeed.Copy(mut self, dst: mut []u8): Error!void {
    var pos := 0
    for pos < dst.Len() {
        take := try self.Chunk(dst.Len() - pos)
        begin := self.packets.pos
        (mut dst[pos..pos + take]).CopyFrom(self.packets.buf[begin..begin + take])
        self.packets.pos += take
        pos += take
    }
}

struct TokReader {
    data: []u8
    pos: int
    feed: ?TokenFeed
}

TokReader.Bytes(&self): []u8 from self {
    if f := &self.feed {
        return f.packets.token.Items()
    }
    return self.data
}

TokReader.Rem(&self): int {
    if f := &self.feed {
        return f.Available()
    }
    return self.data.Len() - self.pos
}

// pos indexes Bytes(), excluding PLP data sent directly to its destination.
TokReader.TakeRange(mut self, n: int): Error!int {
    if n < 0 || n > self.Rem() {
        fail Protocol(detail: "TDS field exceeds remaining bytes or token limit")
    }
    if f := mut self.feed {
        try f.Fill(n)
    }
    start := self.pos
    self.pos += n
    return start
}

TokReader.CopyInto(mut self, dst: mut []u8): Error!void {
    if dst.Len() > self.Rem() {
        fail Protocol(detail: "TDS payload exceeds remaining bytes or token limit")
    }
    if f := mut self.feed {
        try f.Copy(dst)
        return
    }
    off := try self.TakeRange(dst.Len())
    dst.CopyFrom(self.data[off..off + dst.Len()])
}

TokReader.ReadU8(mut self): Error!u8 {
    off := try self.TakeRange(1)
    return self.Bytes()[off]
}

TokReader.ReadU16LE(mut self): Error!u16 {
    off := try self.TakeRange(2)
    return GetU16LE(self.Bytes(), off)
}

TokReader.ReadU32LE(mut self): Error!u32 {
    off := try self.TakeRange(4)
    return GetU32LE(self.Bytes(), off)
}

TokReader.ReadU32BE(mut self): Error!u32 {
    off := try self.TakeRange(4)
    return GetU32BE(self.Bytes(), off)
}

TokReader.ReadU64LE(mut self): Error!u64 {
    off := try self.TakeRange(8)
    return GetU64LE(self.Bytes(), off)
}
