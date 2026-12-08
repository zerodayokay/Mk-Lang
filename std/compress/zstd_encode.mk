// Why: HTTP responses and archives need pure-Mk RFC 8878 Zstandard compression
// beside ZstdDecoder, with zero unsafe code and bounded arena memory.
//
// What: ZstdCompress and ZstdCompressLevel (RFC 8878 one-shot compression),
// plus the shared block, LZ77, Huffman, and FSE encoder primitives used by
// ZstdEncoder (zstd_stream.mk).
//
// How: writes RFC 8878 frames with an XXH64 content checksum. Each block of up
// to 128 KiB picks RLE_Block for single-byte runs, Compressed_Block (LZ77 hash
// chains with repeat offsets, direct-weight Huffman or RLE/raw literals, and
// predefined/RLE FSE sequences), or Raw_Block when incompressible, so output
// never expands past Raw_Block framing. Predefined FSE encoding tables are
// built at compile time.

import std.raw

const ZEncMagic: u32 = 0xFD2FB528
const ZEncWin: int = 131072
const ZEncWinDesc: u8 = 0x38 // 1 << (10 + 7) = 128 KiB
const ZEncHistCap: int = 262144
const ZEncOutCap: int = 131136
const ZEncHashBits: int = 15
const ZEncHashSize: int = 32768
const ZEncHashMask: int = 32767
const ZEncChainMask: int = 131071
const ZEncMaxSeqs: int = 43700
const ZEncHashMul: u32 = 2654435761
const ZEncMinMatch: int = 4
const ZEncMaxHuffBits: int = 11
const ZEncMaxDirectWeightSym: int = 128
const ZEncHuffMinLits: int = 48
const ZEncFourStreamMinLits: int = 1024
const ZEncSeqBufCap: int = 131072

// Frame Header Descriptor flags (RFC 8878 section 3.1.1.1.1).
const ZFhdSingleSeg: u8 = 0x20
const ZFhdChecksum: u8 = 0x04
const ZFhdFcs2: u8 = 0x40
const ZFhdFcs4: u8 = 0x80
const ZFhdFcs8: u8 = 0xC0

// Block types (RFC 8878 section 3.1.1.2).
const ZBlkRaw: int = 0
const ZBlkRle: int = 1
const ZBlkComp: int = 2

// Sequence table compression modes (RFC 8878 section 3.1.1.3.2.1).
const ZModePredef: int = 0
const ZModeRle: int = 1

// ZEncSym describes one symbol in a compiled FSE encoding table.
struct ZEncSym {
    nb_hi: u8
    split: u8
    start: u8
    count: u8
}

// ZEncTable64 holds a compile-time FSE encoding table of log 6 (64 states).
struct ZEncTable64 {
    syms: [53]ZEncSym
    states: [64]u8
    lg: int
}

// ZEncTable32 holds a compile-time FSE encoding table of log 5 (32 states).
struct ZEncTable32 {
    syms: [29]ZEncSym
    states: [32]u8
    lg: int
}

// ZBuildEnc64 compiles a predefined log-6 FSE distribution into an encoding table.
ZBuildEnc64(kind: int): ZEncTable64 {
    var norm: [256]int = [0; 256]
    n := if kind == ZKLl { 36 } else { 53 }
    for i in 0..n {
        norm[i] = if kind == ZKLl { ZLlNorm[i] } else { ZMlNorm[i] }
    }
    var dec: [64]u32 = [0; 64]
    _ = ZBuild(&norm, n, 6, mut dec)
    var syms: [53]ZEncSym = [ZEncSym(nb_hi: 0, split: 0, start: 0, count: 0); 53]
    var states: [64]u8 = [0; 64]
    var pos := 0
    for s in 0..n {
        c := if norm[s] == -1 { 1 } else { norm[s] }
        if c == 0 {
            continue
        }
        k := 63 - raw.Clz64(Trunc[u64](c))
        nb_hi := 6 - k
        split := (c << nb_hi) - 64
        syms[s] = ZEncSym(nb_hi: Trunc[u8](nb_hi), split: Trunc[u8](split), start: Trunc[u8](pos), count: Trunc[u8](c))
        for u in 0..64 {
            if Trunc[int](dec[u] & 0xFF) == s {
                states[pos] = Trunc[u8](u)
                pos += 1
            }
        }
    }
    return ZEncTable64(syms: syms, states: states, lg: 6)
}

