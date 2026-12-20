// Why: the UUID codec has several input spellings and a single wire form.
// What: fuzz_pg_uuid checks round trips and separator positions offline.
// How: byte zero selects a layout edit. The next 16 bytes give the UUID,
// padded with zeros for short inputs. Compare the grouped spelling with
// compact hex before replacing a digit with a dash or a dash with a digit.

import std.encoding
import std.testing

UuidHistory(sys: &System, data: []u8) {
    var value: [16]u8 = Zero()
    for i in 0..16 {
        if i + 1 >= data.Len() {
            break
        }
        value[i] = data[i + 1]
    }
    s := FormatUuid(sys.arena, value).Must()
    compact := encoding.HexEncode(sys.arena, &value).Must()
    for spelling in [s, compact] {
        decoded := ParseUuid(spelling).Must()
        for i in 0..16 {
            Assert(decoded[i] == value[i])
        }
    }
    var buf: [36]u8 = Zero()
    (mut buf[..]).CopyFrom(s.AsBytes())
    pos := if data.Len() == 0 { 35 } else { int(data[0]) % 36 }
    buf[pos] = if buf[pos] == b'-' { b'0' } else { b'-' }
    ExpectInvalidUuid(str.From(&buf).Must())
}

test "fuzz_pg_uuid" (sys: &System) {
    testing.FuzzSys(sys, UuidHistory)
}
