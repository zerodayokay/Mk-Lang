// Why: fixed-width Unicode data from native tools has no WHATWG label.
// What: explicit utf-32le and utf-32be codecs local to textkit.
// How: read one four-byte word at a time. Reserve the codec's empty
// sentinel for end-of-stream and reject it when it occurs as data.

import std.binary
import std.encoding

const Absent: u32 = 0xFFFFFFFF

/// Recognizes only the two byte orders. The caller chooses how to
/// interpret other labels. Neither order strips or inserts a BOM.
export FixedUnicode(label: str): ?encoding.Encoding {
    return match label {
        "utf-32le" {
            some(encoding.Encoding.Of(encoding.Codec(
                name: LittleName,
                decode: LittleRead,
                encode: LittleWrite,
            )))
        }
        "utf-32be" {
            some(encoding.Encoding.Of(encoding.Codec(
                name: BigName,
                decode: BigRead,
                encode: BigWrite,
            )))
        }
        _ { none }
    }
}

LittleName(): str { return "UTF-32LE" }
BigName(): str { return "UTF-32BE" }

LittleRead(b: []u8, i: int, last: bool, state: u8): (n: int, c: u32, c2: u32, state: u8) {
    return Word(binary.Little, b, i, state)
}

BigRead(b: []u8, i: int, last: bool, state: u8): (n: int, c: u32, c2: u32, state: u8) {
    return Word(binary.Big, b, i, state)
}

Word(order: binary.Order, b: []u8, i: int, state: u8): (n: int, c: u32, c2: u32, state: u8) {
    c := order.U32(b, i) else return (n: 0, c: Absent, c2: Absent, state)
    // The codec driver checks surrogates and values above U+10FFFF.
    scalar := if c == Absent { u32(0x110000) } else { c }
    return (n: 4, c: scalar, c2: Absent, state)
}

LittleWrite(c: u32, state: u8, out: mut []u8): (n: int, state: u8) {
    return PutWord(binary.Little, c, state, mut out)
}

BigWrite(c: u32, state: u8, out: mut []u8): (n: int, state: u8) {
    return PutWord(binary.Big, c, state, mut out)
}

PutWord(order: binary.Order, c: u32, state: u8, out: mut []u8): (n: int, state: u8) {
    if c == Absent { return (n: 0, state) }
    order.PutU32(mut out, 0, c) else return (n: -1, state)
    return (n: 4, state)
}
