// Why: unanchored DFA scans spend most of their time skipping bytes that
// cannot start a match; SIMD rare-byte-pair and multi-branch fixed-offset
// prefilters jump ahead to candidate positions in O(n / 16).
//
// What: LetterRank, ByteRank, PrePair, RarePair, PairOf, FindPre, FindPreByte,
// FindPrePairWide, FindPrePair, PreCheck, PreBranch, PreAlt, EmptyPreAlt, and
// FindPreAlt.
//
// How: picks rare bytes by English text frequency order (ByteRank / RarePair)
// and scans 16 bytes at a time via std.simd (or wider AVX2/AVX-512 kernels in
// std.simd.kernel), falling back to core.FindFrom when candidate verification
// exceeds its budget so worst-case time stays linear.

import std.core
import std.raw
import std.simd
import std.simd.kernel

// LetterRank is ByteRank's order of the lowercase letters a to z: English
// text's letter frequency order "etaoinshrdlcumwfgypbvkjxqz" as 250 minus
// 6 per place (e 250, t 244, ..., z 100).
const LetterRank: [26]u8 = [
    238,
    136,
    184,
    196,
    250,
    160,
    154,
    208,
    226,
    118,
    124,
    190,
    172,
    220,
    232,
    142,
    106,
    202,
    214,
    244,
    178,
    130,
    166,
    112,
    148,
    100,
]

// ByteRank estimates how common byte c is in text, higher the commoner:
// space first, the lowercase letters in English frequency order, then
// line breaks, sentence punctuation and the punctuation of logs and code
// (= : / _ - " ' ( ) ;), digits, uppercase letters at half their
// lowercase rank, other printable ASCII, UTF-8 bytes, and control bytes
// last. Only the order matters: RarePair takes the lowest.
ByteRank(c: u8): int {
    if c == 0x20 {
        return 255
    }
    lr := &LetterRank
    if c >= 0x61 && c <= 0x7A {
        return Cast[int](lr[Cast[int](c - 0x61)])
    }
    if c == 0x0A || c == 0x2E || c == 0x2C || c == 0x3D || c == 0x3A || c == 0x2F || c == 0x5F || c == 0x2D || c == 0x22 || c == 0x27 || c == 0x28 || c == 0x29 || c == 0x3B {
        return 150
    }
    if c >= 0x30 && c <= 0x39 {
        return 120
    }
    if c >= 0x41 && c <= 0x5A {
        return Cast[int](lr[Cast[int](c - 0x41)]) / 2
    }
    if (c >= 0x21 && c <= 0x7E) || c == 0x09 || c == 0x0D {
        return 80
    }
    if c >= 0x80 {
        return 60
    }
    return 10
}

// PrePair is the two places of a prefix the pair filter loads, lo < hi.
struct PrePair {
    lo: int
    hi: int
}

// RarePair is the places lo < hi the pair filter loads for p (at least
// 2 bytes): the byte of p with the lowest ByteRank, and the lowest-ranked
// of the bytes at least half p's length (and at least 2) away from it, the
// earlier place on a tie; any other byte when none is that far (2 or 3
// bytes). Rare bytes are the least likely to be in place by chance, as the
// memchr crate picks its packed pair by a frequency rank; bytes close
// together are not independent in text (in a log, "=5" of the prefix
// "status=5" is in place in every "dur=5..."), so the second is taken
// apart from the first, toward Mula's first and last.
RarePair(p: []u8): PrePair {
    m := p.Len()
    var a := 0
    for k in 1..m {
        if ByteRank(p[k]) < ByteRank(p[a]) {
            a = k
        }
    }
    gap := if m / 2 < 2 { 2 } else { m / 2 }
    var b := -1
    for k in 0..m {
        if k + gap <= a || k >= a + gap {
            if b < 0 || ByteRank(p[k]) < ByteRank(p[b]) {
                b = k
            }
        }
    }
    if b < 0 {
        for k in 0..m {
            if k != a && (b < 0 || ByteRank(p[k]) < ByteRank(p[b])) {
                b = k
            }
        }
    }
    if a < b {
        return PrePair(lo: a, hi: b)
    }
    return PrePair(lo: b, hi: a)
}

