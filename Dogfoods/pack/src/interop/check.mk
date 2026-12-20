// Why: platform and build changes must preserve the bytes other
// implementations can read.
// What: independent checks with the built-in public fixtures.
// How: compare exact bytes for deterministic outputs. Round-trip the
// randomized results through the matching public library API.

import std.crypto
import std.encoding

export const Suites: []str = ["aes", "tags", "ed25519", "p384", "rsa", "streams"]

export error Mismatch
export type Error = Mismatch | OutOfMemory | Canceled | crypto.Error | encoding.Error

/// Run a named group without accepting any caller-supplied key material.
export Check(sys: &System, suite: str): Error!void {
    var scratch := try sys.arena.Sub()
    defer scratch.Free()
    match suite {
        "aes" { try Blocks(&scratch) }
        "tags" { try Tags(&scratch, sys.heap, sys.io) }
        "ed25519" { try SignedRecords(&scratch) }
        "p384" { try Agreement(&scratch, sys.io) }
        "rsa" { try Envelope(&scratch, sys.io) }
        "streams" { try Streams(&scratch) }
        _ { fail Mismatch }
    }
}

Expect(a: &Arena, bytes: []u8, fixture: str): Error!void {
    want := try encoding.HexDecode(a, fixture)
    if !crypto.Equal(bytes, want) { fail Mismatch }
}

Block(a: &Arena, hex: str): Error![16]u8 {
    buf := try encoding.HexDecode(a, hex)
    if buf.Len() != 16 { fail Mismatch }
    var result: [16]u8 = [0; 16]
    (mut result[..]).CopyFrom(buf)
    return result
}