// ZBuildEnc32 compiles the predefined log-5 offset FSE distribution.
ZBuildEnc32(): ZEncTable32 {
    var norm: [256]int = [0; 256]
    for i in 0..29 {
        norm[i] = ZOfNorm[i]
    }
    var dec: [32]u32 = [0; 32]
    _ = ZBuild(&norm, 29, 5, mut dec)
    var syms: [29]ZEncSym = [ZEncSym(nb_hi: 0, split: 0, start: 0, count: 0); 29]
    var states: [32]u8 = [0; 32]
    var pos := 0
    for s in 0..29 {
        c := if norm[s] == -1 { 1 } else { norm[s] }
        if c == 0 {
            continue
        }
        k := 63 - raw.Clz64(Trunc[u64](c))
        nb_hi := 5 - k
        split := (c << nb_hi) - 32
        syms[s] = ZEncSym(nb_hi: Trunc[u8](nb_hi), split: Trunc[u8](split), start: Trunc[u8](pos), count: Trunc[u8](c))
        for u in 0..32 {
            if Trunc[int](dec[u] & 0xFF) == s {
                states[pos] = Trunc[u8](u)
                pos += 1
            }
        }
    }
    return ZEncTable32(syms: syms, states: states, lg: 5)
}

const ZLlEnc: ZEncTable64 = ZBuildEnc64(ZKLl)
const ZMlEnc: ZEncTable64 = ZBuildEnc64(ZKMl)
const ZOfEnc: ZEncTable32 = ZBuildEnc32()

// ZBitW writes an LSB-first bitstream terminated by a sentinel 1-bit for
// RFC 8878's backward bitstreams.
struct ZBitW {
    acc: u64
    cnt: u64
    pos: int
    full: bool
}

ZBitWNew(): ZBitW {
    return ZBitW(acc: 0, cnt: 0, pos: 0, full: false)
}

ZBitWAdd(bw: mut ZBitW, out: mut []u8, val: u64, nbits: u64) {
    if nbits == 0 || bw.full {
        return
    }
    mask := if nbits >= 64 { 0xFFFFFFFFFFFFFFFF } else { (u64(1) << nbits) - 1 }
    bw.acc = bw.acc | ((val & mask) << bw.cnt)
    bw.cnt += nbits
    for bw.cnt >= 8 {
        if bw.pos >= out.Len() {
            bw.full = true
            return
        }
        out[bw.pos] = Trunc[u8](bw.acc)
        bw.pos += 1
        bw.acc = bw.acc >> 8
        bw.cnt -= 8
    }
}

ZBitWFinish(bw: mut ZBitW, out: mut []u8): int {
    ZBitWAdd(bw, out, 1, 1)
    if bw.full {
        return -1
    }
    if bw.cnt > 0 {
        if bw.pos >= out.Len() {
            bw.full = true
            return -1
        }
        out[bw.pos] = Trunc[u8](bw.acc)
        bw.pos += 1
        bw.acc = 0
        bw.cnt = 0
    }
    return bw.pos
}

// ZSeq is one LZ77 sequence before FSE coding.
struct ZSeq {
    ll: u32
    ofv: u32
    ml: u32
}

// ZRep holds Zstandard's three frame-persistent repeat offsets.
struct ZRep {
    r1: int
    r2: int
    r3: int
}

ZRepInit(): ZRep {
    return ZRep(r1: 1, r2: 4, r3: 8)
}

ZstdBound(n: int): int {
    return n + (n >> 15) + 64
}

// ZHash4 hashes four bytes at src[p..p + 4] into [0, ZEncHashSize).
ZHash4(src: []u8, p: int): int {
    return Trunc[int]((Le32(src, p) *% ZEncHashMul) >> Trunc[u32](32 - ZEncHashBits))
}

// ZMatchLen counts matching bytes starting at a and b up to limit.
ZMatchLen(src: []u8, a: int, b: int, limit: int): int {
    var l := 0
    for b + l + 8 <= limit {
        diff := Le64(src, a + l) ^ Le64(src, b + l)
        if diff != 0 {
            return l + raw.Ctz64(diff) / 8
        }
        l += 8
    }
    for b + l < limit && src[a + l] == src[b + l] {
        l += 1
    }
    return l
}

// ZAllSame reports whether every byte in b equals b[0].
ZAllSame(b: []u8): bool {
    if b.Len() == 0 {
        return false
    }
    first := b[0]
    for i in 1..b.Len() {
        if b[i] != first {
            return false
        }
    }
    return true
}

