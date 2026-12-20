// Why: a client can wait for the selected port on a pipe before dialing.
// What: the complete announcement and an error flushing a short line.
// How: buffer more than the line and inspect the sink before closing it.

import std.http
import std.text

struct AddressSink {
    sent: int
    refuse: bool
}

const Line = "listening http://127.0.0.1:35001 (h1)\n"

SendAddress(dst: mut AddressSink, bytes: []u8): WriteError!void {
    if dst.refuse { fail WriteError }
    for b in bytes {
        Assert(b == Line.Byte(dst.sent))
        dst.sent += 1
    }
}

const AddressOut = text.Sink[AddressSink].New(SendAddress)

test "Relay metrics and origin listeners report their port through a buffered writer" {
    for refuse in [false, true] {
        var dst := AddressSink(sent: 0, refuse)
        var bytes: [256]u8 = Zero()
        var w := (&AddressOut).Writer(mut dst, mut bytes)
        match WriteAddress(mut w, "http://127.0.0.1:35001", http.HttpVersion.Http11) {
            ok(_) { Assert(!refuse && dst.sent == Line.Len()) }
            err(WriteError) { Assert(refuse && dst.sent == 0) }
        }
    }
}
