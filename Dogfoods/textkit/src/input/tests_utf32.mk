// Why: a four-byte unit can resemble a codec marker or be split at EOF.
// What: the extreme valid scalars and invalid words in both byte orders.
// How: check against literal byte sequences, including every short tail.

test "textkit UTF-32 rejects incomplete units, surrogates and invalid scalars" (sys: &System) {
    for label in ["utf-32le", "utf-32be"] {
        enc := FixedUnicode(label) else { Panic("missing codec") }
        some_bytes := if label == "utf-32le" {
            b"\x00\x00\x00\x00\xff\xff\x10\x00"
        } else {
            b"\x00\x00\x00\x00\x00\x10\xff\xff"
        }
        s := "\u{0}\u{10FFFF}"
        Assert(try enc.DecodeStrict(sys.arena, some_bytes) == s)
        encoded := try enc.Encode(sys.arena, s)
        Assert(encoded.Len() == some_bytes.Len())
        for i in 0..encoded.Len() { Assert(encoded[i] == some_bytes[i]) }
        bad := if label == "utf-32le" {
            b"\x00\xd8\x00\x00\xff\xff\xff\xff\x00\x00\x11\x00"
        } else {
            b"\x00\x00\xd8\x00\xff\xff\xff\xff\x00\x11\x00\x00"
        }
        Assert(try enc.Decode(sys.arena, bad) == "���")
        for n in 1..4 {
            Assert(try enc.Decode(sys.arena, some_bytes[..n]) == "�")
        }
    }
}