// ZEncodeOff computes RFC 8878 Offset_Value for match distance off and updates rep.
ZEncodeOff(rep: mut ZRep, ll: int, off: int): u32 {
    if ll > 0 {
        if off == rep.r1 {
            return 1
        }
        if off == rep.r2 {
            rep.r2 = rep.r1
            rep.r1 = off
            return 2
        }
        if off == rep.r3 {
            rep.r3 = rep.r2
            rep.r2 = rep.r1
            rep.r1 = off
            return 3
        }
    } else {
        if off == rep.r2 {
            rep.r2 = rep.r1
            rep.r1 = off
            return 1
        }
        if off == rep.r3 {
            rep.r3 = rep.r2
            rep.r2 = rep.r1
            rep.r1 = off
            return 2
        }
        if rep.r1 > 1 && off == rep.r1 - 1 {
            rep.r3 = rep.r2
            rep.r2 = rep.r1
            rep.r1 = off
            return 3
        }
    }
    rep.r3 = rep.r2
    rep.r2 = rep.r1
    rep.r1 = off
    return Trunc[u32](off + 3)
}

// ZBestMatch searches repeat offsets and the 4-byte hash chain at pos.
ZBestMatch(src: []u8, pos: int, min_pos: int, end: int, rep: &ZRep, lit_len: int, head: []u32, chain: []u32, max_probes: int): (ml: int, off: int) {
    var best_ml := 0
    var best_off := 0
    // Check repeat offsets first; length 3 is profitable for repeat codes.
    var reps: [3]int = [rep.r1, rep.r2, rep.r3]
    if lit_len == 0 {
        reps[0] = rep.r2
        reps[1] = rep.r3
        reps[2] = if rep.r1 > 1 { rep.r1 - 1 } else { 0 }
    }
    for ri in 0..3 {
        ro := reps[ri]
        if ro > 0 && pos - ro >= min_pos && pos + 3 <= end {
            cand := pos - ro
            if src[cand] == src[pos] && src[cand + 1] == src[pos + 1] && src[cand + 2] == src[pos + 2] {
                ml := ZMatchLen(src, cand, pos, end)
                if ml > best_ml {
                    best_ml = ml
                    best_off = ro
                    if pos + ml == end {
                        return (ml: best_ml, off: best_off)
                    }
                }
            }
        }
    }
    if pos + ZEncMinMatch > end {
        return (ml: best_ml, off: best_off)
    }
    h := ZHash4(src, pos)
    var cand_plus := int(head[h])
    var probes := 0
    for cand_plus > 0 && probes < max_probes {
        cand := cand_plus - 1
        if cand < min_pos || cand >= pos {
            break
        }
        if src[cand] == src[pos] && src[cand + 1] == src[pos + 1] && src[cand + 2] == src[pos + 2] && src[cand + 3] == src[pos + 3] {
            ml := ZMatchLen(src, cand, pos, end)
            if ml > best_ml && (ml >= ZEncMinMatch || best_ml == 0) {
                best_ml = ml
                best_off = pos - cand
                if ml >= 128 || pos + ml == end {
                    break
                }
            }
        }
        next_plus := int(chain[cand & ZEncChainMask])
        if next_plus >= cand_plus {
            break
        }
        cand_plus = next_plus
        probes += 1
    }
    return (ml: best_ml, off: best_off)
}

// ZInsertHash inserts position p into the 4-byte hash chain.
ZInsertHash(src: []u8, p: int, head: mut []u32, chain: mut []u32) {
    h := ZHash4(src, p)
    chain[p & ZEncChainMask] = head[h]
    head[h] = Trunc[u32](p + 1)
}

// ZScanBlock finds LZ77 sequences in src[start..end] using history down to
// hist_floor, writing literals into lit_buf and sequences into seqs.
ZScanBlock(src: []u8, start: int, end: int, hist_floor: int, level: int, rep: mut ZRep, head: mut []u32, chain: mut []u32, lit_buf: mut []u8, seqs: mut []ZSeq): (nlit: int, nseq: int) {
    max_probes := if level <= 1 { 1 } else if level == 2 { 4 } else { 12 }
    lazy := level >= 3
    var p := start
    var anchor := start
    var nlit := 0
    var nseq := 0
    limit := end - ZEncMinMatch
    for p <= limit {
        min_pos := if p - ZEncWin > hist_floor { p - ZEncWin } else { hist_floor }
        ll_now := p - anchor
        m := ZBestMatch(src, p, min_pos, end, &*rep, ll_now, head[..], chain[..], max_probes)
        ZInsertHash(src, p, head, chain)
        if m.ml < 3 || (m.ml == 3 && m.off != rep.r1 && m.off != rep.r2 && m.off != rep.r3 && m.off != rep.r1 - 1) {
            p += 1
            continue
        }
        var best_ml := m.ml
        var best_off := m.off
        if lazy && p + 1 <= limit && best_ml < 64 {
            min_next := if p + 1 - ZEncWin > hist_floor { p + 1 - ZEncWin } else { hist_floor }
            m2 := ZBestMatch(src, p + 1, min_next, end, &*rep, ll_now + 1, head[..], chain[..], max_probes)
            if m2.ml >= best_ml + 2 {
                p += 1
                ZInsertHash(src, p, head, chain)
                best_ml = m2.ml
                best_off = m2.off
            }
        }
        ll := p - anchor
        if ll > 0 {
            (mut lit_buf[nlit..nlit + ll]).CopyFrom(src[anchor..p])
            nlit += ll
        }
        ofv := ZEncodeOff(rep, ll, best_off)
        seqs[nseq] = ZSeq(ll: Trunc[u32](ll), ofv: ofv, ml: Trunc[u32](best_ml))
        nseq += 1
        // Index intermediate positions for stronger chains on levels >= 2.
        step_end := p + best_ml
        if level >= 2 {
            idx_end := if step_end - 1 < limit { step_end - 1 } else { limit }
            var q := p + 1
            for q <= idx_end {
                ZInsertHash(src, q, head, chain)
                q += 1
            }
        }
        p = step_end
        anchor = p
    }
    if anchor < end {
        rem := end - anchor
        (mut lit_buf[nlit..nlit + rem]).CopyFrom(src[anchor..end])
        nlit += rem
    }
    return (nlit: nlit, nseq: nseq)
}

