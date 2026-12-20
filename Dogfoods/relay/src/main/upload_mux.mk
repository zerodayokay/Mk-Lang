// Why: a cancelled request must leave its connection fit for a retry.
// What: send and verify a file range over a local QUIC connection.
// How: negotiate the example's own protocol, check a one-byte receipt on
// the same stream and, in retry mode, refuse the first proposed request.

import std.atomic
import std.fs
import std.net
import std.quic
import std.time
import std.tls
import std.x509

const RangeProtocol = "mk-range/1"
const CancelRange: u64 = 1

struct SliceCheck {
    expected: []u8
    accepted: atomic.AtomicInt
}

MuxUpload(
    sys: &System, f: &fs.File, offset: i64, want: []u8, retry: bool, dir: str,
): UploadError!void {
    io := sys.io
    certs := FixtureCerts(sys.arena, io, dir, "root.pem", true) else fail UploadIdentity
    roots := x509.Pool.New(certs)
    var identity := tls.DefaultConfig
    identity.identities = FixtureIdentity(sys.arena, io, dir) else fail UploadIdentity
    var trust := tls.DefaultConfig
    trust.roots = some(&roots)
    var server := quic.DefaultConfig
    server.tls = some(&identity)
    server.streams = 2
    var client := quic.DefaultConfig
    client.tls = some(&trust)
    acceptor := quic.Acceptor(&server)
    dialer := quic.Connector(&client)
    try TransferEndpoint(sys, f, offset, want, retry, &acceptor, &dialer)
}

// Keep protocol negotiation separate from the choice of TLS identity.
TransferEndpoint(
    sys: &System, f: &fs.File, offset: i64, want: []u8, retry: bool,
    acceptor: &net.MuxServer, dialer: &net.MuxDialer,
): UploadError!void {
    io := sys.io
    l := try acceptor.Listen(sys.heap, io, "127.0.0.1:0", RangeProtocol)
    defer l.Close()
    endpoint := try net.ParseAddr(try sys.arena.Fmt("127.0.0.1:{port}", (port: l.Port())))
    check := SliceCheck(expected: want, accepted: atomic.AtomicInt.New(0))
    scope serving := io.Scope() {
        serving.CancelAfter(time.Seconds(20))
        defer serving.Cancel()
        serving.go RunEndpoint(&l, io)
        serving.go ReceiveRanges(&l, io, &check, retry)
        conn := try dialer.Dial(sys.heap, io, endpoint, "localhost", RangeProtocol)
        onerr conn.Abandon()
        peer := conn.PeerAddr() else fail ShortUpload
        if peer.port != endpoint.port || conn.Limits().bidi < 1 { fail ShortUpload }
        if retry { try Propose(io, &conn) }
        if !conn.Usable(io) { fail ShortUpload }
        try SendRange(io, &conn, f, offset, want.Len())
        try conn.Close(io, 0)
    }
    if check.accepted.Load() != 1 { fail ShortUpload }
}

RunEndpoint(l: &net.MuxListener, io: Io) {
    l.Run(io) else {}
}

/// Propose a stream, wait for its refusal and release the sending half.
Propose(io: Io, conn: &net.Mux): UploadError!void {
    tx := (try conn.Open(io, false, true)) else fail ShortUpload
    defer conn.Release(tx)
    try conn.Write(io, &tx, b"?", false)
    var answer: [1]u8 = [0; 1]
    _ = conn.Read(io, &tx, mut answer, true) else e {
        match e {
            net.StreamReset(code) {
                if code != CancelRange { fail ShortUpload }
                conn.Reset(&tx, code)
                return
            }
            _ { fail e }
        }
    }
    fail ShortUpload
}

SendRange(io: Io, conn: &net.Mux, f: &fs.File, offset: i64, count: int): UploadError!void {
    tx := (try conn.Open(io, false, true)) else fail ShortUpload
    defer conn.Release(tx)
    var buf: [CopyBlock]u8 = [0; CopyBlock]
    var pos := 0
    for pos < count {
        remain := count - pos
        size := if remain < CopyBlock { remain } else { CopyBlock }
        n := try f.ReadAt(io, offset + i64(pos), mut buf[..size])
        if n == 0 { fail ShortUpload }
        try conn.Write(io, &tx, buf[..n], false)
        pos += n
    }
    try conn.Write(io, &tx, b"", true)
    try ReadAck(io, conn, &tx)
}

ReadAck(io: Io, conn: &net.Mux, tx: &net.MuxStream): UploadError!void {
    var buf: [2]u8 = [0; 2]
    ids := [tx.Id()]
    match try conn.Wait(io, &ids, false) {
        net.MuxReady.Readable(index) { if index != 0 { fail ShortUpload } }
        _ { fail ShortUpload }
    }
    got := (try conn.Read(io, tx, mut buf, true)) else fail ShortUpload
    if got != 1 || buf[0] != b'K' { fail ShortUpload }
    tail := (try conn.Read(io, tx, mut buf, true)) else fail ShortUpload
    if tail != 0 { fail ShortUpload }
}

ReceiveRanges(l: &net.MuxListener, io: Io, check: &SliceCheck, retry: bool) {
    server := l.Accept(io) else return
    defer server.Abandon()
    if retry {
        first := (server.Accept(io, false, true) else return) else return
        defer server.Release(first)
        var probe: [1]u8 = [0; 1]
        n := (server.Read(io, &first, mut probe, true) else return) else return
        if n != 1 || probe[0] != b'?' { return }
        server.Stop(&first, CancelRange)
        server.Reset(&first, CancelRange)
    }
    rx := (server.Accept(io, false, true) else return) else return
    defer server.Release(rx)
    var buf: [CopyBlock]u8 = [0; CopyBlock]
    var pos := 0
    for {
        n := (server.Read(io, &rx, mut buf, true) else return) else return
        if n == 0 { break }
        if n > check.expected.Len() - pos { return }
        for i in 0..n {
            if buf[i] != check.expected[pos + i] { return }
        }
        pos += n
        server.Credit(&rx, i64(pos + CopyBlock))
    }
    if pos != check.expected.Len() { return }
    _ = check.accepted.Add(1)
    server.Write(io, &rx, b"K", true) else return
}
