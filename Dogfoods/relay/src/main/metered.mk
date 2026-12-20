// Why: middleware needs to measure the bytes sent through it while still
// allowing the caller to tune the underlying socket.
// What: an upload transport that counts completed writes.
// How: reserve a box before moving the socket into it. Read the counter
// after writing the range, while the caller still owns its storage.

import std.atomic
import std.fs
import std.net

linear view struct Metered {
    socket: net.Conn
    bytes: &atomic.AtomicInt
}

impl net.Transport for Metered {
    Read(&self, io: Io, buf: mut []u8): net.Error!int {
        return try self.socket.Read(io, buf)
    }
    WriteAll(&self, io: Io, data: []u8): net.Error!void {
        try self.socket.WriteAll(io, data)
        _ = self.bytes.Add(i64(data.Len()))
    }
    Shutdown(&self, io: Io, how: net.Shutdown): net.Error!void {
        try self.socket.Shutdown(io, how)
    }
    PeerAddr(&self): ?net.Addr {
        return self.socket.PeerAddr()
    }
    Close(&self, io: Io): net.Error!void {
        // The wrapped TCP socket needs no protocol-specific close message.
        _ = io
    }
    Abandon(self) {
        Metered(socket, ..) := self
        socket.Abandon()
    }
}

impl net.BufferedTransport for Metered {
    SetBuffers(&self, recv: int, send: int): net.Error!void {
        try self.socket.SetBuffers(recv, send)
    }
}

MeteredUpload(
    sys: &System,
    address: str,
    f: &fs.File,
    offset: i64,
    count: int,
    segments: [][]u8,
): UploadError!void {
    io := sys.io
    bytes := atomic.AtomicInt.New(0)
    stream := try net.Dial(io, address)
    onerr stream.Close()
    slot := try net.ReserveConn[Metered](sys.heap)
    client := net.FillBufferedConn(slot, Metered(socket: stream.Conn(), bytes: &bytes))
    onerr client.Abandon()
    try client.SetBuffers(32768, 32768)
    head := try client.WriteVectored(io, segments)
    sent := try client.SendFile(io, f, offset, i64(count))
    try Complete(head, segments, sent, count)
    if bytes.Load() != i64(head) + sent { fail ShortUpload }
    var buf: [256]u8 = [0; 256]
    var reply := client.Reader(io, mut buf)
    try Receipt(mut reply)
    try client.Close(io)
}
