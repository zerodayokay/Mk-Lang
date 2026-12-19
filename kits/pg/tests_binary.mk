// Why: both ends of a mock connection could agree on a wrong field layout.
// What: byte fixtures for a frontend message and for DataRow lengths.
// How: compare transmitted bytes and allocation counts, then cut a valid row
// at each byte.

import std.mem

test "PG-Binary query and cancel messages have the exact wire layout" (sys: &System) {
    requests := mem.Failing.New(sys.heap.Alloc(), -1)
    a := requests.Alloc()
    var wire := try Wire.New(a, 64)
    defer wire.Free(a)
    before := requests.Requests()
    try wire.WriteQuery(a, "x")
    try wire.WriteCancelRequest(a, -2, 0x1234_5678)
    Assert(before > 0 && requests.Requests() == before)
    expected: [23]u8 = [
        b'Q', 0, 0, 0, 6, b'x', 0,
        0, 0, 0, 16, 4, 210, 22, 46,
        255, 255, 255, 254, 0x12, 0x34, 0x56, 0x78,
    ]
    Assert(wire.tx_buf.Len() == expected.Len())
    for i, b in expected {
        Assert(wire.tx_buf.Items()[i] == b)
    }
}

test "PG-Binary DataRow distinguishes null, empty and truncated fields" (sys: &System) {
    a := sys.arena
    var body: [17]u8 = [
        0, 3,
        0, 0, 0, 3, b'a', b'b', b'c',
        255, 255, 255, 255,
        0, 0, 0, 0,
    ]
    for cut in 0..body.Len() {
        var cells := List[?[]u8].New(a)
        AppendDataRow(a, body[..cut], 3, 3, mut cells) else e {
            match e {
                Protocol(detail) {
                    expected := if cut < 2 {
                        "truncated DataRow"
                    } else if cut >= 6 && cut < 9 {
                        "invalid DataRow cell length"
                    } else {
                        "truncated DataRow cell length"
                    }
                    Assert(detail == expected)
                }
                _ { fail e }
            }
            continue
        }
        Assert(false)
    }
    var cells := List[?[]u8].New(a)
    try AppendDataRow(a, body[..], 3, 3, mut cells)
    body[6] = b'x'
    Assert(cells.Len() == 3)
    Assert(str.From(cells.Items()[0].Must()).Must() == "abc")
    Assert(cells.Items()[1].IsNone())
    Assert(cells.Items()[2].Must().Len() == 0)

    body[12] = 254 // -2 is invalid, only -1 means NULL.
    AppendDataRow(a, body[..], 3, 3, mut cells) else e {
        match e {
            Protocol(detail) { Assert(detail == "invalid DataRow cell length") }
            _ { fail e }
        }
        return
    }
    Assert(false)
}
