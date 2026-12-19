// Why: callers of the exported byte readers can pass any signed offset.
// What: check both orders and both widths, including the largest int.
// How: compare an unaligned success and require Invalid at each bad offset.

test "Image offsets ReadU16BE rejects extreme and partial fields" {
    src := b"abcde"
    Assert(ReadU16BE(src, 1).Must() == 0x6263)
    offsets := [-1, 4, 5, 9223372036854775807]
    for at in offsets {
        var invalid := false
        _ = ReadU16BE(src, at) else err {
            invalid = IsErrInvalid(err)
        }
        Assert(invalid)
    }
}

test "Image offsets ReadU16LE rejects extreme and partial fields" {
    src := b"abcde"
    Assert(ReadU16LE(src, 1).Must() == 0x6362)
    offsets := [-1, 4, 5, 9223372036854775807]
    for at in offsets {
        var invalid := false
        _ = ReadU16LE(src, at) else err {
            invalid = IsErrInvalid(err)
        }
        Assert(invalid)
    }
}

test "Image offsets ReadU32LE rejects extreme and partial fields" {
    src := b"abcde"
    Assert(ReadU32LE(src, 1).Must() == 0x65646362)
    offsets := [-1, 2, 5, 9223372036854775807]
    for at in offsets {
        var invalid := false
        _ = ReadU32LE(src, at) else err {
            invalid = IsErrInvalid(err)
        }
        Assert(invalid)
    }
}
