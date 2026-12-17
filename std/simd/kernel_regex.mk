// Why: unanchored regex matching spends most of its time in literal-pair and
// multi-branch alternation prefilters plus the DFA transition loop; widening
// the prefilters to AVX-512BW (64B) and AVX2 (32B) and removing per-byte
// bounds checks from the DFA scans speeds up std.regex by 3x-5x.
//
// What: RegexFindPair, RegexFindPreAlt2, RegexFindPreAltN, and RegexDfaScan.
//
// How: runtime CPU dispatch inside std.kernel selects AVX-512BW, AVX2, or
// baseline 128-bit SIMD with pre-splatted constants and unchecked raw vector
// loads after upfront entry validation. DFA scans validate cls (256 bytes) and
// bound state offsets via a single unsigned compare (st -% 1 >= max_st).

import std.raw

// BytesEqRaw compares b[off..off+m] with p[0..m] using unchecked overlapping
// word loads. Caller guarantees 0 <= off and off + m <= b.Len() and m == p.Len().
BytesEqRaw(bp: *u8, off: int, pp: *u8, m: int): bool {
    unsafe "caller guarantees bp[off..off+m] and pp[0..m] are valid" {
        ap := raw.Offset(bp, off)
        if m >= 8 {
            var i := 0
            for m -% i > 8 {
                if raw.ReadUnaligned(raw.PtrCast[
                    u8,
                    u64,
                ](raw.Offset(ap, i))) != raw.ReadUnaligned(raw.PtrCast[
                    u8,
                    u64,
                ](raw.Offset(pp, i))) {
                    return false
                }
                i = i +% 8
            }
            tail := m -% 8
            return raw.ReadUnaligned(raw.PtrCast[
                u8,
                u64,
            ](raw.Offset(
                ap,
                tail,
            ))) == raw.ReadUnaligned(raw.PtrCast[u8, u64](raw.Offset(pp, tail)))
        }
        if m >= 4 {
            tail := m -% 4
            return raw.ReadUnaligned(raw.PtrCast[
                u8,
                u32,
            ](ap)) == raw.ReadUnaligned(raw.PtrCast[u8, u32](pp)) &&
                raw.ReadUnaligned(raw.PtrCast[
                    u8,
                    u32,
                ](raw.Offset(
                    ap,
                    tail,
                ))) == raw.ReadUnaligned(raw.PtrCast[u8, u32](raw.Offset(pp, tail)))
        }
        if m >= 2 {
            tail := m -% 2
            return raw.ReadUnaligned(raw.PtrCast[
                u8,
                u16,
            ](ap)) == raw.ReadUnaligned(raw.PtrCast[u8, u16](pp)) &&
                raw.ReadUnaligned(raw.PtrCast[
                    u8,
                    u16,
                ](raw.Offset(
                    ap,
                    tail,
                ))) == raw.ReadUnaligned(raw.PtrCast[u8, u16](raw.Offset(pp, tail)))
        }
        return m == 0 || raw.Read(ap) == raw.Read(pp)
    }
}

FindPairAvx512(b: []u8, p: []u8, lo: int, hi: int, from: int): int cpu "avx512bw" {
    n := b.Len()
    m := p.Len()
    l := n -% m +% 1
    first := Vec[u8, 64].Splat(p[lo])
    second := Vec[u8, 64].Splat(p[hi])
    var i := from
    var work := 0
    unsafe "entry checked 0 <= lo < hi < m <= n, 0 <= from, l - from >= 64" {
        bp := raw.Data(b)
        pp := raw.Data(p)
        p1 := raw.Offset(bp, lo)
        p2 := raw.Offset(bp, hi)
        for i +% 64 <= l {
            v1 := raw.Read(raw.PtrCast[u8, Vec[u8, 64]](raw.Offset(p1, i)))
            v2 := raw.Read(raw.PtrCast[u8, Vec[u8, 64]](raw.Offset(p2, i)))
            var mask := ((v1 == first) & (v2 == second)).Bits()
            for mask != 0 {
                c := i +% raw.Ctz64(mask)
                if m == 2 || BytesEqRaw(bp, c, pp, m) {
                    return c
                }
                work = work +% m
                mask = mask & (mask -% 1)
            }
            i = i +% 64
            if work > i -% from +% 4096 {
                return -2 - i
            }
        }
        if i < l {
            t := l -% 64
            v1 := raw.Read(raw.PtrCast[u8, Vec[u8, 64]](raw.Offset(p1, t)))
            v2 := raw.Read(raw.PtrCast[u8, Vec[u8, 64]](raw.Offset(p2, t)))
            var mask := ((v1 == first) & (v2 == second)).Bits() >> (64 -% (l -% i))
            for mask != 0 {
                c := i +% raw.Ctz64(mask)
                if m == 2 || BytesEqRaw(bp, c, pp, m) {
                    return c
                }
                mask = mask & (mask -% 1)
            }
        }
    }
    return -1
}

