// Why: JSON parsing spends bulk string scanning and unescaping time looking
// for quotes, backslashes, and control bytes and decoding escaped strings
// without redundant UTF-8 re-validation.
//
// What: JsonNextSpecial and JsonUnescapeStr re-exported from std.simd.
//
// How: thin forwarding wrappers over std.simd's safe implementations.

import std.simd

/// Returns the first offset >= from where b[i] is '"', '\', or < 0x20, or
/// b.Len() when none exists.
export JsonNextSpecial(b: []u8, from: int): int {
    return simd.JsonNextSpecial(b, from)
}

/// Decodes a JSON string with escapes from text[start..end] (first '\' at first)
/// into out (must hold at least end - start bytes) and returns the decoded str
/// directly without a second UTF-8 validation pass.
export JsonUnescapeStr(
    out: mut []u8,
    text: str,
    start: int,
    first: int,
    end: int,
): (ok: bool, err_off: int, s: str) from out {
    return simd.JsonUnescapeStr(out, text, start, first, end)
}
