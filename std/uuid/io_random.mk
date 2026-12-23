// Why: a random UUID needs Io, which the rest of std.uuid does not; keeping it
// apart lets a freestanding build without Io leave it out.
//
// What: Random.
//
// How: one Io.Random call fills the 16 bytes; the version and the variant then
// replace six of their bits.

/// A new UUID of version 4, in the variant of RFC 9562: 122 bits are random
/// bytes from io, and the other six say which version and variant it is. One Io
/// call (Io.Random), so it fails with Canceled when the task's scope is
/// cancelled. O(1), no allocation.
export Random(io: Io): Canceled!Uuid {
    var octets: [16]u8 = Zero()
    try io.Random(mut octets)
    octets[6] = octets[6] & 0x0F | 0x40
    octets[8] = octets[8] & 0x3F | 0x80
    return Uuid(octets)
}
