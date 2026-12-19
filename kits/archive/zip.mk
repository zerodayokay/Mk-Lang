// Why: ZIP repeats file declarations and encodes times and permissions
// differently from tar.
// What: ZIP32 record fields, checked civil times and bounded extra fields.
// How: keep the original flags and packed time until the central directory
// has been reconciled with the local records.

import std.binary
import std.time

const Local: u32 = 0x04034b50
const Central: u32 = 0x02014b50
const EndZip: u32 = 0x06054b50
const Descriptor: u32 = 0x08074b50
const HasDescriptor: u16 = 8
const UtfName: u16 = 0x800

struct Record {
    offset: int
    version: u16
    flags: u16
    method: u16
    stamp: u32
    modified: ?i64
    crc: u32
    compressed: int
    size: int
    checked: bool
}

// Only fixed-size records and length-checked fields reach these accessors.
Short(b: []u8, at: int): u16 {
    return binary.Little.U16(b, at).Must()
}

Word(b: []u8, at: int): u32 {
    return binary.Little.U32(b, at).Must()
}

SetShort(b: mut []u8, at: int, value: u16) {
    binary.Little.PutU16(b, at, value).Must()
}

SetWord(b: mut []u8, at: int, value: u32) {
    binary.Little.PutU32(b, at, value).Must()
}

DosDate(stamp: u32): Invalid!?i64 {
    if stamp == 0 { return none }
    year := 1980 + Cast[i32](stamp >> 25)
    month := int((stamp >> 21) & 15)
    day := int((stamp >> 16) & 31)
    hour := i64((stamp >> 11) & 31)
    minute := i64((stamp >> 5) & 63)
    second := i64(stamp & 31) * 2
    date := time.CivilDate.New(year, month, day) else fail Invalid(problem: Problem.Header)
    if hour >= 24 || minute >= 60 || second >= 60 { fail Invalid(problem: Problem.Header) }
    return some(date.Days() * 86400 + hour * 3600 + minute * 60 + second)
}

PackedDate(value: ?i64): Invalid!u32 {
    // The extended timestamp preserves seconds for dates below the DOS
    // epoch. Otherwise the legacy field has two-second precision.
    stamp := value else return 0x00210000
    if stamp < -2147483648 { fail Invalid(problem: Problem.Unsupported) }
    if stamp < 315532800 { return 0x00210000 }
    date := time.CivilDate.FromDays(stamp / 86400) else fail Invalid(problem: Problem.Unsupported)
    f := date.Fields()
    if f.year > 2107 { fail Invalid(problem: Problem.Unsupported) }
    return Cast[u32](f.year - 1980) << 25 | Cast[u32](f.month) << 21 | Cast[u32](f.day) << 16 |
        Cast[u32](stamp / 3600 % 24) << 11 | Cast[u32](stamp / 60 % 60) << 5 |
        Cast[u32](stamp % 60 / 2)
}

ZipExtra(b: []u8): Invalid!?i64 {
    var at := 0
    var modified: ?i64 = none
    for at < b.Len() {
        if b.Len() - at < 4 { fail Invalid(problem: Problem.Header) }
        id := Short(b, at)
        n := int(Short(b, at + 2))
        at += 4
        if n > b.Len() - at { fail Invalid(problem: Problem.Header) }
        match id {
            0x5455 {
                if n == 0 { fail Invalid(problem: Problem.Header) }
                if b[at] & 1 != 0 {
                    if n < 5 || modified.IsSome() { fail Invalid(problem: Problem.Header) }
                    modified = some(i64(Trunc[i32](Word(b, at + 1))))
                }
            }
            // NTFS timestamps, Info-ZIP IDs and JAR marker. No paths.
            0x000a | 0x7875 | 0x7855 | 0xcafe {}
            _ { fail Invalid(problem: Problem.Unsupported) }
        }
        at += n
    }
    return modified
}

TimeExtra(b: mut []u8, value: ?i64): int {
    stamp := value else return 0
    if stamp < -2147483648 || stamp > 2147483647 { return 0 }
    SetShort(b, 0, 0x5455)
    SetShort(b, 2, 5)
    b[4] = 1
    SetWord(b, 5, Trunc[u32](stamp))
    return 9
}

ReadSignature(input: mut Input): Error!u32 {
    var bytes: [4]u8 = Zero()
    try input.Exact(mut bytes)
    return Word(&bytes, 0)
}