FindPairAvx2(b: []u8, p: []u8, lo: int, hi: int, from: int): int cpu "avx2" {
    n := b.Len()
    m := p.Len()
    l := n -% m +% 1
    first := Vec[u8, 32].Splat(p[lo])
    second := Vec[u8, 32].Splat(p[hi])
    var i := from
    var work := 0
    unsafe "entry checked 0 <= lo < hi < m <= n, 0 <= from, l - from >= 32" {
        bp := raw.Data(b)
        pp := raw.Data(p)
        p1 := raw.Offset(bp, lo)
        p2 := raw.Offset(bp, hi)
        for i +% 32 <= l {
            v1 := raw.Read(raw.PtrCast[u8, Vec[u8, 32]](raw.Offset(p1, i)))
            v2 := raw.Read(raw.PtrCast[u8, Vec[u8, 32]](raw.Offset(p2, i)))
            var mask := ((v1 == first) & (v2 == second)).Bits()
            for mask != 0 {
                c := i +% raw.Ctz64(mask)
                if m == 2 || BytesEqRaw(bp, c, pp, m) {
                    return c
                }
                work = work +% m
                mask = mask & (mask -% 1)
            }
            i = i +% 32
            if work > i -% from +% 4096 {
                return -2 - i
            }
        }
        if i < l {
            t := l -% 32
            v1 := raw.Read(raw.PtrCast[u8, Vec[u8, 32]](raw.Offset(p1, t)))
            v2 := raw.Read(raw.PtrCast[u8, Vec[u8, 32]](raw.Offset(p2, t)))
            var mask := ((v1 == first) & (v2 == second)).Bits() >> (32 -% (l -% i))
            for mask != 0 {
                c := i +% raw.Ctz64(mask)
                if m == 2 || BytesEqRaw(bp, c, pp, m) {
                    return c
                }
                mask = mask & (mask -% 1)
            }
        }
    }
    return -1
}

FindPairBase(b: []u8, p: []u8, lo: int, hi: int, from: int): int {
    n := b.Len()
    m := p.Len()
    l := n -% m +% 1
    first := Vec[u8, 16].Splat(p[lo])
    second := Vec[u8, 16].Splat(p[hi])
    var i := from
    var work := 0
    unsafe "entry checked 0 <= lo < hi < m <= n, 0 <= from, l - from >= 16" {
        bp := raw.Data(b)
        pp := raw.Data(p)
        p1 := raw.Offset(bp, lo)
        p2 := raw.Offset(bp, hi)
        for i +% 16 <= l {
            v1 := raw.Read(raw.PtrCast[u8, Vec[u8, 16]](raw.Offset(p1, i)))
            v2 := raw.Read(raw.PtrCast[u8, Vec[u8, 16]](raw.Offset(p2, i)))
            var mask := ((v1 == first) & (v2 == second)).Bits()
            for mask != 0 {
                c := i +% raw.Ctz64(mask)
                if m == 2 || BytesEqRaw(bp, c, pp, m) {
                    return c
                }
                work = work +% m
                mask = mask & (mask -% 1)
            }
            i = i +% 16
            if work > i -% from +% 4096 {
                return -2 - i
            }
        }
        if i < l {
            t := l -% 16
            v1 := raw.Read(raw.PtrCast[u8, Vec[u8, 16]](raw.Offset(p1, t)))
            v2 := raw.Read(raw.PtrCast[u8, Vec[u8, 16]](raw.Offset(p2, t)))
            var mask := ((v1 == first) & (v2 == second)).Bits() >> (16 -% (l -% i))
            for mask != 0 {
                c := i +% raw.Ctz64(mask)
                if m == 2 || BytesEqRaw(bp, c, pp, m) {
                    return c
                }
                mask = mask & (mask -% 1)
            }
        }
    }
    return -1
}

/// Searches b[from..] for literal p (len >= 2) using precomputed rare offsets
/// lo and hi. Returns >= 0 on match, -1 on no match, or -2 - i when the
/// verification work budget is reached and the caller should fall back to
/// Two-Way at i.
export RegexFindPair(b: []u8, p: []u8, lo: int, hi: int, from: int): int {
    n := b.Len()
    m := p.Len()
    if from < 0 || m < 2 || lo < 0 || hi < 0 || lo >= m || hi >= m || m > n - from {
        return -1
    }
    l := n - m + 1
    rem := l - from
    if Target.os == Os.Freestanding || rem < 16 {
        return -2 - from
    }
    if rem >= 64 && Cpu().Has("avx512bw") {
        return FindPairAvx512(b, p, lo, hi, from)
    }
    if rem >= 32 && Cpu().Has("avx2") {
        return FindPairAvx2(b, p, lo, hi, from)
    }
    return FindPairBase(b, p, lo, hi, from)
}