// ZWriteRawRleLitHeader writes a Raw (kind=0) or RLE (kind=1) literals header.
ZWriteRawRleLitHeader(out: mut []u8, pos: int, kind: int, size: int): int {
    if size < 32 {
        out[pos] = Trunc[u8](kind | (size << 3))
        return pos + 1
    }
    if size < 4096 {
        out[pos] = Trunc[u8](kind | (1 << 2) | ((size & 15) << 4))
        out[pos + 1] = Trunc[u8](size >> 4)
        return pos + 2
    }
    out[pos] = Trunc[u8](kind | (3 << 2) | ((size & 15) << 4))
    out[pos + 1] = Trunc[u8]((size >> 4) & 0xFF)
    out[pos + 2] = Trunc[u8](size >> 12)
    return pos + 3
}

// ZEncodeHuffStream encodes lits[0..n] backward into out using canonical codes.
ZEncodeHuffStream(lits: []u8, codes: &[256]u16, clens: &[256]u8, out: mut []u8): int {
    var bw := ZBitWNew()
    var i := lits.Len() - 1
    for i >= 0 {
        s := int(lits[i])
        ZBitWAdd(mut bw, out, u64(codes[s]), u64(clens[s]))
        i -= 1
    }
    return ZBitWFinish(mut bw, out)
}

