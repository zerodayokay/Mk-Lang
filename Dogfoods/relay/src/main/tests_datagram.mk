// Why: successful loopback transfers rarely deliver out of order or
// reveal a corrupt, duplicate or truncated packet.
// What: verify indices, payloads and the final partial frame.
// How: feed the window checker synthetic packets in reverse order.

Reject(packet: []u8, data: []u8, seen: mut [Flight]bool): bool {
    AcceptPacket(packet, data, 0, 2, 2, seen) else return true
    return false
}

test "relay datagram rejects mismatches before claiming their slots" {
    var data: [PayloadBytes + 1]u8 = [0; PayloadBytes + 1]
    data[PayloadBytes] = 7
    var seen: [Flight]bool = [false; Flight]
    Assert(Reject(b"", &data, mut seen))
    Assert(Reject(b"\x01", &data, mut seen))
    Assert(Reject(b"\x01\x02", &data, mut seen))
    Assert(Reject(b"\x01\x02\x07\x08", &data, mut seen))
    Assert(Reject(b"\x01\x02\x08", &data, mut seen))
    Assert(Reject(b"\x01\x03\x07", &data, mut seen))
    Assert(Reject(b"\xff\x02\x07", &data, mut seen))
    Assert(!seen[0] && !seen[1])
    try AcceptPacket(b"\x01\x02\x07", &data, 0, 2, 2, mut seen)
    Assert(Reject(b"\x01\x02\x07", &data, mut seen))
    Assert(!seen[0] && seen[1])
    var first: [FrameBytes]u8 = [0; FrameBytes]
    first[1] = 2
    try AcceptPacket(&first, &data, 0, 2, 2, mut seen)
    Assert(seen[0] && seen[1])
}

test "relay datagram rejects a packet repeated from the preceding window" {
    var seen: [Flight]bool = [false; Flight]
    AcceptPacket(b"\x00\x05\x13", b"\x13", 4, 5, 5, mut seen) else {
        Assert(!seen[0])
        return
    }
    Panic("old packet accepted")
}