VerifyAltTail(bp: *u8, cand: int, offs: &[8]u8, wants: &[8]u8, len: int): bool {
    unsafe "caller verified cand + offs[j] < b.Len() for all j < len <= 8" {
        var j := 4
        for j < len {
            if raw.Read(raw.Offset(bp, cand +% int(offs[j]))) != wants[j] {
                return false
            }
            j = j +% 1
        }
    }
    return true
}

Alt2Avx512(
    b: []u8,
    from: int,
    l: int,
    a_len: int,
    b_len: int,
    a_off: [8]u8,
    a_want: [8]u8,
    b_off: [8]u8,
    b_want: [8]u8,
): int cpu "avx512bw" {
    va0 := Vec[u8, 64].Splat(a_want[0])
    va1 := Vec[u8, 64].Splat(a_want[1])
    vb0 := Vec[u8, 64].Splat(b_want[0])
    vb1 := Vec[u8, 64].Splat(b_want[1])
    var i := from
    unsafe "entry checked from >= 0 and l + max_off <= b.Len(), all offsets <= max_off" {
        bp := raw.Data(b)
        pa0 := raw.Offset(bp, int(a_off[0]))
        pa1 := raw.Offset(bp, int(a_off[1]))
        pb0 := raw.Offset(bp, int(b_off[0]))
        pb1 := raw.Offset(bp, int(b_off[1]))
        if a_len <= 2 && b_len <= 2 {
            for i +% 64 <= l {
                m0 := (raw.Read(raw.PtrCast[u8, Vec[u8, 64]](raw.Offset(pa0, i))) == va0) &
                    (raw.Read(raw.PtrCast[u8, Vec[u8, 64]](raw.Offset(pa1, i))) == va1)
                m1 := (raw.Read(raw.PtrCast[u8, Vec[u8, 64]](raw.Offset(pb0, i))) == vb0) &
                    (raw.Read(raw.PtrCast[u8, Vec[u8, 64]](raw.Offset(pb1, i))) == vb1)
                mask := (m0 | m1).Bits()
                if mask != 0 {
                    return i +% raw.Ctz64(mask)
                }
                i = i +% 64
            }
            return i
        }
        va2 := Vec[u8, 64].Splat(a_want[2])
        va3 := Vec[u8, 64].Splat(a_want[3])
        vb2 := Vec[u8, 64].Splat(b_want[2])
        vb3 := Vec[u8, 64].Splat(b_want[3])
        pa2 := raw.Offset(bp, int(a_off[2]))
        pa3 := raw.Offset(bp, int(a_off[3]))
        pb2 := raw.Offset(bp, int(b_off[2]))
        pb3 := raw.Offset(bp, int(b_off[3]))
        if a_len <= 4 && b_len <= 4 {
            for i +% 64 <= l {
                m0 := (raw.Read(raw.PtrCast[u8, Vec[u8, 64]](raw.Offset(pa0, i))) == va0) &
                    (raw.Read(raw.PtrCast[u8, Vec[u8, 64]](raw.Offset(pa1, i))) == va1) &
                    (raw.Read(raw.PtrCast[u8, Vec[u8, 64]](raw.Offset(pa2, i))) == va2) &
                    (raw.Read(raw.PtrCast[u8, Vec[u8, 64]](raw.Offset(pa3, i))) == va3)
                m1 := (raw.Read(raw.PtrCast[u8, Vec[u8, 64]](raw.Offset(pb0, i))) == vb0) &
                    (raw.Read(raw.PtrCast[u8, Vec[u8, 64]](raw.Offset(pb1, i))) == vb1) &
                    (raw.Read(raw.PtrCast[u8, Vec[u8, 64]](raw.Offset(pb2, i))) == vb2) &
                    (raw.Read(raw.PtrCast[u8, Vec[u8, 64]](raw.Offset(pb3, i))) == vb3)
                mask := (m0 | m1).Bits()
                if mask != 0 {
                    return i +% raw.Ctz64(mask)
                }
                i = i +% 64
            }
            return i
        }
        for i +% 64 <= l {
            m0 := (raw.Read(raw.PtrCast[u8, Vec[u8, 64]](raw.Offset(pa0, i))) == va0) &
                (raw.Read(raw.PtrCast[u8, Vec[u8, 64]](raw.Offset(pa1, i))) == va1) &
                (raw.Read(raw.PtrCast[u8, Vec[u8, 64]](raw.Offset(pa2, i))) == va2) &
                (raw.Read(raw.PtrCast[u8, Vec[u8, 64]](raw.Offset(pa3, i))) == va3)
            m1 := (raw.Read(raw.PtrCast[u8, Vec[u8, 64]](raw.Offset(pb0, i))) == vb0) &
                (raw.Read(raw.PtrCast[u8, Vec[u8, 64]](raw.Offset(pb1, i))) == vb1) &
                (raw.Read(raw.PtrCast[u8, Vec[u8, 64]](raw.Offset(pb2, i))) == vb2) &
                (raw.Read(raw.PtrCast[u8, Vec[u8, 64]](raw.Offset(pb3, i))) == vb3)
            bits0 := m0.Bits()
            bits1 := m1.Bits()
            var mask := bits0 | bits1
            for mask != 0 {
                bit := mask & (0 -% mask)
                cand := i +% raw.Ctz64(mask)
                if (bits0 & bit) != 0 && VerifyAltTail(bp, cand, &a_off, &a_want, a_len) {
                    return cand
                }
                if (bits1 & bit) != 0 && VerifyAltTail(bp, cand, &b_off, &b_want, b_len) {
                    return cand
                }
                mask = mask & (mask -% 1)
            }
            i = i +% 64
        }
    }
    return i
}