// ZWriteLiterals encodes lit_buf[0..nlit] into out, choosing the smallest of
// RLE, direct-weight Huffman (1-stream or 4-stream), and Raw literals;
// returns -1 if even the smallest representation does not fit in out.
ZWriteLiterals(lit_buf: []u8, out: mut []u8, scratch: mut []u8): int {
    nlit := lit_buf.Len()
    if nlit == 0 {
        if out.Len() < 1 {
            return -1
        }
        out[0] = 0
        return 1
    }
    if ZAllSame(lit_buf) {
        rle_hdr := if nlit < 32 { 1 } else if nlit < 4096 { 2 } else { 3 }
        if rle_hdr + 1 > out.Len() {
            return -1
        }
        p := ZWriteRawRleLitHeader(out, 0, 1, nlit)
        out[p] = lit_buf[0]
        return p + 1
    }
    raw_hdr := if nlit < 32 { 1 } else if nlit < 4096 { 2 } else { 3 }
    raw_total := raw_hdr + nlit
    if nlit >= ZEncHuffMinLits {
        var freq: [256]int = [0; 256]
        var max_sym := 0
        var distinct := 0
        for i in 0..nlit {
            b := int(lit_buf[i])
            if freq[b] == 0 {
                distinct += 1
                if b > max_sym {
                    max_sym = b
                }
            }
            freq[b] += 1
        }
        if distinct >= 2 && max_sym <= ZEncMaxDirectWeightSym {
            var lens: [256]u8 = [0; 256]
            Lengths(&freq, mut lens, ZEncMaxHuffBits)
            var max_bits := 0
            for s in 0..max_sym + 1 {
                if int(lens[s]) > max_bits {
                    max_bits = int(lens[s])
                }
            }
            var w: [256]u8 = [0; 256]
            var rank: [13]int = [0; 13]
            for s in 0..max_sym + 1 {
                ls := int(lens[s])
                if ls > 0 {
                    ws := max_bits + 1 - ls
                    w[s] = Trunc[u8](ws)
                    rank[ws] += 1
                }
            }
            // Build canonical codes matching ZHuff's table layout.
            var next := 0
            for k in 0..max_bits {
                cur := next
                next += rank[k + 1] << k
                rank[k + 1] = cur
            }
            var codes: [256]u16 = [0; 256]
            var clens: [256]u8 = [0; 256]
            for s in 0..max_sym + 1 {
                ws := int(w[s])
                if ws > 0 {
                    codes[s] = Trunc[u16](rank[ws] >> (ws - 1))
                    clens[s] = Trunc[u8](max_bits + 1 - ws)
                    rank[ws] += 1 << (ws - 1)
                }
            }
            // Serialize direct 4-bit weights for symbols 0..max_sym (last omitted).
            count := max_sym
            nbytes := (count + 1) / 2
            tree_len := 1 + nbytes
            scratch[0] = Trunc[u8](127 + count)
            for j in 0..nbytes {
                hi := w[2 * j]
                lo: u8 = if 2 * j + 1 < count { w[2 * j + 1] } else { 0 }
                scratch[1 + j] = (hi << 4) | lo
            }
            var comp_size := -1
            var four_stream := false
            if nlit < ZEncFourStreamMinLits {
                s0 := ZEncodeHuffStream(lit_buf, &codes, &clens, mut scratch[tree_len..scratch.Len()])
                if s0 > 0 && tree_len + s0 < 1024 {
                    comp_size = tree_len + s0
                }
            } else {
                four_stream = true
                seg := (nlit + 3) / 4
                jbase := tree_len
                base := jbase + 6
                l1 := ZEncodeHuffStream(lit_buf[0..seg], &codes, &clens, mut scratch[base..scratch.Len()])
                if l1 > 0 && l1 <= 65535 {
                    l2 := ZEncodeHuffStream(lit_buf[seg..2 * seg], &codes, &clens, mut scratch[base + l1..scratch.Len()])
                    if l2 > 0 && l2 <= 65535 {
                        l3 := ZEncodeHuffStream(lit_buf[2 * seg..3 * seg], &codes, &clens, mut scratch[base + l1 + l2..scratch.Len()])
                        if l3 > 0 && l3 <= 65535 {
                            l4 := ZEncodeHuffStream(lit_buf[3 * seg..nlit], &codes, &clens, mut scratch[base + l1 + l2 + l3..scratch.Len()])
                            if l4 > 0 {
                                scratch[jbase] = Trunc[u8](l1)
                                scratch[jbase + 1] = Trunc[u8](l1 >> 8)
                                scratch[jbase + 2] = Trunc[u8](l2)
                                scratch[jbase + 3] = Trunc[u8](l2 >> 8)
                                scratch[jbase + 4] = Trunc[u8](l3)
                                scratch[jbase + 5] = Trunc[u8](l3 >> 8)
                                comp_size = tree_len + 6 + l1 + l2 + l3 + l4
                            }
                        }
                    }
                }
            }
            if comp_size > 0 {
                var hdr_len := 3
                if four_stream {
                    hdr_len = if nlit < 16384 && comp_size < 16384 { 4 } else { 5 }
                }
                if hdr_len + comp_size < raw_total && hdr_len + comp_size <= out.Len() {
                    if !four_stream {
                        out[0] = Trunc[u8](2 | ((nlit & 15) << 4))
                        out[1] = Trunc[u8](((nlit >> 4) & 63) | ((comp_size & 3) << 6))
                        out[2] = Trunc[u8]((comp_size >> 2) & 0xFF)
                    } else if hdr_len == 4 {
                        out[0] = Trunc[u8](2 | (2 << 2) | ((nlit & 15) << 4))
                        out[1] = Trunc[u8]((nlit >> 4) & 0xFF)
                        out[2] = Trunc[u8](((nlit >> 12) & 3) | ((comp_size & 63) << 2))
                        out[3] = Trunc[u8]((comp_size >> 6) & 0xFF)
                    } else {
                        out[0] = Trunc[u8](2 | (3 << 2) | ((nlit & 15) << 4))
                        out[1] = Trunc[u8]((nlit >> 4) & 0xFF)
                        out[2] = Trunc[u8](((nlit >> 12) & 63) | ((comp_size & 3) << 6))
                        out[3] = Trunc[u8]((comp_size >> 2) & 0xFF)
                        out[4] = Trunc[u8]((comp_size >> 10) & 0xFF)
                    }
                    (mut out[hdr_len..hdr_len + comp_size]).CopyFrom(scratch[0..comp_size])
                    return hdr_len + comp_size
                }
            }
        }
    }
    if raw_total > out.Len() {
        return -1
    }
    p := ZWriteRawRleLitHeader(out, 0, 0, nlit)
    (mut out[p..p + nlit]).CopyFrom(lit_buf)
    return p + nlit
}

