// Why: a parser or encoder must be able to recover at the failed field.
// What: tests of Bounds, cursor views, retries, byte order and const use.
// How: keep successful prefixes live, fail at extreme offsets and lengths,
// then retry on the same state and inspect every output byte.

CheckBounds(err: Bounds, at: int, size: int, left: int) {
    match err {
        Bounds(offset, needed, remaining) {
            Assert(offset == at && needed == size && remaining == left)
        }
    }
}

test "binary Take borrows the source across reads and bounds a nested cursor" {
    var c := Cursor.New(b"\x03\0abc\x12\x34", Little)
    count := try c.U16()
    name := try c.Take(int(count))
    var field := Cursor.New(name, Big)
    Assert(try field.U16() == 0x6162)
    _ = field.U16() else e {
        CheckBounds(e, 2, 2, 1)
        0
    }
    Assert(field.Position() == 2 && field.Remaining() == 1)
    Assert((try field.Take(1))[0] == b'c')
    Assert(try c.U16() == 0x3412)
    Assert(c.Position() == 7 && c.Remaining() == 0)
    Assert((try c.Take(0)).Len() == 0)
    Assert(try str.From(name) == "abc")
}

test "binary invalid sizes and offsets cannot wrap or change a slice" {
    min: int = -9223372036854775808
    max: int = 9223372036854775807
    var b: [3]u8 = [17; 3]
    for at in [min, -1, 3, 4, max] {
        var failed := 0
        _ = Little.U32(b[..], at) else e {
            CheckBounds(e, at, 4, 0)
            failed += 1
            0
        }
        Big.PutI64(mut b[..], at, -1) else e {
            CheckBounds(e, at, 8, 0)
            failed += 1
        }
        Assert(failed == 2)
    }
    var c := Cursor.New(b[..], Big)
    _ = try c.Take(1)
    for size in [min, -1, 3, max] {
        _ = c.Take(size) else e {
            CheckBounds(e, 1, size, 2)
            Assert(c.Position() == 1 && c.Remaining() == 2)
            continue
        }
        Assert(false)
    }
    Assert(try c.U16() == 0x1111 && b[0] == 17)
}

test "binary short output keeps the prefix and untouched suffix for a retry" {
    var b: [7]u8 = [0xAA; 7]
    var w := Writer.New(mut b[1..6], Big)
    try w.PutI16(-2)
    var failed := 0
    w.PutU32(0) else e {
        CheckBounds(e, 2, 4, 3)
        failed += 1
    }
    w.Bytes(b"four") else e {
        CheckBounds(e, 2, 4, 3)
        failed += 1
    }
    Assert(failed == 2 && w.Position() == 2 && w.Remaining() == 3)
    try w.Bytes(b"x")
    Assert(w.Position() == 3 && w.Remaining() == 2)
    Assert(b[0] == 0xAA && b[1] == 255 && b[2] == 254 && b[3] == b'x')
    Assert(b[4] == 0xAA && b[5] == 0xAA && b[6] == 0xAA)
}

test "binary empty views at either end allow only empty transfers" {
    var b: [1]u8 = [42]
    var w := Writer.New(mut b[1..], Little)
    try w.Bytes(b"")
    var failed := false
    w.Bytes(b"x") else e {
        CheckBounds(e, 0, 1, 0)
        failed = true
    }
    Assert(failed && w.Position() == 0 && w.Remaining() == 0)
    Assert(b[0] == 42)
    var c := Cursor.New(b[..0], Little)
    Assert((try c.Take(0)).Len() == 0)
    _ = c.Take(1) else e {
        CheckBounds(e, 0, 1, 0)
        Assert(c.Position() == 0 && c.Remaining() == 0)
        return
    }
    Assert(false)
}

ConstField(): i32 {
    var b: [5]u8 = [0; 5]
    var w := Writer.New(mut b[1..], Little)
    w.PutI32(-2147483648) else return 0
    var c := Cursor.New(b[1..], Little)
    return c.I32() else { 0 }
}

const FieldAtCompileTime = ConstField()

test "binary signed fields have the same bits at compile time" {
    Assert(FieldAtCompileTime == -2147483648)
}