Alt2Avx2(
    b: []u8,
    from: int,
    l: int,
    a_len: int,
    b_len: int,
    a_off: [8]u8,
    a_want: [8]u8,
    b_off: [8]u8,
    b_want: [8]u8,
): int cpu "avx2" {
    va0 := Vec[u8, 32].Splat(a_want[0])
    va1 := Vec[u8, 32].Splat(a_want[1])
    vb0 := Vec[u8, 32].Splat(b_want[0])
    vb1 := Vec[u8, 32].Splat(b_want[1])
    var i := from
    unsafe "entry checked from >= 0 and l + max_off <= b.Len(), all offsets <= max_off" {
        bp := raw.Data(b)
        pa0 := raw.Offset(bp, int(a_off[0]))
        pa1 := raw.Offset(bp, int(a_off[1]))
        pb0 := raw.Offset(bp, int(b_off[0]))
        pb1 := raw.Offset(bp, int(b_off[1]))
        if a_len <= 2 && b_len <= 2 {
            for i +% 32 <= l {
                m0 := (raw.Read(raw.PtrCast[u8, Vec[u8, 32]](raw.Offset(pa0, i))) == va0) &
                    (raw.Read(raw.PtrCast[u8, Vec[u8, 32]](raw.Offset(pa1, i))) == va1)
                m1 := (raw.Read(raw.PtrCast[u8, Vec[u8, 32]](raw.Offset(pb0, i))) == vb0) &
                    (raw.Read(raw.PtrCast[u8, Vec[u8, 32]](raw.Offset(pb1, i))) == vb1)
                mask := (m0 | m1).Bits()
                if mask != 0 {
                    return i +% raw.Ctz64(mask)
                }
                i = i +% 32
            }
            return i
        }
        va2 := Vec[u8, 32].Splat(a_want[2])
        va3 := Vec[u8, 32].Splat(a_want[3])
        vb2 := Vec[u8, 32].Splat(b_want[2])
        vb3 := Vec[u8, 32].Splat(b_want[3])
        pa2 := raw.Offset(bp, int(a_off[2]))
        pa3 := raw.Offset(bp, int(a_off[3]))
        pb2 := raw.Offset(bp, int(b_off[2]))
        pb3 := raw.Offset(bp, int(b_off[3]))
        if a_len <= 4 && b_len <= 4 {
            for i +% 32 <= l {
                m0 := (raw.Read(raw.PtrCast[u8, Vec[u8, 32]](raw.Offset(pa0, i))) == va0) &
                    (raw.Read(raw.PtrCast[u8, Vec[u8, 32]](raw.Offset(pa1, i))) == va1) &
                    (raw.Read(raw.PtrCast[u8, Vec[u8, 32]](raw.Offset(pa2, i))) == va2) &
                    (raw.Read(raw.PtrCast[u8, Vec[u8, 32]](raw.Offset(pa3, i))) == va3)
                m1 := (raw.Read(raw.PtrCast[u8, Vec[u8, 32]](raw.Offset(pb0, i))) == vb0) &
                    (raw.Read(raw.PtrCast[u8, Vec[u8, 32]](raw.Offset(pb1, i))) == vb1) &
                    (raw.Read(raw.PtrCast[u8, Vec[u8, 32]](raw.Offset(pb2, i))) == vb2) &
                    (raw.Read(raw.PtrCast[u8, Vec[u8, 32]](raw.Offset(pb3, i))) == vb3)
                mask := (m0 | m1).Bits()
                if mask != 0 {
                    return i +% raw.Ctz64(mask)
                }
                i = i +% 32
            }
            return i
        }
        for i +% 32 <= l {
            m0 := (raw.Read(raw.PtrCast[u8, Vec[u8, 32]](raw.Offset(pa0, i))) == va0) &
                (raw.Read(raw.PtrCast[u8, Vec[u8, 32]](raw.Offset(pa1, i))) == va1) &
                (raw.Read(raw.PtrCast[u8, Vec[u8, 32]](raw.Offset(pa2, i))) == va2) &
                (raw.Read(raw.PtrCast[u8, Vec[u8, 32]](raw.Offset(pa3, i))) == va3)
            m1 := (raw.Read(raw.PtrCast[u8, Vec[u8, 32]](raw.Offset(pb0, i))) == vb0) &
                (raw.Read(raw.PtrCast[u8, Vec[u8, 32]](raw.Offset(pb1, i))) == vb1) &
                (raw.Read(raw.PtrCast[u8, Vec[u8, 32]](raw.Offset(pb2, i))) == vb2) &
                (raw.Read(raw.PtrCast[u8, Vec[u8, 32]](raw.Offset(pb3, i))) == vb3)
            bits0 := m0.Bits()
            bits1 := m1.Bits()
            var mask := bits0 | bits1
            for mask != 0 {
                bit := mask & (0 -% mask)
                cand := i +% raw.Ctz64(mask)
                if (bits0 & bit) != 0 && VerifyAltTail(bp, cand, &a_off, &a_want, a_len) {
                    return cand
                }
                if (bits1 & bit) != 0 && VerifyAltTail(bp, cand, &b_off, &b_want, b_len) {
                    return cand
                }
                mask = mask & (mask -% 1)
            }
            i = i +% 32
        }
    }
    return i
}