// ZLlCode maps literal length ll to its RFC 8878 symbol, extra value and bit count.
ZLlCode(ll: int): (sym: int, extra: u64, nbits: u64) {
    if ll < 16 {
        return (sym: ll, extra: 0, nbits: 0)
    }
    u := Trunc[u64](ll)
    var i := 19
    for i > 0 && u < ZLlBase[i] {
        i -= 1
    }
    return (sym: 16 + i, extra: u - ZLlBase[i], nbits: ZLlBits[i])
}

// ZMlCode maps match length ml (>= 3) to its RFC 8878 symbol, extra value and bit count.
ZMlCode(ml: int): (sym: int, extra: u64, nbits: u64) {
    if ml < 35 {
        return (sym: ml - 3, extra: 0, nbits: 0)
    }
    u := Trunc[u64](ml)
    var i := 20
    for i > 0 && u < ZMlBase[i] {
        i -= 1
    }
    return (sym: 32 + i, extra: u - ZMlBase[i], nbits: ZMlBits[i])
}

// ZOfCode maps Offset_Value ofv (>= 1) to its RFC 8878 symbol, extra value and bit count.
ZOfCode(ofv: u32): (sym: int, extra: u64, nbits: u64) {
    v := u64(ofv)
    hb := 63 - raw.Clz64(v)
    nb := Trunc[u64](hb)
    return (sym: hb, extra: v - (u64(1) << nb), nbits: nb)
}

// ZFseStep64 advances an FSE encoding state for sym in t, returning emitted bits.
ZFseStep64(t: &ZEncTable64, state: int, sym: int): (next: int, bits: u64, nb: u64) {
    es := t.syms[sym]
    nb := if state < int(es.split) { int(es.nb_hi) - 1 } else { int(es.nb_hi) }
    ns := (state + 64) >> nb
    idx := ns - int(es.count)
    next := int(t.states[int(es.start) + idx])
    bits := Trunc[u64](state & ((1 << nb) - 1))
    return (next: next, bits: bits, nb: Trunc[u64](nb))
}

// ZFseStep32 advances an FSE encoding state for sym in the log-5 offset table.
ZFseStep32(t: &ZEncTable32, state: int, sym: int): (next: int, bits: u64, nb: u64) {
    es := t.syms[sym]
    nb := if state < int(es.split) { int(es.nb_hi) - 1 } else { int(es.nb_hi) }
    ns := (state + 32) >> nb
    idx := ns - int(es.count)
    next := int(t.states[int(es.start) + idx])
    bits := Trunc[u64](state & ((1 << nb) - 1))
    return (next: next, bits: bits, nb: Trunc[u64](nb))
}