// FindPre is the first index at or after from where pre occurs in s, as
// core.FindFrom. One byte is simd.IndexByte (memchr). Longer, 16 start
// positions a step are kept where the two bytes of pre that RarePair chose are
// in place (two compares of two loads, ANDed: Mula's SIMD-friendly substring
// search, the memchr crate's packed pair), and each kept one is verified with
// simd.Equal. The verification is budgeted: once its bytes exceed the bytes
// scanned plus 4,096, the rest goes to core.FindFrom's Two-Way search, as the
// memchr crate falls back when its prefilter stops paying, so the whole call is
// O(n + m) whatever the text (TestSTDVECTOR_RegexFindPre).
FindPre(s: str, pre: str, from: int): ?int {
    return FindPrePair(s, pre, PairOf(pre), from)
}

// PairOf is RarePair of pre, or places 0 and 1 for a prefix shorter than 2
// bytes (FindPre does not load a pair for one).
PairOf(pre: str): PrePair {
    if pre.Len() < 2 {
        return PrePair(lo: 0, hi: 1)
    }
    return RarePair(pre.AsBytes())
}

// FindPreByte finds the first occurrence of needle in b[from..n], checking the
// first 16 bytes inline before calling simd.IndexByte so dense single-byte
// prefilters (e.g. "<[^>]*>") avoid cross-package dispatch overhead.
FindPreByte(b: []u8, from: int, needle: u8): ?int {
    n := b.Len()
    if Target.os != Os.Freestanding && n - from >= 16 {
        mask := (simd.Vec[u8, 16].FromSlice(b, from) == simd.Vec[u8, 16].Splat(needle)).Bits()
        if mask != 0 {
            return some(from +% raw.Ctz64(mask))
        }
        if from +% 16 == n {
            return none
        }
        k := simd.IndexByte(b[from +% 16..n], needle) else return none
        return some(from +% 16 +% k)
    }
    k := simd.IndexByte(b[from..n], needle) else return none
    return some(from + k)
}

FindPrePairWide(s: str, b: []u8, pre: str, p: []u8, pr: PrePair, from: int): ?int {
    r := kernel.RegexFindPair(b, p, pr.lo, pr.hi, from)
    if r >= 0 {
        return some(r)
    }
    if r == -1 {
        return none
    }
    return core.FindFrom(s, pre, -2 - r)
}

// FindPrePair is FindPre with pre's pair given, as Compile keeps it, so a
// scan that restarts the prefilter after each failed candidate does not
// rank the prefix again.
FindPrePair(s: str, pre: str, pr: PrePair, from: int): ?int {
    b := s.AsBytes()
    p := pre.AsBytes()
    m := p.Len()
    n := b.Len()
    if m == 1 {
        return FindPreByte(b, from, p[0])
    }
    if m == 0 || m > n - from {
        return core.FindFrom(s, pre, from)
    }
    l := n - m + 1
    if l - from >= 256 {
        return FindPrePairWide(s, b, pre, p, pr, from)
    }
    if Target.os == Os.Freestanding || l - from < 16 {
        return core.FindFrom(s, pre, from)
    }
    lo := pr.lo
    hi := pr.hi
    first := simd.Vec[u8, 16].Splat(p[lo])
    second := simd.Vec[u8, 16].Splat(p[hi])
    w1 := b[lo..lo + l]
    w2 := b[hi..hi + l]
    var i := from
    var work := 0
    for i + 16 <= l {
        var mask := ((simd.Vec[
            u8,
            16,
        ].FromSlice(w1, i) == first) & (simd.Vec[u8, 16].FromSlice(w2, i) == second)).Bits()
        for mask != 0 {
            c := i +% raw.Ctz64(mask)
            if simd.Equal(b[c..c +% m], p) {
                return some(c)
            }
            work += m
            mask = mask & (mask -% 1)
        }
        i = i +% 16
        if work > i - from + 4096 {
            return core.FindFrom(s, pre, i)
        }
    }
    if i < l {
        t := l - 16
        var mask := ((simd.Vec[
            u8,
            16,
        ].FromSlice(
            w1,
            t,
        ) == first) & (simd.Vec[u8, 16].FromSlice(w2, t) == second)).Bits() >> (16 - (l - i))
        for mask != 0 {
            c := i +% raw.Ctz64(mask)
            if simd.Equal(b[c..c +% m], p) {
                return some(c)
            }
            mask = mask & (mask -% 1)
        }
    }
    return none
}

// One fixed-offset byte check of a multi-branch prefilter:
// (b[i + off] | fold) == want, where fold is 0 (exact) or 0x20 (ASCII letter).
struct PreCheck {
    off: u8
    want: u8
    fold: u8
}

