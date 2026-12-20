// Why: a forwarding path must preserve a selected file range and account
// for every byte, even through a transport that buffers writes.
// What: send a bounded file range to a loopback receiver.
// How: read an independent reference with ReadAt. Stream the body from the
// file, compare on receipt and check the response before closing the scope.

import std.fs
import std.http
import std.net
import std.time

error ShortUpload
error UploadIdentity
type UploadError = ShortUpload | UploadIdentity | net.Error | fs.Error | OutOfMemory | ReadError

UploadCommand(sys: &System, args: []str): int {
    if args.Len() < 5 { return Usage(sys) }
    multiplex := match args[1] {
        "mux" { true }
        "retry" { true }
        "stream" { false }
        "metered" { false }
        "datagram" { false }
        "rebind" { false }
        _ { return Usage(sys) }
    }
    if args.Len() != (if multiplex { 6 } else { 5 }) { return Usage(sys) }
    dir := if multiplex { args[5] } else { "" }
    offset := args[3].ParseInt() else return Usage(sys)
    count := Pos(args[4], MaxBody) else return Usage(sys)
    if offset < 0 { return Usage(sys) }
    Upload(sys, args[2], offset, count, args[1], dir) else e {
        match e {
            net.MuxClosed(code, ..) {
                sys.PrintErr(
                    "relay: connection closed before receipt (code {code})\n",
                    (code),
                ) else {}
            }
            UploadIdentity { sys.PrintErr("relay: cannot load upload TLS identity\n") else {} }
            ShortUpload { sys.PrintErr("relay: incomplete or mismatched file range\n") else {} }
            _ { sys.PrintErr("relay: file transfer failed ({e})\n", (e)) else {} }
        }
        return 1
    }
    sys.Print(
        "{mode} verified {count} bytes at {offset}\n",
        (mode: args[1], count, offset),
    ) else return 1
    return 0
}

struct ExpectedRange {
    expected: []u8
}

Upload(sys: &System, path: str, offset: i64, count: int, mode: str, dir: str): UploadError!void {
    io := sys.io
    var f := try fs.Open(io, path)
    defer f.Abandon()
    size := try f.Size(io)
    if offset > size || i64(count) > size - offset {
        fail ShortUpload
    }
    buf := try sys.arena.Slice[u8](count)
    var pos := 0
    for pos < count {
        n := try f.ReadAt(io, offset + i64(pos), mut buf[pos..])
        if n == 0 { fail ShortUpload }
        pos += n
    }
    if mode == "mux" || mode == "retry" {
        try MuxUpload(sys, &f, offset, buf[..], mode == "retry", dir)
        return
    }
    if mode == "datagram" {
        try DatagramUpload(io, buf[..])
        return
    }
    if mode == "rebind" {
        try RebindUpload(sys.arena, buf[..])
        return
    }
    check := ExpectedRange(expected: buf[..])
    accepted := try Chan[int].New(sys.heap.Alloc(), 1)
    defer accepted.Free(sys.heap.Alloc())
    l := try net.Listen(io, "127.0.0.1:0")
    defer l.Close()
    bound := l.Addr()
    address := try sys.arena.Fmt("127.0.0.1:{port}", (port: bound.port))
    length := try sys.arena.Fmt("{count}", (count))
    segments := [
        b"POST /range HTTP/1.1\r\nHost: localhost\r\nContent-Length: ",
        length.AsBytes(),
        b"\r\nConnection: close\r\n\r\n",
    ]
    var opts := http.DefaultServerOptions
    opts.body_bytes = MaxBody
    opts.stream_bodies = true
    scope serving := io.Scope() {
        serving.CancelAfter(time.Seconds(20))
        defer serving.Cancel()
        serving.go ServeRange(sys.heap, io, &l, &opts, &check, &accepted)
        if mode == "metered" {
            try MeteredUpload(sys, address, &f, offset, count, &segments)
        } else {
            stream := try net.Dial(io, address)
            defer stream.Close()
            try stream.SetBuffers(32768, 32768)
            head := try stream.WriteVectored(io, &segments)
            sent := try stream.SendFile(io, &f, offset, i64(count))
            try Complete(head, &segments, sent, count)
            var rbuf: [256]u8 = [0; 256]
            var reply := stream.Reader(io, mut rbuf)
            try Receipt(mut reply)
        }
    }
    accepted.Close()
    delivered := accepted.Recv(io) else fail ShortUpload
    if delivered != count { fail ShortUpload }
}

ServeRange(
    h: &Heap into accepted,
    io: Io,
    listener: &net.Listener,
    o: &http.ServerOptions,
    check: &ExpectedRange,
    accepted: &Chan[int],
) {
    http.ServeChan(h, io, listener, o, check, accepted, ReceiveRange) else {}
}

Complete(head: int, segments: [][]u8, sent: i64, count: int): ShortUpload!void {
    var want := 0
    for part in segments { want += part.Len() }
    if sent != i64(count) || head != want { fail ShortUpload }
}

Receipt(r: mut Reader): ReadError|ShortUpload!void {
    var response: [1024]u8 = [0; 1024]
    n := try r.ReadAll(mut response)
    text := str.From(response[..n]) else fail ShortUpload
    if n == response.Len() || !text.StartsWith("HTTP/1.1 200 ") || !text.EndsWith("\r\n\r\nok") {
        fail ShortUpload
    }
}

/// Consume the first byte directly, then continue at the same position
/// with a buffered reader. A zero-length body must end on the first read.
ReceiveRange(
    check: &ExpectedRange,
    h: &Heap into accepted,
    accepted: &Chan[int],
    a: &Arena,
    io: Io,
    req: &http.Request,
    res: mut http.Response,
    link: &http.Link,
): http.Error!void {
    _ = a
    peer := link.PeerAddr() else fail http.Status(code: 400)
    if peer.port == 0 || req.path != "/range" || req.method != "POST" || req.body.Len() != 0 {
        fail http.Status(code: 400)
    }
    want := check.expected
    link.SetBodyLimit(i64(want.Len()))
    var start: [1]u8 = [0; 1]
    var pos := try link.ReadBody(io, mut start)
    if pos != 0 && (want.Len() == 0 || start[0] != want[0]) {
        fail http.Status(code: 422)
    }
    var buffer: [256]u8 = [0; 256]
    var r := link.BodyReader(io, mut buffer)
    var block: [CopyBlock]u8 = [0; CopyBlock]
    for {
        n := try r.Read(mut block)
        if n == 0 { break }
        if n > want.Len() - pos { fail http.Status(code: 422) }
        for i in 0..n {
            if block[i] != want[pos + i] { fail http.Status(code: 422) }
        }
        pos += n
    }
    if pos != want.Len() { fail http.Status(code: 422) }
    // Only the first verified upload can claim this one-shot receipt.
    rejected := accepted.TrySend(pos) else fail http.Status(code: 503)
    if rejected.IsSome() { fail http.Status(code: 409) }
    try res.Body(b"ok")
}
