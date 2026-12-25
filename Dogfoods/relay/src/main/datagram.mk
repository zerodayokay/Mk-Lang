// Why: packet boundaries and a short tail disappear on a byte stream.
// What: a loopback range upload in windows of four datagrams. Each
// window receives a receipt before another window can enter the queue.
// How: connect two sockets, disallow fragmentation and verify every
// packet by index. A missing packet ends the transfer at its deadline.

import std.net
import std.sim
import std.time

// At most 64 chunks fit MaxBody. One index byte and a total count
// suffice even for the final chunk. An empty file has a header only.
const PayloadBytes = 1024
const FrameBytes = PayloadBytes + 2
const Flight = 4

DatagramUpload(io: Io, data: []u8): UploadError!void {
    source := try net.Bind(io, "127.0.0.1:0")
    onerr source.Close()
    sink := try net.Bind(io, "127.0.0.1:0")
    onerr sink.Close()
    try {
        source.SetBuffers(32768, 32768)
        sink.SetBuffers(32768, 32768)
        source.SetDontFragment()
    }
    if !(try source.DontFragment()) { fail ShortUpload }
    try source.Connect(io, sink.LocalAddr())
    try sink.Connect(io, source.LocalAddr())
    tx := source.Share()
    defer tx.Close()
    rx := sink.Share()
    defer rx.Close()
    if tx.Port() == rx.Port() || tx.Port() == 0 || rx.Port() == 0 { fail ShortUpload }
    route := Route(client: tx.LocalAddr(), server: rx.LocalAddr(), connected: true)
    try TransferPackets(io, &tx, &rx, data, &route)
}

struct Route {
    client: net.Addr
    server: net.Addr
    connected: bool
}

// Drop the initial greeting. When the client reappears on a different
// port, use the address observed by the server for the entire transfer.
RebindUpload(a: &Arena, data: []u8): UploadError!void {
    var network := try sim.Sim.New(a, 2903)
    defer network.Free()
    io := network.Io()
    source := try net.Bind(io, "127.0.0.1:0")
    onerr source.Close()
    sink := try net.Bind(io, "127.0.0.1:0")
    onerr sink.Close()
    tx := source.Share()
    defer tx.Close()
    rx := sink.Share()
    defer rx.Close()
    address := try net.ParseAddr(try a.Fmt("127.0.0.1:{port}", (port: rx.Port())))
    before := tx.Port()
    network.Blackhole(rx.Port(), true)
    try tx.Send(io, b"first", some(address))
    network.Run()
    var probe: [8]u8 = [0; 8]
    if (try rx.TryRecv(io, mut probe)).IsSome() { fail ShortUpload }
    network.Blackhole(rx.Port(), false)
    network.Rebind(before)
    try tx.Send(io, b"retry", some(address))
    network.Run()
    (n, peer) := try rx.TryRecv(io, mut probe) else fail ShortUpload
    if n != 5 || int(peer.port) == before || peer.port == 0 { fail ShortUpload }
    if (str.From(probe[..n]) else fail ShortUpload) != "retry" { fail ShortUpload }
    route := Route(client: peer, server: address, connected: false)
    try TransferPackets(io, &tx, &rx, data, &route)
}

TransferPackets(
    io: Io,
    tx: &net.SharedDatagram,
    rx: &net.SharedDatagram,
    data: []u8,
    route: &Route,
): UploadError!void {
    total := if data.Len() == 0 { 1 } else { 1 + (data.Len() - 1) / PayloadBytes }
    scope transfer := io.Scope() {
        transfer.CancelAfter(time.Seconds(20))
        var start := 0
        for start < total {
            end := if start + Flight > total { total } else { start + Flight }
            try Deliver(io, tx, rx, data, start, end, total, route)
            start = end
        }
    }
}

Deliver(
    io: Io,
    tx: &net.SharedDatagram,
    rx: &net.SharedDatagram,
    data: []u8,
    start: int,
    end: int,
    total: int,
    route: &Route,
): UploadError!void {
    var batch: [Flight * FrameBytes]u8 = [0; Flight * FrameBytes]
    var used := 0
    for index in start..end {
        at := index * PayloadBytes
        to := if at + PayloadBytes > data.Len() { data.Len() } else { at + PayloadBytes }
        batch[used] = Cast[u8](index)
        batch[used + 1] = Cast[u8](total)
        used += 2
        (mut batch[used..used + to - at]).CopyFrom(data[at..to])
        used += to - at
    }
    try tx.SendBatch(
        io,
        batch[..used],
        FrameBytes,
        if route.connected { none } else { some(route.server) },
    )
    var seen: [Flight]bool = [false; Flight]
    // Read one extra byte so a truncated oversized packet cannot match.
    var packet: [FrameBytes + 1]u8 = [0; FrameBytes + 1]
    for _ in start..end {
        (n, peer) := try rx.TryRecv(io, mut packet) else { try rx.Recv(io, mut packet) }
        if !SameEndpoint(peer, route.client) { fail ShortUpload }
        try AcceptPacket(packet[..n], data, start, end, total, mut seen)
    }
    receipt := [b'R', Cast[u8](end)]
    try rx.Send(io, &receipt, if route.connected { none } else { some(route.client) })
    (n, peer) := try tx.Recv(io, mut packet)
    if n != 2 || !SameEndpoint(peer, route.server) || packet[0] != b'R' || packet[1] != receipt[1] {
        fail ShortUpload
    }
}

SameEndpoint(a: net.Addr, b: net.Addr): bool {
    if a.port != b.port || a.v6 != b.v6 { return false }
    for i in 0..a.ip.Len() {
        if a.ip[i] != b.ip[i] { return false }
    }
    return true
}

AcceptPacket(
    packet: []u8,
    data: []u8,
    start: int,
    end: int,
    total: int,
    seen: mut [Flight]bool,
): ShortUpload!void {
    if packet.Len() < 2 || int(packet[1]) != total { fail ShortUpload }
    index := int(packet[0])
    if index < start || index >= end || seen[index - start] { fail ShortUpload }
    at := index * PayloadBytes
    if at > data.Len() { fail ShortUpload }
    count := if data.Len() - at < PayloadBytes { data.Len() - at } else { PayloadBytes }
    if packet.Len() - 2 != count { fail ShortUpload }
    for i in 0..count {
        if packet[i + 2] != data[at + i] { fail ShortUpload }
    }
    seen[index - start] = true
}
