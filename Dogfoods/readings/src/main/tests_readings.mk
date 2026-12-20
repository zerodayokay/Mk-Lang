// Why: a full-size product can overflow even when the final quotient fits.
// What: check apportionment against exhaustive small integer arithmetic
// and verify encode/decode across both orders and signed extremes.
// How: compare with ordinary division, then vary one field at a time
// and force every truncated prefix through the decoder.

import std.binary

test "readings allocation agrees with narrow arithmetic" {
    for x in 0..32 {
        for y in 0..32 {
            for z in 1..17 {
                result := try Allocate(Cast[u64](x), Cast[u64](y), 11, Cast[u64](z))
                Assert(!result.wide)
                Assert(result.quotient == Cast[u64]((x * y + 11) / z))
                Assert(result.remaining == Cast[u64]((x * y + 11) % z))
            }
        }
    }
}

test "readings both byte orders preserve signed endpoints and reject prefixes" {
    for order in [binary.Big, binary.Little] {
        for v in [-32768, -1, 0, 1, 32767] {
            frame := Frame(channel: Cast[i16](v), bias: -2147483648, stamp: 9223372036854775807)
            var data: [FrameSize]u8 = [0; FrameSize]
            try Pack(mut data, order, frame)
            decoded := try Unpack(&data, order)
            Assert(decoded.channel == frame.channel)
            Assert(decoded.bias == frame.bias && decoded.stamp == frame.stamp)
            for n in 0..FrameSize {
                _ = Unpack(data[..n], order) else continue
                Panic("truncated frame accepted")
            }
        }
    }
}
