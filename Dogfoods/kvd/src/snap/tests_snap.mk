// Why: a snapshot is read by binary search over mapped bytes.
// What: tests of View.Find, the trailer's checksum and the magic check.
// How: builds a two-entry snapshot in a buffer and reads it back.

import std.binary
import std.hash

/// A snapshot of generation 4 holding `a = 1` and `b = 22`, in `out`;
/// returns its length.
TwoEntries(out: mut []u8): int {
    for i, c in Magic.AsBytes() {
        out[i] = c
    }
    binary.Little.PutU64(out, 8, 4).Must()
    binary.Little.PutU64(out, 16, 0).Must()
    binary.Little.PutU64(out, 24, 2).Must()
    binary.Little.PutU32(out, 32, hash.Crc32(out[..32])).Must()
    first := HeaderSize + 16
    second := first + EntryHead + 2
    binary.Little.PutU64(out, HeaderSize, Cast[u64](first)).Must()
    binary.Little.PutU64(out, HeaderSize + 8, Cast[u64](second)).Must()
    binary.Little.PutU16(out, first, 1).Must()
    binary.Little.PutU32(out, first + 2, 1).Must()
    out[first + EntryHead] = b'a'
    out[first + EntryHead + 1] = b'1'
    binary.Little.PutU16(out, second, 1).Must()
    binary.Little.PutU32(out, second + 2, 2).Must()
    out[second + EntryHead] = b'b'
    out[second + EntryHead + 1] = b'2'
    out[second + EntryHead + 2] = b'2'
    end := second + EntryHead + 3
    binary.Little.PutU32(out, end, hash.Crc32(out[HeaderSize..end])).Must()
    return end + 4
}

test "a snapshot's keys are found by binary search, and a missing one is not" {
    var buf: [128]u8 = [0; 128]
    n := TwoEntries(mut buf[..])
    v := Check(buf[..n]).Must()
    Assert(v.Len() == 2)
    Assert(v.Entry(-1).IsNone() && v.Entry(2).IsNone())
    Assert(v.Info().generation == 4)
    Assert(v.Find("a").Must() == "1")
    Assert(v.Find("b").Must() == "22")
    Assert(v.Find("c").IsNone())
}

test "a flipped byte in the entries fails the trailer's checksum" {
    var buf: [128]u8 = [0; 128]
    n := TwoEntries(mut buf[..])
    buf[n - 6] = b'3'
    _ = Check(buf[..n]) else e {
        match e {
            Damaged(offset) {
                Assert(offset == i64(n - 4))
            }
            _ {
                Assert(false)
            }
        }
        return
    }
    Assert(false)
}

test "bytes that are no snapshot are refused before anything is read" {
    var buf: [128]u8 = [0; 128]
    _ = Check(buf[..60]) else e {
        match e {
            NotSnapshot {}
            _ {
                Assert(false)
            }
        }
        return
    }
    Assert(false)
}

test "a snapshot with an oversized index offset is damaged at that slot" {
    var buf: [128]u8 = [0; 128]
    n := TwoEntries(mut buf[..])
    // An in-range trailer checksum does not imply the offset fits in an int.
    for i in HeaderSize..HeaderSize + 8 {
        buf[i] = 255
    }
    binary.Little.PutU32(mut buf[..], n - 4, hash.Crc32(buf[HeaderSize..n - 4])).Must()
    _ = Check(buf[..n]) else e {
        match e {
            Damaged(offset) { Assert(offset == i64(HeaderSize)) }
            _ { Assert(false) }
        }
        return
    }
    Assert(false)
}

test "a snapshot timestamp stores signed Unix nanoseconds" {
    var buf: [128]u8 = [0; 128]
    n := TwoEntries(mut buf[..])
    for i in 16..24 {
        buf[i] = 255
    }
    binary.Little.PutU32(mut buf[..], 32, hash.Crc32(buf[..32])).Must()
    v := Check(buf[..n]).Must()
    Assert(v.Info().written.UnixNanos() == -1)
}