// ZWriteSequences encodes seqs[0..nseq] into out using RLE (when all codes match)
// or predefined FSE tables; returns bytes written or -1 on overflow.
ZWriteSequences(seqs: []ZSeq, out: mut []u8): int {
    nseq := seqs.Len()
    var p := 0
    if nseq == 0 {
        if out.Len() < 1 {
            return -1
        }
        out[0] = 0
        return 1
    }
    if out.Len() < 8 {
        return -1
    }
    if nseq < 128 {
        out[p] = Trunc[u8](nseq)
        p += 1
    } else if nseq < 0x7F00 {
        out[p] = Trunc[u8]((nseq >> 8) + 128)
        out[p + 1] = Trunc[u8](nseq & 0xFF)
        p += 2
    } else {
        v := nseq - 0x7F00
        out[p] = 0xFF
        out[p + 1] = Trunc[u8](v & 0xFF)
        out[p + 2] = Trunc[u8]((v >> 8) & 0xFF)
        p += 3
    }
    // Check if LL, OF or ML is constant across all sequences for RLE mode.
    first_ll := ZLlCode(int(seqs[0].ll)).sym
    first_of := ZOfCode(seqs[0].ofv).sym
    first_ml := ZMlCode(int(seqs[0].ml)).sym
    var ll_rle := true
    var of_rle := true
    var ml_rle := true
    for i in 1..nseq {
        if ll_rle && ZLlCode(int(seqs[i].ll)).sym != first_ll {
            ll_rle = false
        }
        if of_rle && ZOfCode(seqs[i].ofv).sym != first_of {
            of_rle = false
        }
        if ml_rle && ZMlCode(int(seqs[i].ml)).sym != first_ml {
            ml_rle = false
        }
    }
    ll_mode := if ll_rle { ZModeRle } else { ZModePredef }
    of_mode := if of_rle { ZModeRle } else { ZModePredef }
    ml_mode := if ml_rle { ZModeRle } else { ZModePredef }
    out[p] = Trunc[u8]((ll_mode << 6) | (of_mode << 4) | (ml_mode << 2))
    p += 1
    if ll_rle {
        out[p] = Trunc[u8](first_ll)
        p += 1
    }
    if of_rle {
        out[p] = Trunc[u8](first_of)
        p += 1
    }
    if ml_rle {
        out[p] = Trunc[u8](first_ml)
        p += 1
    }
    var bw := ZBitWNew()
    last := seqs[nseq - 1]
    llc := ZLlCode(int(last.ll))
    ofc := ZOfCode(last.ofv)
    mlc := ZMlCode(int(last.ml))
    var sl := if ll_rle { 0 } else { int(ZLlEnc.states[int(ZLlEnc.syms[llc.sym].start)]) }
    var so := if of_rle { 0 } else { int(ZOfEnc.states[int(ZOfEnc.syms[ofc.sym].start)]) }
    var sm := if ml_rle { 0 } else { int(ZMlEnc.states[int(ZMlEnc.syms[mlc.sym].start)]) }
    // Reverse order of decoder reads: LL extra, ML extra, OF extra.
    ZBitWAdd(mut bw, mut out[p..out.Len()], llc.extra, llc.nbits)
    ZBitWAdd(mut bw, mut out[p..out.Len()], mlc.extra, mlc.nbits)
    ZBitWAdd(mut bw, mut out[p..out.Len()], ofc.extra, ofc.nbits)
    var k := nseq - 2
    for k >= 0 {
        sq := seqs[k]
        lc := ZLlCode(int(sq.ll))
        oc := ZOfCode(sq.ofv)
        mc := ZMlCode(int(sq.ml))
        // State updates in reverse of decoder read order: SO, SM, SL.
        if !of_rle {
            st_o := ZFseStep32(&ZOfEnc, so, oc.sym)
            so = st_o.next
            ZBitWAdd(mut bw, mut out[p..out.Len()], st_o.bits, st_o.nb)
        }
        if !ml_rle {
            st_m := ZFseStep64(&ZMlEnc, sm, mc.sym)
            sm = st_m.next
            ZBitWAdd(mut bw, mut out[p..out.Len()], st_m.bits, st_m.nb)
        }
        if !ll_rle {
            st_l := ZFseStep64(&ZLlEnc, sl, lc.sym)
            sl = st_l.next
            ZBitWAdd(mut bw, mut out[p..out.Len()], st_l.bits, st_l.nb)
        }
        ZBitWAdd(mut bw, mut out[p..out.Len()], lc.extra, lc.nbits)
        ZBitWAdd(mut bw, mut out[p..out.Len()], mc.extra, mc.nbits)
        ZBitWAdd(mut bw, mut out[p..out.Len()], oc.extra, oc.nbits)
        k -= 1
    }
    // Initial states in reverse of decoder read order: SM, SO, SL.
    if !ml_rle {
        ZBitWAdd(mut bw, mut out[p..out.Len()], Trunc[u64](sm), 6)
    }
    if !of_rle {
        ZBitWAdd(mut bw, mut out[p..out.Len()], Trunc[u64](so), 5)
    }
    if !ll_rle {
        ZBitWAdd(mut bw, mut out[p..out.Len()], Trunc[u64](sl), 6)
    }
    nbytes := ZBitWFinish(mut bw, mut out[p..out.Len()])
    if nbytes < 0 {
        return -1
    }
    return p + nbytes
}

// ZWriteBlockHeader writes a 3-byte RFC 8878 block header at out[at..at + 3].
ZWriteBlockHeader(out: mut []u8, at: int, last: bool, btype: int, bsize: int) {
    h := (if last { 1 } else { 0 }) | (btype << 1) | (bsize << 3)
    out[at] = Trunc[u8](h & 0xFF)
    out[at + 1] = Trunc[u8]((h >> 8) & 0xFF)
    out[at + 2] = Trunc[u8]((h >> 16) & 0xFF)
}