struct PreBranch {
    len: u8
    c: [8]PreCheck
}

// PreAlt is a SIMD prefilter for an unanchored pattern whose every match
// satisfies at least one of n (1..4) fixed-offset branches.
// mode: 0 off, 1 = 1-byte start set (2..4 bytes, off 0, exact),
// 2 = 2-branch exact (up to 8 checks/branch), 3 = up to 4-branch (exact or folded).
struct PreAlt {
    mode: u8
    n: u8
    max_off: u8
    fold: bool
    br: [4]PreBranch
}

EmptyPreAlt(): PreAlt {
    return Zero()
}

// FindPreAlt returns the first position >= from where at least one branch of
// alt matches its SIMD byte checks, or the first unchecked tail position (or
// b.Len() when mode 1 finds no start byte in b[from..]).
// Caller guarantees from + alt.max_off + 16 <= b.Len().
FindPreAlt(b: []u8, alt: &PreAlt, from: int): int {
    if alt.mode == 1 {
        set: [4]u8 = [
            alt.br[0].c[0].want,
            alt.br[1].c[0].want,
            alt.br[2].c[0].want,
            alt.br[3].c[0].want,
        ]
        if k := simd.IndexAny(b[from..], set[0..Cast[int](alt.n)]) {
            return from +% k
        }
        return b.Len()
    }
    if Target.os == Os.Freestanding {
        return from
    }
    l := b.Len() - Cast[int](alt.max_off)
    var i := from
    if alt.mode == 2 {
        a := alt.br[0].c
        d := alt.br[1].c
        a_len := Cast[int](alt.br[0].len)
        b_len := Cast[int](alt.br[1].len)
        if (a_len > 4 || b_len > 4) && l - i >= 64 {
            a_off: [8]u8 = [
                a[0].off,
                a[1].off,
                a[2].off,
                a[3].off,
                a[4].off,
                a[5].off,
                a[6].off,
                a[7].off,
            ]
            a_want: [8]u8 = [
                a[0].want,
                a[1].want,
                a[2].want,
                a[3].want,
                a[4].want,
                a[5].want,
                a[6].want,
                a[7].want,
            ]
            b_off: [8]u8 = [
                d[0].off,
                d[1].off,
                d[2].off,
                d[3].off,
                d[4].off,
                d[5].off,
                d[6].off,
                d[7].off,
            ]
            b_want: [8]u8 = [
                d[0].want,
                d[1].want,
                d[2].want,
                d[3].want,
                d[4].want,
                d[5].want,
                d[6].want,
                d[7].want,
            ]
            return kernel.RegexFindPreAlt2(
                b,
                i,
                Cast[int](alt.max_off),
                a_len,
                b_len,
                a_off,
                a_want,
                b_off,
                b_want,
            )
        }
        va0 := simd.Vec[u8, 16].Splat(a[0].want)
        vb0 := simd.Vec[u8, 16].Splat(d[0].want)
        if a_len <= 2 && b_len <= 2 {
            va1 := simd.Vec[u8, 16].Splat(a[1].want)
            vb1 := simd.Vec[u8, 16].Splat(d[1].want)
            a0o := Cast[int](a[0].off)
            a1o := Cast[int](a[1].off)
            b0o := Cast[int](d[0].off)
            b1o := Cast[int](d[1].off)
            for _ in 0..2 {
                if i +% 16 > l {
                    return i
                }
                m0 := if a_len == 1 {
                    simd.Vec[u8, 16].FromSlice(b, i +% a0o) == va0
                } else {
                    (simd.Vec[u8, 16].FromSlice(
                        b,
                        i +% a0o,
                    ) == va0) & (simd.Vec[u8, 16].FromSlice(b, i +% a1o) == va1)
                }
                m1 := if b_len == 1 {
                    simd.Vec[u8, 16].FromSlice(b, i +% b0o) == vb0
                } else {
                    (simd.Vec[u8, 16].FromSlice(
                        b,
                        i +% b0o,
                    ) == vb0) & (simd.Vec[u8, 16].FromSlice(b, i +% b1o) == vb1)
                }
                mask := (m0 | m1).Bits()
                if mask != 0 {
                    return i +% raw.Ctz64(mask)
                }
                i = i +% 16
            }
            if l - i >= 128 {
                a_off: [8]u8 = [
                    a[0].off,
                    a[1].off,
                    a[2].off,
                    a[3].off,
                    a[4].off,
                    a[5].off,
                    a[6].off,
                    a[7].off,
                ]
                a_want: [8]u8 = [
                    a[0].want,
                    a[1].want,
                    a[2].want,
                    a[3].want,
                    a[4].want,
                    a[5].want,
                    a[6].want,
                    a[7].want,
                ]
                b_off: [8]u8 = [
                    d[0].off,
                    d[1].off,
                    d[2].off,
                    d[3].off,
                    d[4].off,
                    d[5].off,
                    d[6].off,
                    d[7].off,
                ]
                b_want: [8]u8 = [
                    d[0].want,
                    d[1].want,
                    d[2].want,
                    d[3].want,
                    d[4].want,
                    d[5].want,
                    d[6].want,
                    d[7].want,
                ]
                return kernel.RegexFindPreAlt2(
                    b,
                    i,
                    Cast[int](alt.max_off),
                    a_len,
                    b_len,
                    a_off,
                    a_want,
                    b_off,
                    b_want,
                )
            }
            for i +% 16 <= l {
                m0 := if a_len == 1 {
                    simd.Vec[u8, 16].FromSlice(b, i +% a0o) == va0
                } else {
                    (simd.Vec[u8, 16].FromSlice(
                        b,
                        i +% a0o,
                    ) == va0) & (simd.Vec[u8, 16].FromSlice(b, i +% a1o) == va1)
                }
                m1 := if b_len == 1 {
                    simd.Vec[u8, 16].FromSlice(b, i +% b0o) == vb0
                } else {
                    (simd.Vec[u8, 16].FromSlice(
                        b,
                        i +% b0o,
                    ) == vb0) & (simd.Vec[u8, 16].FromSlice(b, i +% b1o) == vb1)
                }
                mask := (m0 | m1).Bits()
                if mask != 0 {
                    return i +% raw.Ctz64(mask)
                }
                i = i +% 16
            }
            return i
        }
        va1 := simd.Vec[u8, 16].Splat(a[1].want)
        va2 := simd.Vec[u8, 16].Splat(a[2].want)
        va3 := simd.Vec[u8, 16].Splat(a[3].want)
        vb1 := simd.Vec[u8, 16].Splat(d[1].want)
        vb2 := simd.Vec[u8, 16].Splat(d[2].want)
        vb3 := simd.Vec[u8, 16].Splat(d[3].want)
        // Check first 32 bytes inline to avoid cross-package / Cpu() overhead on dense matches.
        for _ in 0..2 {
            if i +% 16 > l {
                return i
            }
            m0 := (simd.Vec[u8, 16].FromSlice(b, i +% Cast[int](a[0].off)) == va0) &
                (simd.Vec[u8, 16].FromSlice(b, i +% Cast[int](a[1].off)) == va1) &
                (simd.Vec[u8, 16].FromSlice(b, i +% Cast[int](a[2].off)) == va2) &
                (simd.Vec[u8, 16].FromSlice(b, i +% Cast[int](a[3].off)) == va3)
            m1 := (simd.Vec[u8, 16].FromSlice(b, i +% Cast[int](d[0].off)) == vb0) &
                (simd.Vec[u8, 16].FromSlice(b, i +% Cast[int](d[1].off)) == vb1) &
                (simd.Vec[u8, 16].FromSlice(b, i +% Cast[int](d[2].off)) == vb2) &
                (simd.Vec[u8, 16].FromSlice(b, i +% Cast[int](d[3].off)) == vb3)
            mask := (m0 | m1).Bits()
            if mask != 0 {
                return i +% raw.Ctz64(mask)
            }
            i = i +% 16
        }
        if l - i >= 128 {
            a_off: [8]u8 = [
                a[0].off,
                a[1].off,
                a[2].off,
                a[3].off,
                a[4].off,
                a[5].off,
                a[6].off,
                a[7].off,
            ]
            a_want: [8]u8 = [
                a[0].want,
                a[1].want,
                a[2].want,
                a[3].want,
                a[4].want,
                a[5].want,
                a[6].want,
                a[7].want,
            ]
            b_off: [8]u8 = [
                d[0].off,
                d[1].off,
                d[2].off,
                d[3].off,
                d[4].off,
                d[5].off,
                d[6].off,
                d[7].off,
            ]
            b_want: [8]u8 = [
                d[0].want,
                d[1].want,
                d[2].want,
                d[3].want,
                d[4].want,
                d[5].want,
                d[6].want,
                d[7].want,
            ]
            return kernel.RegexFindPreAlt2(
                b,
                i,
                Cast[int](alt.max_off),
                a_len,
                b_len,
                a_off,
                a_want,
                b_off,
                b_want,
            )
        }
        for i +% 16 <= l {
            m0 := (simd.Vec[u8, 16].FromSlice(b, i +% Cast[int](a[0].off)) == va0) &
                (simd.Vec[u8, 16].FromSlice(b, i +% Cast[int](a[1].off)) == va1) &
                (simd.Vec[u8, 16].FromSlice(b, i +% Cast[int](a[2].off)) == va2) &
                (simd.Vec[u8, 16].FromSlice(b, i +% Cast[int](a[3].off)) == va3)
            m1 := (simd.Vec[u8, 16].FromSlice(b, i +% Cast[int](d[0].off)) == vb0) &
                (simd.Vec[u8, 16].FromSlice(b, i +% Cast[int](d[1].off)) == vb1) &
                (simd.Vec[u8, 16].FromSlice(b, i +% Cast[int](d[2].off)) == vb2) &
                (simd.Vec[u8, 16].FromSlice(b, i +% Cast[int](d[3].off)) == vb3)
            mask := (m0 | m1).Bits()
            if mask != 0 {
                return i +% raw.Ctz64(mask)
            }
            i = i +% 16
        }
        return i
    }
    nb := Cast[int](alt.n)
    if i +% 16 <= l {
        var any := simd.Mask[u8, 16].FromBits(0)
        for k in 0..nb {
            br := alt.br[k]
            c := br.c
            lim_j := if Cast[int](br.len) > 4 { 4 } else { Cast[int](br.len) }
            var m := (simd.Vec[u8, 16].FromSlice(
                b,
                i +% Cast[int](c[0].off),
            ) | simd.Vec[u8, 16].Splat(c[0].fold)) == simd.Vec[
                u8,
                16,
            ].Splat(c[0].want)
            for j in 1..lim_j {
                m = m & ((simd.Vec[u8, 16].FromSlice(
                    b,
                    i +% Cast[int](c[j].off),
                ) | simd.Vec[u8, 16].Splat(c[j].fold)) == simd.Vec[
                    u8,
                    16,
                ].Splat(c[j].want))
            }
            any = any | m
        }
        mask := any.Bits()
        if mask != 0 {
            return i +% raw.Ctz64(mask)
        }
        i = i +% 16
    }
    if l - i >= 128 {
        var lens: [4]u8 = [0; 4]
        var offs: [16]u8 = [0; 16]
        var wants: [16]u8 = [0; 16]
        var folds: [16]u8 = [0; 16]
        for k in 0..nb {
            br := alt.br[k]
            lens[k] = if br.len > 4 { 4 } else { br.len }
            for j in 0..4 {
                idx := k * 4 + j
                offs[idx] = br.c[j].off
                wants[idx] = br.c[j].want
                folds[idx] = br.c[j].fold
            }
        }
        return kernel.RegexFindPreAltN(
            b,
            i,
            Cast[int](alt.max_off),
            nb,
            alt.fold,
            lens,
            offs,
            wants,
            folds,
        )
    }
    for i +% 16 <= l {
        var any := simd.Mask[u8, 16].FromBits(0)
        for k in 0..nb {
            br := alt.br[k]
            c := br.c
            lim_j := if Cast[int](br.len) > 4 { 4 } else { Cast[int](br.len) }
            var m := (simd.Vec[u8, 16].FromSlice(
                b,
                i +% Cast[int](c[0].off),
            ) | simd.Vec[u8, 16].Splat(c[0].fold)) == simd.Vec[
                u8,
                16,
            ].Splat(c[0].want)
            for j in 1..lim_j {
                m = m & ((simd.Vec[u8, 16].FromSlice(
                    b,
                    i +% Cast[int](c[j].off),
                ) | simd.Vec[u8, 16].Splat(c[j].fold)) == simd.Vec[
                    u8,
                    16,
                ].Splat(c[j].want))
            }
            any = any | m
        }
        mask := any.Bits()
        if mask != 0 {
            return i +% raw.Ctz64(mask)
        }
        i = i +% 16
    }
    return i
}