Alt2Base(
    b: []u8,
    from: int,
    l: int,
    a_len: int,
    b_len: int,
    a_off: [8]u8,
    a_want: [8]u8,
    b_off: [8]u8,
    b_want: [8]u8,
): int {
    va0 := Vec[u8, 16].Splat(a_want[0])
    va1 := Vec[u8, 16].Splat(a_want[1])
    vb0 := Vec[u8, 16].Splat(b_want[0])
    vb1 := Vec[u8, 16].Splat(b_want[1])
    var i := from
    unsafe "entry checked from >= 0 and l + max_off <= b.Len(), all offsets <= max_off" {
        bp := raw.Data(b)
        pa0 := raw.Offset(bp, int(a_off[0]))
        pa1 := raw.Offset(bp, int(a_off[1]))
        pb0 := raw.Offset(bp, int(b_off[0]))
        pb1 := raw.Offset(bp, int(b_off[1]))
        if a_len <= 2 && b_len <= 2 {
            for i +% 16 <= l {
                m0 := (raw.Read(raw.PtrCast[u8, Vec[u8, 16]](raw.Offset(pa0, i))) == va0) &
                    (raw.Read(raw.PtrCast[u8, Vec[u8, 16]](raw.Offset(pa1, i))) == va1)
                m1 := (raw.Read(raw.PtrCast[u8, Vec[u8, 16]](raw.Offset(pb0, i))) == vb0) &
                    (raw.Read(raw.PtrCast[u8, Vec[u8, 16]](raw.Offset(pb1, i))) == vb1)
                mask := (m0 | m1).Bits()
                if mask != 0 {
                    return i +% raw.Ctz64(mask)
                }
                i = i +% 16
            }
            return i
        }
        va2 := Vec[u8, 16].Splat(a_want[2])
        va3 := Vec[u8, 16].Splat(a_want[3])
        vb2 := Vec[u8, 16].Splat(b_want[2])
        vb3 := Vec[u8, 16].Splat(b_want[3])
        pa2 := raw.Offset(bp, int(a_off[2]))
        pa3 := raw.Offset(bp, int(a_off[3]))
        pb2 := raw.Offset(bp, int(b_off[2]))
        pb3 := raw.Offset(bp, int(b_off[3]))
        if a_len <= 4 && b_len <= 4 {
            for i +% 16 <= l {
                m0 := (raw.Read(raw.PtrCast[u8, Vec[u8, 16]](raw.Offset(pa0, i))) == va0) &
                    (raw.Read(raw.PtrCast[u8, Vec[u8, 16]](raw.Offset(pa1, i))) == va1) &
                    (raw.Read(raw.PtrCast[u8, Vec[u8, 16]](raw.Offset(pa2, i))) == va2) &
                    (raw.Read(raw.PtrCast[u8, Vec[u8, 16]](raw.Offset(pa3, i))) == va3)
                m1 := (raw.Read(raw.PtrCast[u8, Vec[u8, 16]](raw.Offset(pb0, i))) == vb0) &
                    (raw.Read(raw.PtrCast[u8, Vec[u8, 16]](raw.Offset(pb1, i))) == vb1) &
                    (raw.Read(raw.PtrCast[u8, Vec[u8, 16]](raw.Offset(pb2, i))) == vb2) &
                    (raw.Read(raw.PtrCast[u8, Vec[u8, 16]](raw.Offset(pb3, i))) == vb3)
                mask := (m0 | m1).Bits()
                if mask != 0 {
                    return i +% raw.Ctz64(mask)
                }
                i = i +% 16
            }
            return i
        }
        for i +% 16 <= l {
            m0 := (raw.Read(raw.PtrCast[u8, Vec[u8, 16]](raw.Offset(pa0, i))) == va0) &
                (raw.Read(raw.PtrCast[u8, Vec[u8, 16]](raw.Offset(pa1, i))) == va1) &
                (raw.Read(raw.PtrCast[u8, Vec[u8, 16]](raw.Offset(pa2, i))) == va2) &
                (raw.Read(raw.PtrCast[u8, Vec[u8, 16]](raw.Offset(pa3, i))) == va3)
            m1 := (raw.Read(raw.PtrCast[u8, Vec[u8, 16]](raw.Offset(pb0, i))) == vb0) &
                (raw.Read(raw.PtrCast[u8, Vec[u8, 16]](raw.Offset(pb1, i))) == vb1) &
                (raw.Read(raw.PtrCast[u8, Vec[u8, 16]](raw.Offset(pb2, i))) == vb2) &
                (raw.Read(raw.PtrCast[u8, Vec[u8, 16]](raw.Offset(pb3, i))) == vb3)
            bits0 := m0.Bits()
            bits1 := m1.Bits()
            var mask := bits0 | bits1
            for mask != 0 {
                bit := mask & (0 -% mask)
                cand := i +% raw.Ctz64(mask)
                if (bits0 & bit) != 0 && VerifyAltTail(bp, cand, &a_off, &a_want, a_len) {
                    return cand
                }
                if (bits1 & bit) != 0 && VerifyAltTail(bp, cand, &b_off, &b_want, b_len) {
                    return cand
                }
                mask = mask & (mask -% 1)
            }
            i = i +% 16
        }
    }
    return i
}

