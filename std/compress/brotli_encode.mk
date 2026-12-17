// Why: HTTP servers and static asset pipelines need pure-Mk RFC 7932 Brotli
// compression beside BrotliDecoder, with zero unsafe code and bounded arena
// memory.
//
// What: BrotliCompress and BrotliCompressLevel (RFC 7932 one-shot compression),
// plus the shared meta-block, LZ77, Huffman, and prefix-tree encoding helpers
// used by BrotliEncoder (brotli_stream.mk).
//
// How: writes WBITS=16 (65,520-byte sliding window) streams in meta-blocks of
// up to 64 KiB. Each meta-block runs a 4-byte hash-chain LZ77 match finder with
// Brotli's 4-slot distance ring buffer and short-distance codes, computes
// length-limited Huffman prefix codes for literals, insert-and-copy commands,
// and distances, and falls back to an uncompressed meta-block whenever
// compressed output would not shrink the block.

import std.raw

const BrEncWin: int = 65520 // (1 << 16) - 16 for WBITS = 16
const BrEncBlockMax: int = 65536
const BrEncHistCap: int = 131072
const BrEncOutCap: int = 65600
const BrEncHashBits: int = 15
const BrEncHashSize: int = 32768
const BrEncChainMask: int = 65535
const BrEncHashMul: u32 = 2654435761
const BrEncMaxCmds: int = 32770
const BrEncDistAlpha: int = 64 // NPOSTFIX = 0, NDIRECT = 0
const BrEncMaxCodeLen: int = 15
const BrEncMaxClLen: int = 5
const BrEncMinMatch: int = 4

// Maps (ins_code >> 3) * 3 + (copy_code >> 3) to RFC 7932 IAC cell index (2..10).
const BrIacCell: [9]int = [2, 3, 6, 4, 5, 8, 7, 9, 10]

// RFC 7932 section 3.5 code-length VLC bits and widths for lengths 0..5.
const BrClVlcBits: [6]u64 = [0, 7, 3, 2, 1, 15]
const BrClVlcLen: [6]u64 = [2, 4, 3, 2, 2, 4]

// BrBitW is an LSB-first bit writer for RFC 7932 streams.
struct BrBitW {
    acc: u64
    cnt: u64
    pos: int
    full: bool
}

BrBitWNew(): BrBitW {
    return Zero()
}

