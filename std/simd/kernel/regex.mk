// Why: unanchored regex matching spends most of its time in literal-pair and
// multi-branch alternation prefilters plus the DFA transition loop.
//
// What: RegexFindPair, RegexFindPreAlt2, RegexFindPreAltN, and RegexDfaScan
// re-exported from std.simd.
//
// How: thin forwarding wrappers over std.simd's safe implementations.

import std.simd

/// Searches b[from..] for literal p (len >= 2) using precomputed rare offsets
/// lo and hi.
export RegexFindPair(b: []u8, p: []u8, lo: int, hi: int, from: int): int {
    return simd.RegexFindPair(b, p, lo, hi, from)
}

/// Scans b[from..] for the first position matching either of two exact
/// fixed-offset branches.
export RegexFindPreAlt2(
    b: []u8,
    from: int,
    max_off: int,
    a_len: int,
    b_len: int,
    a_off: [8]u8,
    a_want: [8]u8,
    b_off: [8]u8,
    b_want: [8]u8,
): int {
    return simd.RegexFindPreAlt2(b, from, max_off, a_len, b_len, a_off, a_want, b_off, b_want)
}

/// Scans b[from..] for the first position matching any of nb (1..4) branches.
export RegexFindPreAltN(
    b: []u8,
    from: int,
    max_off: int,
    nb: int,
    fold: bool,
    lens: [4]u8,
    offs: [16]u8,
    wants: [16]u8,
    folds: [16]u8,
): int {
    return simd.RegexFindPreAltN(b, from, max_off, nb, fold, lens, offs, wants, folds)
}

/// Forward DFA inner loop without prefilter.
export RegexDfaScan(
    b: []u8,
    pos: int,
    cls: []u8,
    trans: []u32,
    st0: u32,
    eot: u32,
    earliest: bool,
): int {
    return simd.RegexDfaScan(b, pos, cls, trans, st0, eot, earliest)
}