// ZEmitBlock compresses src[start..end] into out[at..] and returns the new offset.
// Falls back to RLE_Block or Raw_Block so compressed output never exceeds raw size.
ZEmitBlock(src: []u8, start: int, end: int, hist_floor: int, level: int, last: bool, rep: mut ZRep, head: mut []u32, chain: mut []u32, lit_buf: mut []u8, scratch: mut []u8, seqs: mut []ZSeq, out: mut []u8, at: int): int {
    blen := end - start
    if blen == 0 {
        ZWriteBlockHeader(out, at, last, ZBlkRaw, 0)
        return at + 3
    }
    if ZAllSame(src[start..end]) {
        ZWriteBlockHeader(out, at, last, ZBlkRle, blen)
        out[at + 3] = src[start]
        return at + 4
    }
    if level <= 0 || blen < 16 {
        ZWriteBlockHeader(out, at, last, ZBlkRaw, blen)
        (mut out[at + 3..at + 3 + blen]).CopyFrom(src[start..end])
        return at + 3 + blen
    }
    saved_rep := *rep
    sc := ZScanBlock(src, start, end, hist_floor, level, rep, head, chain, lit_buf, seqs)
    // Emit literals and sequences into out[at + 3..at + 3 + blen].
    body := mut out[at + 3..at + 3 + blen]
    lit_bytes := ZWriteLiterals(lit_buf[0..sc.nlit], body, scratch)
    if lit_bytes > 0 && lit_bytes < blen {
        seq_bytes := ZWriteSequences(seqs[0..sc.nseq], mut body[lit_bytes..blen])
        if seq_bytes > 0 && lit_bytes + seq_bytes < blen {
            ZWriteBlockHeader(out, at, last, ZBlkComp, lit_bytes + seq_bytes)
            return at + 3 + lit_bytes + seq_bytes
        }
    }
    // Compressed block was not smaller: restore repeat offsets and emit Raw_Block.
    *rep = saved_rep
    ZWriteBlockHeader(out, at, last, ZBlkRaw, blen)
    (mut out[at + 3..at + 3 + blen]).CopyFrom(src[start..end])
    return at + 3 + blen
}

// ZWriteOneShotHeader writes the Zstandard magic and frame header for a known
// input length n, returning the next byte offset.
ZWriteOneShotHeader(out: mut []u8, n: int): int {
    PutLe32(out, 0, ZEncMagic)
    if n <= ZBlockMax {
        if n < 256 {
            out[4] = ZFhdSingleSeg | ZFhdChecksum
            out[5] = Trunc[u8](n)
            return 6
        }
        if n <= 65791 {
            v := n - 256
            out[4] = ZFhdSingleSeg | ZFhdChecksum | ZFhdFcs2
            out[5] = Trunc[u8](v & 0xFF)
            out[6] = Trunc[u8]((v >> 8) & 0xFF)
            return 7
        }
        out[4] = ZFhdSingleSeg | ZFhdChecksum | ZFhdFcs4
        PutLe32(out, 5, Trunc[u32](n))
        return 9
    }
    un := Trunc[u64](n)
    if un <= 0xFFFFFFFF {
        out[4] = ZFhdChecksum | ZFhdFcs4
        out[5] = ZEncWinDesc
        PutLe32(out, 6, Trunc[u32](un))
        return 10
    }
    out[4] = ZFhdChecksum | ZFhdFcs8
    out[5] = ZEncWinDesc
    PutLe64(out, 6, un)
    return 14
}

/// Compresses data into one RFC 8878 Zstandard frame with an XXH64 content
/// checksum at the specified level (<= 0 emits raw/RLE blocks only; 1 to 3
/// trades speed for stronger LZ77 matching and Huffman literal coding). No
/// block expands past its raw form.
///
/// Fails only with OutOfMemory. O(n); allocates the output bound in a and
/// temporary match tables in a sub-arena freed before returning.
export ZstdCompressLevel(a: &Arena, data: []u8, level: int): OutOfMemory![]u8 from a {
    n := data.Len()
    out := try a.Slice[u8](ZstdBound(n))
    var at := ZWriteOneShotHeader(out, n)
    var s := try a.Sub()
    defer s.Free()
    head := try s.Slice[u32](if level <= 0 { 1 } else { ZEncHashSize })
    chain := try s.Slice[u32](if level <= 0 { 1 } else { ZEncWin })
    lit_buf := try s.Slice[u8](if level <= 0 { 1 } else { ZBlockMax })
    scratch := try s.Slice[u8](if level <= 0 { 1 } else { ZBlockMax + 1024 })
    seqs := try s.Slice[ZSeq](if level <= 0 { 1 } else { ZEncMaxSeqs })
    var rep := ZRepInit()
    if n == 0 {
        at = ZEmitBlock(data, 0, 0, 0, level, true, mut rep, head, chain, lit_buf, scratch, seqs, out, at)
    } else {
        var pos := 0
        for pos < n {
            end := if n - pos > ZBlockMax { pos + ZBlockMax } else { n }
            last := end == n
            at = ZEmitBlock(data, pos, end, 0, level, last, mut rep, head, chain, lit_buf, scratch, seqs, out, at)
            pos = end
        }
    }
    var xx := ZxNew()
    ZxUpdate(mut xx, data)
    PutLe32(out, at, Trunc[u32](ZxDigest(&xx)))
    return out[0..at + 4]
}

/// Compresses data into one RFC 8878 Zstandard frame with an XXH64 content
/// checksum at default level 3. No block expands past its raw form.
///
/// Fails only with OutOfMemory. O(n); allocates as ZstdCompressLevel does.
export ZstdCompress(a: &Arena, data: []u8): OutOfMemory![]u8 from a {
    return try ZstdCompressLevel(a, data, 3)
}