BrBitWAdd(bw: mut BrBitW, out: mut []u8, val: u64, nbits: u64) {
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

BrBitWAlign(bw: mut BrBitW, out: mut []u8) {
    if bw.full || bw.cnt == 0 {
        return
    }
    if bw.pos >= out.Len() {
        bw.full = true
        return
    }
    out[bw.pos] = Trunc[u8](bw.acc)
    bw.pos += 1
    bw.acc = 0
    bw.cnt = 0
}

// BrDistState tracks the RFC 7932 4-slot distance ring buffer across meta-blocks.
struct BrDistState {
    rb: [4]int
    idx: int
}

BrDistInit(): BrDistState {
    return BrDistState(rb: [16, 15, 11, 4], idx: 0)
}

// BrCmd is one insert-and-copy command with optional distance code and extra bits.
struct BrCmd {
    iac: u16
    ins_len: u32
    ins_extra: u32
    ins_nb: u8
    copy_extra: u32
    copy_nb: u8
    dcode: u8
    has_dist: bool
    dextra: u32
    dnb: u8
}

BrotliBound(n: int): int {
    return n + (n >> 13) + 64
}

BrHash4(src: []u8, p: int): int {
    return Trunc[int]((Le32(src, p) *% BrEncHashMul) >> Trunc[u32](32 - BrEncHashBits))
}

BrInsertHash(src: []u8, p: int, head: mut []u32, chain: mut []u32) {
    h := BrHash4(src, p)
    chain[p & BrEncChainMask] = head[h]
    head[h] = Trunc[u32](p + 1)
}

// BrInsCode maps insert length n to its RFC 7932 code (0..23), extra value and bits.
BrInsCode(n: int): (code: int, extra: u32, nb: u8) {
    if n < 6 {
        return (code: n, extra: 0, nb: 0)
    }
    var i := 23
    for i > 6 && n < BrInsBase[i] {
        i -= 1
    }
    return (code: i, extra: Trunc[u32](n - BrInsBase[i]), nb: BrInsExtra[i])
}

// BrCopyCode maps copy length n (>= 2) to its RFC 7932 code (0..23), extra value and bits.
BrCopyCode(n: int): (code: int, extra: u32, nb: u8) {
    if n < 10 {
        return (code: n - 2, extra: 0, nb: 0)
    }
    var i := 23
    for i > 8 && n < BrCopyBase[i] {
        i -= 1
    }
    return (code: i, extra: Trunc[u32](n - BrCopyBase[i]), nb: BrCopyExtra[i])
}

// BrIacSymbol packs (ins_code, copy_code, zero_dist) into a 0..703 IAC symbol.
BrIacSymbol(ins_code: int, copy_code: int, zero_dist: bool): u16 {
    ib := ins_code >> 3
    cb := copy_code >> 3
    cell := if zero_dist && ib == 0 && cb < 2 { cb } else { BrIacCell[ib * 3 + cb] }
    return Trunc[u16]((cell << 6) | ((ins_code & 7) << 3) | (copy_code & 7))
}

// BrEncodeDist encodes backward distance dist using ring-buffer short codes or
// general distance coding (NPOSTFIX=0, NDIRECT=0) and updates ds when pushed.
BrEncodeDist(
    ds: mut BrDistState,
    dist: int,
    ins_code: int,
    copy_code: int,
): (zero_dist: bool, dcode: u8, dextra: u32, dnb: u8) {
    last := ds.rb[(ds.idx - 1) & 3]
    if dist == last {
        if ins_code < 8 && copy_code < 16 {
            return (zero_dist: true, dcode: 0, dextra: 0, dnb: 0)
        }
        return (zero_dist: false, dcode: 0, dextra: 0, dnb: 0)
    }
    // Check ring buffer slots 1..3.
    for s in 1..4 {
        if dist == ds.rb[(ds.idx - 1 - s) & 3] {
            ds.rb[ds.idx & 3] = dist
            ds.idx = (ds.idx + 1) & 3
            return (zero_dist: false, dcode: Trunc[u8](s), dextra: 0, dnb: 0)
        }
    }
    // Check short delta codes 4..9 (relative to last) and 10..15 (relative to 2nd).
    second := ds.rb[(ds.idx - 2) & 3]
    for k in 0..12 {
        base := if k < 6 { last } else { second }
        if base + BrShortDelta[k] == dist {
            ds.rb[ds.idx & 3] = dist
            ds.idx = (ds.idx + 1) & 3
            return (zero_dist: false, dcode: Trunc[u8](4 + k), dextra: 0, dnb: 0)
        }
    }
    // General distance code (dcode >= 16, NPOSTFIX = 0, NDIRECT = 0).
    x := Trunc[u64](dist + 3)
    nb := (63 - raw.Clz64(x)) - 1
    nb_u := Trunc[u64](nb)
    half := Trunc[int]((x >> nb_u) & 1)
    dcode := 16 + ((nb - 1) << 1) + half
    dextra := Trunc[u32](x - (Trunc[u64](2 + half) << nb_u))
    ds.rb[ds.idx & 3] = dist
    ds.idx = (ds.idx + 1) & 3
    return (zero_dist: false, dcode: Trunc[u8](dcode), dextra, dnb: Trunc[u8](nb))
}

// BrBestMatch finds the best backward match at pos within [min_pos, end).
BrBestMatch(
    src: []u8,
    pos: int,
    min_pos: int,
    end: int,
    ds: &BrDistState,
    head: []u32,
    chain: []u32,
    max_probes: int,
): (ml: int, dist: int) {
    var best_ml := 0
    var best_dist := 0
    // Check recent ring-buffer distances first (3-byte matches are profitable here).
    for s in 0..4 {
        rd := ds.rb[(ds.idx - 1 - s) & 3]
        if rd > 0 && rd <= BrEncWin && pos - rd >= min_pos && pos + 3 <= end {
            cand := pos - rd
            if src[cand] == src[pos] && src[cand + 1] == src[pos + 1] && src[cand + 2] == src[pos + 2] {
                ml := ZMatchLen(src, cand, pos, end)
                if ml > best_ml {
                    best_ml = ml
                    best_dist = rd
                    if pos + ml == end {
                        return (ml: best_ml, dist: best_dist)
                    }
                }
            }
        }
    }
    if pos + BrEncMinMatch > end {
        return (ml: best_ml, dist: best_dist)
    }
    h := BrHash4(src, pos)
    var cand_plus := int(head[h])
    var probes := 0
    for cand_plus > 0 && probes < max_probes {
        cand := cand_plus - 1
        if cand < min_pos || cand >= pos {
            break
        }
        d := pos - cand
        if d > BrEncWin {
            break
        }
        if src[cand] == src[pos] && src[cand + 1] == src[pos + 1] && src[cand + 2] == src[pos + 2] && src[cand + 3] == src[pos + 3] {
            ml := ZMatchLen(src, cand, pos, end)
            if ml > best_ml && (ml >= BrEncMinMatch || best_ml == 0) {
                best_ml = ml
                best_dist = d
                if ml >= 128 || pos + ml == end {
                    break
                }
            }
        }
        next_plus := int(chain[cand & BrEncChainMask])
        if next_plus >= cand_plus {
            break
        }
        cand_plus = next_plus
        probes += 1
    }
    return (ml: best_ml, dist: best_dist)
}

// BrScanMetaBlock scans src[start..end] into insert-and-copy commands and literals.
BrScanMetaBlock(
    src: []u8,
    start: int,
    end: int,
    hist_floor: int,
    level: int,
    ds: mut BrDistState,
    head: mut []u32,
    chain: mut []u32,
    lit_buf: mut []u8,
    cmds: mut []BrCmd,
): (nlit: int, ncmd: int) {
    max_probes := if level <= 1 { 1 } else if level == 2 { 4 } else if level == 3 { 8 } else { 16 }
    lazy := level >= 3
    var p := start
    var anchor := start
    var nlit := 0
    var ncmd := 0
    limit := end - BrEncMinMatch
    for p <= limit {
        min_pos := if p - BrEncWin > hist_floor { p - BrEncWin } else { hist_floor }
        m := BrBestMatch(src, p, min_pos, end, &ds, head[..], chain[..], max_probes)
        BrInsertHash(src, p, head, chain)
        if m.ml < 3 {
            p += 1
            continue
        }
        var best_ml := m.ml
        var best_dist := m.dist
        if lazy && p + 1 <= limit && best_ml < 64 {
            min_next := if p + 1 - BrEncWin > hist_floor { p + 1 - BrEncWin } else { hist_floor }
            m2 := BrBestMatch(src, p + 1, min_next, end, &ds, head[..], chain[..], max_probes)
            if m2.ml >= best_ml + 2 {
                p += 1
                BrInsertHash(src, p, head, chain)
                best_ml = m2.ml
                best_dist = m2.dist
            }
        }
        ins_len := p - anchor
        if ins_len > 0 {
            (mut lit_buf[nlit..nlit + ins_len]).CopyFrom(src[anchor..p])
            nlit += ins_len
        }
        ic := BrInsCode(ins_len)
        cc := BrCopyCode(best_ml)
        dc := BrEncodeDist(ds, best_dist, ic.code, cc.code)
        iac := BrIacSymbol(ic.code, cc.code, dc.zero_dist)
        cmds[ncmd] = BrCmd(iac, ins_len: Trunc[u32](ins_len), ins_extra: ic.extra, ins_nb: ic.nb,
            copy_extra: cc.extra, copy_nb: cc.nb, dcode: dc.dcode, has_dist: !dc.zero_dist, dextra: dc.dextra, dnb: dc.dnb)
        ncmd += 1
        step_end := p + best_ml
        if level >= 2 {
            idx_end := if step_end - 1 < limit { step_end - 1 } else { limit }
            var q := p + 1
            for q <= idx_end {
                BrInsertHash(src, q, head, chain)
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
        ic := BrInsCode(rem)
        // Dummy copy code 0 (copy length 2): decoder finishes immediately after rem literals.
        iac := BrIacSymbol(ic.code, 0, ic.code < 8)
        cmds[ncmd] = BrCmd(
            iac,
            ins_len: Trunc[u32](rem),
            ins_extra: ic.extra,
            ins_nb: ic.nb,
            ..zero
        )
        ncmd += 1
    }
    return (nlit, ncmd)
}

// BrLengths computes length-limited optimal Huffman code lengths (<= limit)
// for freq[0..alpha] (alpha <= 704, at least 2 symbols with freq > 0).
BrLengths(freq: []int, lens: mut []u8, limit: int) {
    alpha := freq.Len()
    var keys: [704]u64 = [0; 704]
    var m := 0
    for s in 0..alpha {
        lens[s] = 0
        if freq[s] > 0 {
            keys[m] = (Cast[u64](freq[s]) << 16) | Cast[u64](s)
            m += 1
        }
    }
    (mut keys[0..m]).Sort(fn(a: &u64, b: &u64): bool {
        return *a < *b
    })
    var w: [704]int = [0; 704]
    for i in 0..m {
        w[i] = Trunc[int](keys[i] >> 16)
    }
    MinRedundancy(mut w[0..m])
    var cnt: [16]int = [0; 16]
    for i in 0..m {
        d := if w[i] > limit { limit } else { w[i] }
        cnt[d] += 1
    }
    var total := 0
    for l in 1..limit + 1 {
        total += cnt[l] << (limit - l)
    }
    for total != 1 << limit {
        cnt[limit] -= 1
        var l := limit - 1
        for l > 0 {
            if cnt[l] != 0 {
                cnt[l] -= 1
                cnt[l + 1] += 2
                break
            }
            l -= 1
        }
        total -= 1
    }
    var i := 0
    var l := limit
    for l >= 1 {
        for _ in 0..cnt[l] {
            lens[Trunc[int](keys[i] & 0xFFFF)] = Trunc[u8](l)
            i += 1
        }
        l -= 1
    }
}

// BrCanonicalCodes assigns LSB-first bit-reversed canonical codes matching BBuildTable.
BrCanonicalCodes(lens: []u8, codes: mut []u16) {
    var cnt: [16]int = [0; 16]
    for s in 0..lens.Len() {
        cnt[int(lens[s])] += 1
    }
    cnt[0] = 0
    var next: [16]int = [0; 16]
    var code := 0
    for l in 1..16 {
        code = (code + cnt[l - 1]) << 1
        next[l] = code
    }
    for s in 0..lens.Len() {
        l := int(lens[s])
        if l != 0 {
            codes[s] = Trunc[u16](BBitReverse(next[l], l))
            next[l] += 1
        } else {
            codes[s] = 0
        }
    }
}

// BrEmitRepeatRun appends RFC 7932 bijective repeat codes (sym 16 base 4, sym 17 base 8).
BrEmitRepeatRun(sym: u8, run: int, rsym: mut [768]u8, rext: mut [768]u8, nr: mut int) {
    base := if sym == 16 { 4 } else { 8 }
    max_one := if sym == 16 { 6 } else { 10 }
    var digits: [8]u8 = [0; 8]
    var nd := 0
    var r := run
    for r > max_one {
        digits[nd] = Trunc[u8]((r - 3) % base)
        nd += 1
        r = (r - 3) / base + 2
    }
    digits[nd] = Trunc[u8](r - 3)
    nd += 1
    var k := nd - 1
    for k >= 0 {
        rsym[*nr] = sym
        rext[*nr] = digits[k]
        *nr += 1
        k -= 1
    }
}

// BrWritePrefixTree writes an RFC 7932 simple or complex prefix code for
// freq[0..alpha] into bw/out and fills lens[0..alpha] and codes[0..alpha].
BrWritePrefixTree(
    bw: mut BrBitW,
    out: mut []u8,
    freq: []int,
    alpha: int,
    lens: mut []u8,
    codes: mut []u16,
) {
    for s in 0..alpha {
        lens[s] = 0
        codes[s] = 0
    }
    var active: [4]int = [0; 4]
    var nz := 0
    var last_nz := 0
    for s in 0..alpha {
        if freq[s] > 0 {
            if nz < 4 {
                active[nz] = s
            }
            nz += 1
            last_nz = s
        }
    }
    abits := Trunc[u64](BAlphaBits(alpha))
    if nz == 0 {
        BrBitWAdd(bw, out, 1, 2)
        BrBitWAdd(bw, out, 0, 2)
        BrBitWAdd(bw, out, 0, abits)
        return
    }
    if nz == 1 {
        BrBitWAdd(bw, out, 1, 2)
        BrBitWAdd(bw, out, 0, 2)
        BrBitWAdd(bw, out, Trunc[u64](active[0]), abits)
        return
    }
    if nz <= 4 {
        // Sort active[0..nz] by descending frequency for optimal simple tree assignment.
        for i in 0..nz {
            var best := i
            for j in i + 1..nz {
                if freq[active[j]] > freq[active[best]] {
                    best = j
                }
            }
            tmp := active[i]
            active[i] = active[best]
            active[best] = tmp
        }
        BrBitWAdd(bw, out, 1, 2)
        BrBitWAdd(bw, out, Trunc[u64](nz - 1), 2)
        for i in 0..nz {
            BrBitWAdd(bw, out, Trunc[u64](active[i]), abits)
        }
        if nz == 2 {
            lens[active[0]] = 1
            lens[active[1]] = 1
        } else if nz == 3 {
            lens[active[0]] = 1
            lens[active[1]] = 2
            lens[active[2]] = 2
        } else {
            // Choose flat [2,2,2,2] (sel=0) vs skewed [1,2,3,3] (sel=1).
            flat := 2 * (freq[active[0]] + freq[active[1]] + freq[active[2]] + freq[active[3]])
            skew := freq[active[0]] + 2 * freq[active[1]] + 3 * (freq[active[2]] + freq[active[3]])
            sel := if skew < flat { 1 } else { 0 }
            BrBitWAdd(bw, out, Trunc[u64](sel), 1)
            if sel == 0 {
                lens[active[0]] = 2
                lens[active[1]] = 2
                lens[active[2]] = 2
                lens[active[3]] = 2
            } else {
                lens[active[0]] = 1
                lens[active[1]] = 2
                lens[active[2]] = 3
                lens[active[3]] = 3
            }
        }
        BrCanonicalCodes(lens[0..alpha], mut codes[0..alpha])
        return
    }
    // Complex prefix code (RFC 7932 section 3.5).
    BrLengths(freq[0..alpha], mut lens[0..alpha], BrEncMaxCodeLen)
    BrCanonicalCodes(lens[0..alpha], mut codes[0..alpha])
    var rsym: [768]u8 = [0; 768]
    var rext: [768]u8 = [0; 768]
    var nr := 0
    var prev_len := 8
    var i := 0
    total := last_nz + 1
    for i < total {
        v := int(lens[i])
        var r := 1
        for i + r < total && int(lens[i + r]) == v {
            r += 1
        }
        i += r
        if v == 0 {
            if r >= 3 {
                BrEmitRepeatRun(17, r, mut rsym, mut rext, mut nr)
            } else {
                for _ in 0..r {
                    rsym[nr] = 0
                    rext[nr] = 0
                    nr += 1
                }
            }
        } else {
            if v == prev_len && r >= 3 {
                BrEmitRepeatRun(16, r, mut rsym, mut rext, mut nr)
            } else {
                rsym[nr] = Trunc[u8](v)
                rext[nr] = 0
                nr += 1
                prev_len = v
                r -= 1
                if r >= 3 {
                    BrEmitRepeatRun(16, r, mut rsym, mut rext, mut nr)
                } else {
                    for _ in 0..r {
                        rsym[nr] = Trunc[u8](v)
                        rext[nr] = 0
                        nr += 1
                    }
                }
            }
        }
    }
    var cl_freq: [18]int = [0; 18]
    var cl_nz := 0
    var cl_only := 0
    for j in 0..nr {
        s := int(rsym[j])
        if cl_freq[s] == 0 {
            cl_nz += 1
            cl_only = s
        }
        cl_freq[s] += 1
    }
    var cl_lens: [18]u8 = [0; 18]
    var cl_codes: [18]u16 = [0; 18]
    if cl_nz == 1 {
        cl_lens[cl_only] = 1
    } else {
        BrLengths(&cl_freq, mut cl_lens, BrEncMaxClLen)
        BrCanonicalCodes(&cl_lens, mut cl_codes)
    }
    // Emit HSKIP = 0 (2 bits), then CL lengths in RFC order until space == 0.
    BrBitWAdd(bw, out, 0, 2)
    var space := 32
    for idx in 0..18 {
        if space <= 0 {
            break
        }
        l := int(cl_lens[BrClOrder[idx]])
        BrBitWAdd(bw, out, BrClVlcBits[l], BrClVlcLen[l])
        if l > 0 {
            space -= 32 >> l
        }
    }
    for j in 0..nr {
        s := int(rsym[j])
        if cl_nz >= 2 {
            BrBitWAdd(bw, out, u64(cl_codes[s]), u64(cl_lens[s]))
        }
        if s == 16 {
            BrBitWAdd(bw, out, u64(rext[j]), 2)
        } else if s == 17 {
            BrBitWAdd(bw, out, u64(rext[j]), 3)
        }
    }
}

// BrWriteUncompMetaBlock writes a non-last uncompressed meta-block for raw bytes.
BrWriteUncompMetaBlock(bw: mut BrBitW, out: mut []u8, raw: []u8) {
    mlen := raw.Len()
    v := Trunc[u64](mlen - 1)
    BrBitWAdd(bw, out, 0, 1) // ISLAST = 0
    if v < 65536 {
        BrBitWAdd(bw, out, 0, 2) // MNIBBLES = 4
        BrBitWAdd(bw, out, v, 16)
    } else if v < 1048576 {
        BrBitWAdd(bw, out, 1, 2) // MNIBBLES = 5
        BrBitWAdd(bw, out, v, 20)
    } else {
        BrBitWAdd(bw, out, 2, 2) // MNIBBLES = 6
        BrBitWAdd(bw, out, v, 24)
    }
    BrBitWAdd(bw, out, 1, 1) // ISUNCOMPRESSED = 1
    BrBitWAlign(bw, out)
    if bw.pos + mlen > out.Len() {
        bw.full = true
        return
    }
    (mut out[bw.pos..bw.pos + mlen]).CopyFrom(raw)
    bw.pos += mlen
}

// BrWriteEmptyLast writes an empty last meta-block (ISLAST=1, ISLASTEMPTY=1).
BrWriteEmptyLast(bw: mut BrBitW, out: mut []u8) {
    BrBitWAdd(bw, out, 1, 1) // ISLAST = 1
    BrBitWAdd(bw, out, 1, 1) // ISLASTEMPTY = 1
}

// BrWriteEmptyMetaSync writes a 0-byte non-last metadata block to byte-align a stream.
BrWriteEmptyMetaSync(bw: mut BrBitW, out: mut []u8) {
    BrBitWAdd(bw, out, 0, 1) // ISLAST = 0
    BrBitWAdd(bw, out, 3, 2) // MNIBBLES = 0 (metadata)
    BrBitWAdd(bw, out, 0, 1) // reserved = 0
    BrBitWAdd(bw, out, 0, 2) // MSKIPBYTES = 0
    BrBitWAlign(bw, out)
}

// BrEmitMetaBlock compresses src[start..end] (at most BrEncBlockMax bytes) into
// bw/out, falling back to an uncompressed meta-block if compression does not shrink it.
BrEmitMetaBlock(
    src: []u8,
    start: int,
    end: int,
    hist_floor: int,
    level: int,
    is_last: bool,
    ds: mut BrDistState,
    head: mut []u32,
    chain: mut []u32,
    lit_buf: mut []u8,
    scratch: mut []u8,
    cmds: mut []BrCmd,
    bw: mut BrBitW,
    out: mut []u8,
) {
    blen := end - start
    if blen == 0 {
        if is_last {
            BrWriteEmptyLast(bw, out)
        }
        return
    }
    if level <= 0 || blen < 16 {
        BrWriteUncompMetaBlock(bw, out, src[start..end])
        if is_last {
            BrWriteEmptyLast(bw, out)
        }
        return
    }
    saved_ds := *ds
    sc := BrScanMetaBlock(src, start, end, hist_floor, level, ds, head, chain, lit_buf, cmds)
    // Encode into scratch starting at current sub-byte bit offset so size is exact.
    var tbw := BrBitW(acc: bw.acc, cnt: bw.cnt, pos: 0, full: false)
    // Meta-block header: ISLAST, optional ISLASTEMPTY=0, MNIBBLES=4, meta-block length minus one, optional ISUNCOMP=0.
    BrBitWAdd(mut tbw, mut scratch[0..blen], if is_last { 1 } else { 0 }, 1)
    if is_last {
        BrBitWAdd(mut tbw, mut scratch[0..blen], 0, 1) // ISLASTEMPTY = 0
    }
    BrBitWAdd(mut tbw, mut scratch[0..blen], 0, 2) // MNIBBLES = 4
    BrBitWAdd(mut tbw, mut scratch[0..blen], Trunc[u64](blen - 1), 16)
    if !is_last {
        BrBitWAdd(mut tbw, mut scratch[0..blen], 0, 1) // ISUNCOMPRESSED = 0
    }
    // 1 block type for L, I, D; NPOSTFIX=0, NDIRECT=0; cmode=0; NTREESL=1; NTREESD=1.
    BrBitWAdd(mut tbw, mut scratch[0..blen], 0, 3) // NBLTYPESL/I/D = 1
    BrBitWAdd(mut tbw, mut scratch[0..blen], 0, 6) // NPOSTFIX=0, NDIRECT=0
    BrBitWAdd(mut tbw, mut scratch[0..blen], 0, 2) // CMODE[0] = LSB6
    BrBitWAdd(mut tbw, mut scratch[0..blen], 0, 1) // NTREESL = 1
    BrBitWAdd(mut tbw, mut scratch[0..blen], 0, 1) // NTREESD = 1
    // Count symbol frequencies.
    var lit_freq: [256]int = [0; 256]
    for i in 0..sc.nlit {
        lit_freq[int(lit_buf[i])] += 1
    }
    var iac_freq: [704]int = [0; 704]
    var dist_freq: [64]int = [0; 64]
    for i in 0..sc.ncmd {
        c := cmds[i]
        iac_freq[int(c.iac)] += 1
        if c.has_dist {
            dist_freq[int(c.dcode)] += 1
        }
    }
    var lit_lens: [256]u8 = [0; 256]
    var lit_codes: [256]u16 = [0; 256]
    var iac_lens: [704]u8 = [0; 704]
    var iac_codes: [704]u16 = [0; 704]
    var dist_lens: [64]u8 = [0; 64]
    var dist_codes: [64]u16 = [0; 64]
    BrWritePrefixTree(mut tbw, mut scratch[0..blen], &lit_freq, 256, mut lit_lens, mut lit_codes)
    BrWritePrefixTree(mut tbw, mut scratch[0..blen], &iac_freq, 704, mut iac_lens, mut iac_codes)
    BrWritePrefixTree(
        mut tbw,
        mut scratch[0..blen],
        &dist_freq,
        BrEncDistAlpha,
        mut dist_lens,
        mut dist_codes,
    )
    // Emit commands and literals.
    var lp := 0
    for i in 0..sc.ncmd {
        if tbw.full {
            break
        }
        c := cmds[i]
        iac_i := int(c.iac)
        BrBitWAdd(mut tbw, mut scratch[0..blen], u64(iac_codes[iac_i]), u64(iac_lens[iac_i]))
        if c.ins_nb > 0 {
            BrBitWAdd(mut tbw, mut scratch[0..blen], u64(c.ins_extra), u64(c.ins_nb))
        }
        if c.copy_nb > 0 {
            BrBitWAdd(mut tbw, mut scratch[0..blen], u64(c.copy_extra), u64(c.copy_nb))
        }
        ins_end := lp + int(c.ins_len)
        for lp < ins_end {
            b := int(lit_buf[lp])
            BrBitWAdd(mut tbw, mut scratch[0..blen], u64(lit_codes[b]), u64(lit_lens[b]))
            lp += 1
        }
        if c.has_dist {
            di := int(c.dcode)
            BrBitWAdd(mut tbw, mut scratch[0..blen], u64(dist_codes[di]), u64(dist_lens[di]))
            if c.dnb > 0 {
                BrBitWAdd(mut tbw, mut scratch[0..blen], u64(c.dextra), u64(c.dnb))
            }
        }
    }
    if !tbw.full && tbw.pos + (if tbw.cnt > 0 { 1 } else { 0 }) < blen {
        if bw.pos + tbw.pos > out.Len() {
            bw.full = true
            return
        }
        (mut out[bw.pos..bw.pos + tbw.pos]).CopyFrom(scratch[0..tbw.pos])
        bw.pos += tbw.pos
        bw.acc = tbw.acc
        bw.cnt = tbw.cnt
        return
    }
    // Not smaller than raw: restore distance ring buffer and emit uncompressed meta-block.
    *ds = saved_ds
    BrWriteUncompMetaBlock(bw, out, src[start..end])
    if is_last {
        BrWriteEmptyLast(bw, out)
    }
}

/// Compresses data into one RFC 7932 Brotli stream at the specified level
/// (<= 0 emits uncompressed meta-blocks only; 1 to 4 enables LZ77 hash-chain
/// matching and Huffman coding). No meta-block expands past its raw form.
///
/// Fails only with OutOfMemory. O(n); allocates the output bound in a and
/// temporary match tables in a sub-arena freed before returning.
export BrotliCompressLevel(a: &Arena, data: []u8, level: int): OutOfMemory![]u8 from a {
    n := data.Len()
    out := try a.Slice[u8](BrotliBound(n))
    var bw := BrBitWNew()
    // WBITS = 16 is encoded as single bit 0.
    BrBitWAdd(mut bw, out, 0, 1)
    if n == 0 {
        BrWriteEmptyLast(mut bw, out)
        BrBitWAlign(mut bw, out)
        return out[0..bw.pos]
    }
    var s := try a.Sub()
    defer s.Free()
    head := try s.Slice[u32](if level <= 0 { 1 } else { BrEncHashSize })
    chain := try s.Slice[u32](if level <= 0 { 1 } else { BrEncBlockMax })
    lit_buf := try s.Slice[u8](if level <= 0 { 1 } else { BrEncBlockMax })
    scratch := try s.Slice[u8](if level <= 0 { 1 } else { BrEncBlockMax + 64 })
    cmds := try s.Slice[BrCmd](if level <= 0 { 1 } else { BrEncMaxCmds })
    var ds := BrDistInit()
    var pos := 0
    for pos < n {
        end := if n - pos > BrEncBlockMax { pos + BrEncBlockMax } else { n }
        is_last := end == n
        BrEmitMetaBlock(
            data,
            pos,
            end,
            0,
            level,
            is_last,
            mut ds,
            head,
            chain,
            lit_buf,
            scratch,
            cmds,
            mut bw,
            out,
        )
        pos = end
    }
    BrBitWAlign(mut bw, out)
    return out[0..bw.pos]
}

/// Compresses data into one RFC 7932 Brotli stream at default level 4. No
/// meta-block expands past its raw form.
///
/// Fails only with OutOfMemory. O(n); allocates as BrotliCompressLevel does.
export BrotliCompress(a: &Arena, data: []u8): OutOfMemory![]u8 from a {
    return try BrotliCompressLevel(a, data, 4)
}