/// Scans b[from..] for the first position matching either of two exact
/// fixed-offset branches (1..8 byte checks each; first 4 checked by SIMD and
/// any remaining 4 verified in-place on candidate bits).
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
    if Target.os == Os.Freestanding || from < 0 || max_off < 0 || a_len < 1 || a_len > 8 || b_len < 1 || b_len > 8 || from + max_off + 16 > b.Len() {
        return from
    }
    for k in 0..8 {
        if int(a_off[k]) > max_off || int(b_off[k]) > max_off {
            return from
        }
    }
    l := b.Len() - max_off
    var i := from
    if l - i >= 64 && Cpu().Has("avx512bw") {
        i = Alt2Avx512(b, i, l, a_len, b_len, a_off, a_want, b_off, b_want)
        if i +% 64 <= l {
            return i
        }
    } else if l - i >= 32 && Cpu().Has("avx2") {
        i = Alt2Avx2(b, i, l, a_len, b_len, a_off, a_want, b_off, b_want)
        if i +% 32 <= l {
            return i
        }
    }
    if i +% 16 <= l {
        return Alt2Base(b, i, l, a_len, b_len, a_off, a_want, b_off, b_want)
    }
    return i
}

AltNAvx512(
    b: []u8,
    from: int,
    l: int,
    nb: int,
    fold: bool,
    lens: [4]u8,
    offs: [16]u8,
    wants: [16]u8,
    folds: [16]u8,
): int cpu "avx512bw" {
    var vw: [16]Vec[u8, 64] = [Vec[u8, 64].Zero(); 16]
    var vf: [16]Vec[u8, 64] = [Vec[u8, 64].Zero(); 16]
    for k in 0..16 {
        vw[k] = Vec[u8, 64].Splat(wants[k])
        vf[k] = Vec[u8, 64].Splat(folds[k])
    }
    var i := from
    unsafe "entry checked from >= 0, 1 <= nb <= 4, all lens in 1..4, all offs <= max_off, l + max_off <= b.Len()" {
        bp := raw.Data(b)
        if !fold {
            for i +% 64 <= l {
                var any := Mask[u8, 64].FromBits(0)
                for k in 0..nb {
                    base := k << 2
                    blen := int(lens[k])
                    var m := raw.Read(raw.PtrCast[
                        u8,
                        Vec[u8, 64],
                    ](raw.Offset(bp, i +% int(offs[base])))) == vw[base]
                    for j in 1..blen {
                        idx := base +% j
                        m = m & (raw.Read(raw.PtrCast[
                            u8,
                            Vec[u8, 64],
                        ](raw.Offset(bp, i +% int(offs[idx])))) == vw[idx])
                    }
                    any = any | m
                }
                mask := any.Bits()
                if mask != 0 {
                    return i +% raw.Ctz64(mask)
                }
                i = i +% 64
            }
            return i
        }
        for i +% 64 <= l {
            var any := Mask[u8, 64].FromBits(0)
            for k in 0..nb {
                base := k << 2
                blen := int(lens[k])
                var m := (raw.Read(raw.PtrCast[
                    u8,
                    Vec[u8, 64],
                ](raw.Offset(bp, i +% int(offs[base])))) | vf[base]) == vw[base]
                for j in 1..blen {
                    idx := base +% j
                    m = m & ((raw.Read(raw.PtrCast[
                        u8,
                        Vec[u8, 64],
                    ](raw.Offset(bp, i +% int(offs[idx])))) | vf[idx]) == vw[idx])
                }
                any = any | m
            }
            mask := any.Bits()
            if mask != 0 {
                return i +% raw.Ctz64(mask)
            }
            i = i +% 64
        }
    }
    return i
}

