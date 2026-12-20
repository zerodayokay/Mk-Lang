// Why: signed channel, calibration and timestamp fields are exchanged
// between data loggers in two byte orders.
// What: encode and decode a fixed 18-byte meter frame with CRC-32C.
// How: use signed widths of 16, 32 and 64 bits followed by an unsigned
// 32-bit checksum in the same byte order. Cross-check cursor access with
// explicit offsets, and incremental checksums with the full payload.

import std.ascii
import std.binary
import std.hash

const Payload = 14
const FrameSize = Payload + 4

struct Frame {
    channel: i16
    bias: i32
    stamp: i64
}

OrderOf(token: str): Invalid!binary.Order {
    b := token.AsBytes()
    if b.Len() != 2 || ascii.Lower(b[1]) != b'e' { fail Invalid }
    match ascii.Lower(b[0]) {
        b'b' { return binary.Big }
        b'l' { return binary.Little }
        _ { fail Invalid }
    }
}

Hex(s: str, out: mut []u8): Invalid!int {
    input := s.AsBytes()
    if input.Len() % 2 != 0 || input.Len() / 2 > out.Len() { fail Invalid }
    for i in 0..input.Len() / 2 {
        high := ascii.HexValue(input[i * 2]) else fail Invalid
        low := ascii.HexValue(input[i * 2 + 1]) else fail Invalid
        out[i] = (high << 4) | low
    }
    return input.Len() / 2
}

Crc(data: []u8): Inconsistent!u32 {
    var state := hash.Crc32cState.New()
    state.Bytes(data[..2])
    state.Bytes(data[2..6])
    state.Bytes(data[6..])
    sum := state.Sum()
    if sum != hash.Crc32c(data) { fail Inconsistent }
    return sum
}

Pack(out: mut []u8, order: binary.Order, frame: Frame): Problem!void {
    var w := binary.Writer.New(out, order)
    try w.PutI16(frame.channel)
    try w.PutI32(frame.bias)
    try w.PutI64(frame.stamp)
    if w.Position() != Payload || w.Remaining() != 4 { fail Inconsistent }
    check := try Crc(out[..Payload])
    try order.PutU32(out, Payload, check)
}

Unpack(data: []u8, order: binary.Order): Problem!Frame {
    var cursor := binary.Cursor.New(data, order)
    channel := try cursor.I16()
    bias := try cursor.I32()
    stamp := try cursor.I64()
    expected := try cursor.U32()
    if cursor.Remaining() != 0 || expected != (try Crc(data[..Payload])) { fail Invalid }
    if channel != (try order.I16(data, 0)) ||
        bias != (try order.I32(data, 2)) || stamp != (try order.I64(data, 6)) { fail Inconsistent }
    return Frame(channel, bias, stamp)
}

Encode(sys: &System): Problem!void {
    args := sys.args
    if args.Len() != 6 { fail Invalid }
    order := try OrderOf(args[2])
    channel := args[3].ParseInt() else fail Invalid
    bias := args[4].ParseInt() else fail Invalid
    stamp := args[5].ParseInt() else fail Invalid
    if channel < -32768 || channel > 32767 || bias < -2147483648 || bias > 2147483647 { fail Invalid }
    frame := Frame(channel: Cast[i16](channel), bias: Cast[i32](bias), stamp)
    var data: [FrameSize]u8 = [0; FrameSize]
    try Pack(mut data, order, frame)
    decoded := try Unpack(&data, order)
    if decoded.channel != frame.channel || decoded.bias != frame.bias || decoded.stamp != frame.stamp {
        fail Inconsistent
    }
    digits := "0123456789abcdef".AsBytes()
    var hex: [FrameSize * 2]u8 = [0; FrameSize * 2]
    for i in 0..FrameSize {
        hex[i * 2] = digits[int(data[i] >> 4)]
        hex[i * 2 + 1] = digits[int(data[i] & 15)]
    }
    try sys.Print("{hex}\n", (hex: str.From(&hex).Must()))
}

Decode(sys: &System): Problem!void {
    args := sys.args
    if args.Len() != 4 { fail Invalid }
    order := try OrderOf(args[2])
    var data: [FrameSize]u8 = [0; FrameSize]
    n := try Hex(args[3], mut data)
    frame := try Unpack(data[..n], order)
    // Reconstruct just the payload through the offset interface.
    var copy: [Payload]u8 = [0; Payload]
    try order.PutI16(mut copy, 0, frame.channel)
    try order.PutI32(mut copy, 2, frame.bias)
    try order.PutI64(mut copy, 6, frame.stamp)
    for i in 0..Payload {
        if copy[i] != data[i] { fail Inconsistent }
    }
    try sys.Print(
        "channel {channel} bias {bias} stamp {stamp}\n",
        (channel: frame.channel, bias: frame.bias, stamp: frame.stamp),
    )
}