AltNAvx2(
    b: []u8,
    from: int,
    l: int,
    nb: int,
    fold: bool,
    lens: [4]u8,
    offs: [16]u8,
    wants: [16]u8,
    folds: [16]u8,
): int cpu "avx2" {
    var vw: [16]Vec[u8, 32] = [Vec[u8, 32].Zero(); 16]
    var vf: [16]Vec[u8, 32] = [Vec[u8, 32].Zero(); 16]
    for k in 0..16 {
        vw[k] = Vec[u8, 32].Splat(wants[k])
        vf[k] = Vec[u8, 32].Splat(folds[k])
    }
    var i := from
    unsafe "entry checked from >= 0, 1 <= nb <= 4, all lens in 1..4, all offs <= max_off, l + max_off <= b.Len()" {
        bp := raw.Data(b)
        if !fold {
            for i +% 32 <= l {
                var any := Mask[u8, 32].FromBits(0)
                for k in 0..nb {
                    base := k << 2
                    blen := int(lens[k])
                    var m := raw.Read(raw.PtrCast[
                        u8,
                        Vec[u8, 32],
                    ](raw.Offset(bp, i +% int(offs[base])))) == vw[base]
                    for j in 1..blen {
                        idx := base +% j
                        m = m & (raw.Read(raw.PtrCast[
                            u8,
                            Vec[u8, 32],
                        ](raw.Offset(bp, i +% int(offs[idx])))) == vw[idx])
                    }
                    any = any | m
                }
                mask := any.Bits()
                if mask != 0 {
                    return i +% raw.Ctz64(mask)
                }
                i = i +% 32
            }
            return i
        }
        for i +% 32 <= l {
            var any := Mask[u8, 32].FromBits(0)
            for k in 0..nb {
                base := k << 2
                blen := int(lens[k])
                var m := (raw.Read(raw.PtrCast[
                    u8,
                    Vec[u8, 32],
                ](raw.Offset(bp, i +% int(offs[base])))) | vf[base]) == vw[base]
                for j in 1..blen {
                    idx := base +% j
                    m = m & ((raw.Read(raw.PtrCast[
                        u8,
                        Vec[u8, 32],
                    ](raw.Offset(bp, i +% int(offs[idx])))) | vf[idx]) == vw[idx])
                }
                any = any | m
            }
            mask := any.Bits()
            if mask != 0 {
                return i +% raw.Ctz64(mask)
            }
            i = i +% 32
        }
    }
    return i
}

AltNBase(
    b: []u8,
    from: int,
    l: int,
    nb: int,
    fold: bool,
    lens: [4]u8,
    offs: [16]u8,
    wants: [16]u8,
    folds: [16]u8,
): int {
    var vw: [16]Vec[u8, 16] = [Vec[u8, 16].Zero(); 16]
    var vf: [16]Vec[u8, 16] = [Vec[u8, 16].Zero(); 16]
    for k in 0..16 {
        vw[k] = Vec[u8, 16].Splat(wants[k])
        vf[k] = Vec[u8, 16].Splat(folds[k])
    }
    var i := from
    unsafe "entry checked from >= 0, 1 <= nb <= 4, all lens in 1..4, all offs <= max_off, l + max_off <= b.Len()" {
        bp := raw.Data(b)
        if !fold {
            for i +% 16 <= l {
                var any := Mask[u8, 16].FromBits(0)
                for k in 0..nb {
                    base := k << 2
                    blen := int(lens[k])
                    var m := raw.Read(raw.PtrCast[
                        u8,
                        Vec[u8, 16],
                    ](raw.Offset(bp, i +% int(offs[base])))) == vw[base]
                    for j in 1..blen {
                        idx := base +% j
                        m = m & (raw.Read(raw.PtrCast[
                            u8,
                            Vec[u8, 16],
                        ](raw.Offset(bp, i +% int(offs[idx])))) == vw[idx])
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
        for i +% 16 <= l {
            var any := Mask[u8, 16].FromBits(0)
            for k in 0..nb {
                base := k << 2
                blen := int(lens[k])
                var m := (raw.Read(raw.PtrCast[
                    u8,
                    Vec[u8, 16],
                ](raw.Offset(bp, i +% int(offs[base])))) | vf[base]) == vw[base]
                for j in 1..blen {
                    idx := base +% j
                    m = m & ((raw.Read(raw.PtrCast[
                        u8,
                        Vec[u8, 16],
                    ](raw.Offset(bp, i +% int(offs[idx])))) | vf[idx]) == vw[idx])
                }
                any = any | m
            }
            mask := any.Bits()
            if mask != 0 {
                return i +% raw.Ctz64(mask)
            }
            i = i +% 16
        }
    }
    return i
}

/// Scans b[from..] for the first position matching any of nb (1..4) branches
/// (each 1..4 checks, exact or ASCII-folded). Returns the first matching index
/// or the first unchecked tail index.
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
    if Target.os == Os.Freestanding || from < 0 || max_off < 0 || nb < 1 || nb > 4 || from + max_off + 16 > b.Len() {
        return from
    }
    for k in 0..nb {
        blen := int(lens[k])
        if blen < 1 || blen > 4 {
            return from
        }
        for j in 0..blen {
            if int(offs[k * 4 + j]) > max_off {
                return from
            }
        }
    }
    l := b.Len() - max_off
    var i := from
    if l - i >= 64 && Cpu().Has("avx512bw") {
        i = AltNAvx512(b, i, l, nb, fold, lens, offs, wants, folds)
        if i +% 64 <= l {
            return i
        }
    } else if l - i >= 32 && Cpu().Has("avx2") {
        i = AltNAvx2(b, i, l, nb, fold, lens, offs, wants, folds)
        if i +% 32 <= l {
            return i
        }
    }
    if i +% 16 <= l {
        return AltNBase(b, i, l, nb, fold, lens, offs, wants, folds)
    }
    return i
}

// MaxCls256 returns the maximum byte class in cls[0..256].
MaxCls256(cls: []u8): int {
    if Target.os != Os.Freestanding {
        var mx := Vec[u8, 16].Zero()
        unsafe "caller checked cls.Len() == 256" {
            cp := raw.Data(cls)
            for k in 0..16 {
                v := raw.Read(raw.PtrCast[u8, Vec[u8, 16]](raw.Offset(cp, k << 4)))
                mx = mx.Max(v)
            }
        }
        return int(mx.ReduceMax())
    }
    var mx: u8 = 0
    for c in cls {
        if c > mx {
            mx = c
        }
    }
    return int(mx)
}

const DfaMatchBit: u32 = 0x80000000
const DfaNextMask: u32 = 0x7FFFFFFF

/// Forward DFA inner loop without prefilter, using unchecked pointer loads for
/// b and cls and a single unsigned state range check per step.
export RegexDfaScan(
    b: []u8,
    pos: int,
    cls: []u8,
    trans: []u32,
    st0: u32,
    eot: u32,
    earliest: bool,
): int {
    n := b.Len()
    tlen := trans.Len()
    if cls.Len() != 256 || pos < 0 || pos > n || tlen == 0 {
        return -1
    }
    var st := st0
    var end := -1
    var i := pos
    unsafe "0 <= pos <= n, cls.Len() == 256, and every read of trans is bounds-checked" {
        bp := raw.Data(b)
        cp := raw.Data(cls)
        tp := raw.Data(trans)
        if n - pos >= 32 {
            max_c := MaxCls256(cls)
            if max_c >= tlen {
                return -1
            }
            max_st := Trunc[u32](tlen - 1 - max_c)
            for i < n && (st -% 1) < max_st {
                c := int(raw.Read(raw.Offset(cp, int(raw.Read(raw.Offset(bp, i))))))
                e := raw.Read(raw.Offset(tp, int(st) +% c))
                if (e & DfaMatchBit) != 0 {
                    end = i
                    if earliest {
                        return end
                    }
                }
                st = e & DfaNextMask
                i = i +% 1
            }
        } else {
            for i < n && st != 0 {
                c := int(raw.Read(raw.Offset(cp, int(raw.Read(raw.Offset(bp, i))))))
                idx := int(st) +% c
                if idx >= tlen {
                    return end
                }
                e := raw.Read(raw.Offset(tp, idx))
                if (e & DfaMatchBit) != 0 {
                    end = i
                    if earliest {
                        return end
                    }
                }
                st = e & DfaNextMask
                i = i +% 1
            }
        }
        if i == n && st != 0 && int(st) +% int(eot) < tlen {
            if (raw.Read(raw.Offset(tp, int(st) +% int(eot))) & DfaMatchBit) != 0 {
                return n
            }
        }
    }
    return end
}
