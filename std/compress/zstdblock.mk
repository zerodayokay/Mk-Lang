// Why: the compressed block is most of a Zstandard decoder, and the part a
// hostile input attacks; it lives apart from the frame and stream logic.
//
// What: ZBlock, which decodes one compressed block of RFC 8878 (section
// 3.1.1.3) for ZstdDecoder (zstd.mk), with ZTabs, ZHuff, ZLiterals, ZSetTable,
// ZCopy and ZSequences (over the bitstream and FSE primitives in zstd_bits.mk).
//
// How: the literals section (raw, RLE, or Huffman coded in one or four
// streams, with a new or the previous table), the sequences section
// (literal length, offset and match length codes under predefined, RLE,
// FSE-described or repeated tables), and the execution of the sequences into
// a window that may have wrapped once. The shape is the zstd reference
// decoder's (lib/decompress: zstd_decompress_block.c, huf_decompress.c,
// fse_decompress.c, bitstream.h): a 64-bit container read backward from the
// end of each stream, decoding tables built per block, the three repeat
// offsets kept across blocks of a frame. Every read is checked against the
// block's bytes and every write against the block's output limit, so a
// hostile block costs O(its size + 128 KiB) and no more memory than the
// decoder took at construction. Part of the zstd decoder (zstd*.mk).

import std.raw

// ZTabs is what a frame's blocks share: the Huffman table (hlog 0 before
// the frame's first one), the three sequence tables with their logs (-1
// before the first, which a repeat mode needs), and the repeat offsets.
// About 16 KiB, inline.
struct ZTabs {
    ht: [2048]u16
    hlog: int
    ll: [512]u64
    of: [512]u64
    ml: [512]u64
    lll: int
    ofl: int
    mll: int
    rep1: int
    rep2: int
    rep3: int
}

// ZNewTabs is the state at a frame's start (RFC 8878 section 3.1.2.5: the
// repeat offsets start at 1, 4 and 8).
ZNewTabs(): ZTabs {
    return ZTabs(lll: -1, ofl: -1, mll: -1, rep1: 1, rep2: 4, rep3: 8, ..zero)
}

// ZResetTabs puts z back to a frame's start without rebuilding the arrays.
ZResetTabs(z: mut ZTabs) {
    z.hlog = 0
    z.lll = -1
    z.ofl = -1
    z.mll = -1
    z.rep1 = 1
    z.rep2 = 4
    z.rep3 = 8
}

// ZHuff reads a Huffman tree description (RFC 8878 section 4.2.1) at
// src[off..end] into z.ht and z.hlog: the weights, direct or FSE coded
// with two interleaved states, then the implied last weight. Returns the
// bytes it took, or -1 when the description is corrupt. As the reference's
// HUF_readStats and Go's readHuff.
ZHuff(z: mut ZTabs, src: []u8, off: int, end: int): int {
    if off >= end {
        return -1
    }
    hdr := int(src[off])
    var i := off + 1
    var w: [256]u8 = [0; 256]
    var count := 0
    if hdr < 128 {
        if i + hdr > end {
            return -1
        }
        var norm: [256]int = [0; 256]
        var lg := 0
        k := ZNorm(src, i, i + hdr, 255, 6, mut norm, mut lg)
        if k < 0 {
            return -1
        }
        var t: [64]u32 = [0; 64]
        if !ZBuild(&norm, 256, lg, mut t) {
            return -1
        }
        var b := Zero[ZBits]()
        if !ZBitsInit(mut b, src, i + k, i + hdr) {
            return -1
        }
        l := Trunc[u64](lg)
        if ZLeft(&b) < 2 * lg {
            return -1
        }
        var s1 := Trunc[int](ZRead(mut b, l))
        var s2 := Trunc[int](ZRead(mut b, l))
        for {
            if !ZReload(mut b, src) {
                return -1
            }
            e1 := t[s1]
            n1 := Trunc[int]((e1 >> 8) & 0xFF)
            if ZLeft(&b) < n1 {
                if count >= 254 {
                    return -1
                }
                w[count] = Trunc[u8](e1)
                w[count + 1] = Trunc[u8](t[s2])
                count += 2
                break
            }
            s1 = Trunc[int](e1 >> 16) + Trunc[int](ZRead(mut b, Trunc[u64](n1)))
            if count >= 255 {
                return -1
            }
            w[count] = Trunc[u8](e1)
            count += 1
            e2 := t[s2]
            n2 := Trunc[int]((e2 >> 8) & 0xFF)
            if ZLeft(&b) < n2 {
                if count >= 254 {
                    return -1
                }
                w[count] = Trunc[u8](e2)
                w[count + 1] = Trunc[u8](t[s1])
                count += 2
                break
            }
            s2 = Trunc[int](e2 >> 16) + Trunc[int](ZRead(mut b, Trunc[u64](n2)))
            if count >= 255 {
                return -1
            }
            w[count] = Trunc[u8](e2)
            count += 1
        }
        i += hdr
    } else {
        count = hdr - 127
        nbytes := (count + 1) / 2
        if i + nbytes > end {
            return -1
        }
        for j in 0..nbytes {
            x := src[i + j]
            w[2 * j] = x >> 4
            w[2 * j + 1] = x & 15
        }
        i += nbytes
    }
    var rank: [13]int = [0; 13]
    var total := 0
    for j in 0..count {
        wj := int(w[j])
        if wj > 12 {
            return -1
        }
        rank[wj] += 1
        if wj > 0 {
            total += 1 << (wj - 1)
        }
    }
    if total == 0 {
        return -1
    }
    tb := 64 - raw.Clz64(Trunc[u64](total))
    if tb > 11 {
        return -1
    }
    left := (1 << tb) - total
    if left == 0 {
        return -1
    }
    hb := 63 - raw.Clz64(Trunc[u64](left))
    if 1 << hb != left || count >= 256 {
        return -1
    }
    w[count] = Trunc[u8](hb + 1)
    count += 1
    rank[hb + 1] += 1
    if rank[1] < 2 || rank[1] & 1 != 0 {
        return -1
    }
    var next := 0
    for k in 0..tb {
        cur := next
        next += rank[k + 1] << k
        rank[k + 1] = cur
    }
    for j in 0..count {
        wj := int(w[j])
        if wj == 0 {
            continue
        }
        n := 1 << (wj - 1)
        v := Trunc[u16]((j << 8) | (tb + 1 - wj))
        st := rank[wj]
        (mut z.ht[st..st + n]).Fill(v)
        rank[wj] = st + n
    }
    z.hlog = tb
    return i - off
}

// ZHuffStream decodes the Huffman stream src[s..e] into all of out with
// the table ht of log hlog. False unless the stream holds exactly
// out.Len() symbols.
ZHuffStream(ht: &[2048]u16, hlog: int, src: []u8, s: int, e: int, out: mut []u8): bool {
    var b := Zero[ZBits]()
    if !ZBitsInit(mut b, src, s, e) {
        return false
    }
    return ZHuffRun(mut b, ht, Trunc[u64](hlog), src, out, 0)
}

// ZHuffRun decodes out[i..] from the stream b with the table ht of log lg:
// four symbols per refill while four remain, then one per refill. False
// unless the stream then ends exactly at its first bit.
ZHuffRun(b: mut ZBits, ht: &[2048]u16, lg: u64, src: []u8, out: mut []u8, i0: int): bool {
    n := out.Len()
    var i := i0
    for n - i >= 4 {
        if !ZReload(b, src) {
            return false
        }
        v0 := ht[Trunc[int](ZLook(&b, lg))]
        b.used += u64(v0 & 0xFF)
        v1 := ht[Trunc[int](ZLook(&b, lg))]
        b.used += u64(v1 & 0xFF)
        v2 := ht[Trunc[int](ZLook(&b, lg))]
        b.used += u64(v2 & 0xFF)
        v3 := ht[Trunc[int](ZLook(&b, lg))]
        b.used += u64(v3 & 0xFF)
        o := mut out[i..i + 4]
        o[0] = Trunc[u8](v0 >> 8)
        o[1] = Trunc[u8](v1 >> 8)
        o[2] = Trunc[u8](v2 >> 8)
        o[3] = Trunc[u8](v3 >> 8)
        i += 4
    }
    for i < n {
        if !ZReload(b, src) {
            return false
        }
        v := ht[Trunc[int](ZLook(&b, lg))]
        b.used += u64(v & 0xFF)
        out[i] = Trunc[u8](v >> 8)
        i += 1
    }
    return ZReload(b, src) && ZDone(&b)
}

// ZHuff4Step decodes the next four symbols of b into o (refilled first);
// false after an overrun.
ZHuff4Step(b: mut ZBits, ht: &[2048]u16, lg: u64, src: []u8, o: mut []u8): bool {
    if !ZReload(b, src) {
        return false
    }
    v0 := ht[Trunc[int](ZLook(&b, lg))]
    b.used += u64(v0 & 0xFF)
    v1 := ht[Trunc[int](ZLook(&b, lg))]
    b.used += u64(v1 & 0xFF)
    v2 := ht[Trunc[int](ZLook(&b, lg))]
    b.used += u64(v2 & 0xFF)
    v3 := ht[Trunc[int](ZLook(&b, lg))]
    b.used += u64(v3 & 0xFF)
    o[0] = Trunc[u8](v0 >> 8)
    o[1] = Trunc[u8](v1 >> 8)
    o[2] = Trunc[u8](v2 >> 8)
    o[3] = Trunc[u8](v3 >> 8)
    return true
}

// ZHuff4 decodes four Huffman streams, src[a..e1], src[e1..e2],
// src[e2..e3] and src[e3..end], into lit[0..seg], lit[seg..2 seg],
// lit[2 seg..3 seg] and lit[3 seg..regen] with the table ht of log hlog,
// interleaved as the reference's HUF_decompress4X1 does: one loop takes
// four symbols from each stream per refill while the shortest stream (the
// last, regen - 3 seg symbols) has four left, so the four bit containers
// are independent chains; then each stream's rest as ZHuffStream. Each
// stream takes exactly the steps ZHuffStream would, so the output and the
// verdict are the same; false unless every stream holds exactly its
// symbols.
ZHuff4(
    ht: &[2048]u16,
    hlog: int,
    src: []u8,
    a: int,
    e1: int,
    e2: int,
    e3: int,
    end: int,
    lit: mut []u8,
    seg: int,
    regen: int,
): bool {
    var b0 := Zero[ZBits]()
    var b1 := Zero[ZBits]()
    var b2 := Zero[ZBits]()
    var b3 := Zero[ZBits]()
    if !ZBitsInit(mut b0, src, a, e1) || !ZBitsInit(
        mut b1,
        src,
        e1,
        e2,
    ) || !ZBitsInit(mut b2, src, e2, e3) || !ZBitsInit(
        mut b3,
        src,
        e3,
        end,
    ) {
        return false
    }
    lg := Trunc[u64](hlog)
    n3 := regen - 3 * seg
    s2 := 2 * seg
    s3 := 3 * seg
    var i := 0
    for n3 - i >= 4 {
        if !ZHuff4Step(mut b0, ht, lg, src, mut lit[i..i + 4]) || !ZHuff4Step(
            mut b1,
            ht,
            lg,
            src,
            mut lit[seg + i..seg + i + 4],
        ) || !ZHuff4Step(
            mut b2,
            ht,
            lg,
            src,
            mut lit[s2 + i..s2 + i + 4],
        ) || !ZHuff4Step(mut b3, ht, lg, src, mut lit[s3 + i..s3 + i + 4]) {
            return false
        }
        i += 4
    }
    return ZHuffRun(mut b0, ht, lg, src, mut lit[0..seg], i) && ZHuffRun(
        mut b1,
        ht,
        lg,
        src,
        mut lit[seg..s2],
        i,
    ) && ZHuffRun(mut b2, ht, lg, src, mut lit[s2..s3], i) && ZHuffRun(
        mut b3,
        ht,
        lg,
        src,
        mut lit[s3..regen],
        i,
    )
}

// ZLiterals decodes the literals section at src[i..e] into lit and
// returns the section's end, with the literal count in n; -1 when it is
// corrupt or regenerates more than bmax bytes.
ZLiterals(z: mut ZTabs, src: []u8, i: int, e: int, lit: mut []u8, bmax: int, n: mut int): int {
    if i >= e {
        return -1
    }
    b0 := int(src[i])
    kind := b0 & 3
    sf := (b0 >> 2) & 3
    if kind < 2 {
        var size := 0
        var j := i
        if sf & 1 == 0 {
            size = b0 >> 3
            j = i + 1
        } else if sf == 1 {
            if i + 2 > e {
                return -1
            }
            size = (b0 >> 4) + (int(src[i + 1]) << 4)
            j = i + 2
        } else {
            if i + 3 > e {
                return -1
            }
            size = (b0 >> 4) + (int(src[i + 1]) << 4) + (int(src[i + 2]) << 12)
            j = i + 3
        }
        if size > bmax {
            return -1
        }
        *n = size
        if kind == 0 {
            if j + size > e {
                return -1
            }
            (mut lit[0..size]).CopyFrom(src[j..j + size])
            return j + size
        }
        if j >= e {
            return -1
        }
        (mut lit[0..size]).Fill(src[j])
        return j + 1
    }
    var regen := 0
    var comp := 0
    var j := i
    if sf < 2 {
        if i + 3 > e {
            return -1
        }
        regen = (b0 >> 4) | ((int(src[i + 1]) & 0x3F) << 4)
        comp = (int(src[i + 1]) >> 6) | (int(src[i + 2]) << 2)
        j = i + 3
    } else if sf == 2 {
        if i + 4 > e {
            return -1
        }
        regen = (b0 >> 4) | (int(src[i + 1]) << 4) | ((int(src[i + 2]) & 3) << 12)
        comp = (int(src[i + 2]) >> 2) | (int(src[i + 3]) << 6)
        j = i + 4
    } else {
        if i + 5 > e {
            return -1
        }
        regen = (b0 >> 4) | (int(src[i + 1]) << 4) | ((int(src[i + 2]) & 0x3F) << 12)
        comp = (int(src[i + 2]) >> 6) | (int(src[i + 3]) << 2) | (int(src[i + 4]) << 10)
        j = i + 5
    }
    if regen > bmax || j + comp > e {
        return -1
    }
    end := j + comp
    var s := j
    if kind == 2 {
        k := ZHuff(z, src, j, end)
        if k < 0 {
            return -1
        }
        s = j + k
    } else if z.hlog == 0 {
        // Treeless literals with no table earlier in the frame.
        return -1
    }
    *n = regen
    if sf == 0 {
        if !ZHuffStream(&z.ht, z.hlog, src, s, end, mut lit[0..regen]) {
            return -1
        }
        return end
    }
    // Four streams after a jump table of three 2-byte sizes (RFC 8878
    // section 3.1.1.3.1.6); each regenerates (regen + 3) / 4 bytes, the
    // last what is left.
    if end - s < 6 {
        return -1
    }
    seg := (regen + 3) / 4
    if regen < 3 * seg {
        return -1
    }
    l1 := int(src[s]) | (int(src[s + 1]) << 8)
    l2 := int(src[s + 2]) | (int(src[s + 3]) << 8)
    l3 := int(src[s + 4]) | (int(src[s + 5]) << 8)
    a := s + 6
    if l1 + l2 + l3 > end - a {
        return -1
    }
    if !ZHuff4(&z.ht, z.hlog, src, a, a + l1, a + l1 + l2, a + l1 + l2 + l3, end, lit, seg, regen) {
        return -1
    }
    return end
}

// ZSetTable sets the sequence table of kind for mode m (RFC 8878 section
// 3.1.1.3.2.1: 0 predefined, 1 RLE, 2 FSE described at src[i..e], 3 the
// previous block's) into t with its log in lg, and returns the position
// after its description; -1 when it is corrupt.
ZSetTable(kind: int, m: int, src: []u8, i: int, e: int, t: mut [512]u64, lg: mut int): int {
    max_sym := if kind == ZKLl { 35 } else if kind == ZKMl { 52 } else { 31 }
    if m == 0 {
        n := if kind == ZKOf { 32 } else { 64 }
        for u in 0..n {
            t[u] = if kind == ZKLl { ZLlDef[u] } else if kind == ZKMl { ZMlDef[u] } else { ZOfDef[u] }
        }
        *lg = if kind == ZKOf { 5 } else { 6 }
        return i
    }
    if m == 1 {
        if i >= e {
            return -1
        }
        sym := int(src[i])
        if sym > max_sym {
            return -1
        }
        t[0] = ZSeqEntry(kind, sym, 0, 0)
        *lg = 0
        return i + 1
    }
    if m == 2 {
        var norm: [256]int = [0; 256]
        var l := 0
        max_log := if kind == ZKOf { 8 } else { 9 }
        k := ZNorm(src, i, e, max_sym, max_log, mut norm, mut l)
        if k < 0 {
            return -1
        }
        var ft: [512]u32 = [0; 512]
        if !ZBuild(&norm, max_sym + 1, l, mut ft) {
            return -1
        }
        ZSeqTable(kind, &ft, l, t)
        *lg = l
        return i + k
    }
    if *lg < 0 {
        return -1
    }
    return i
}

// ZCopy copies w[from..from + n] to w[to..to + n] front to back, as a
// match copy must: right when from >= to, or when to - from >= 8 (8 bytes
// a step), and for 0 < to - from < 8 by repeating the period until it is
// at least 8.
ZCopy(w: mut []u8, from: int, to: int, n: int) {
    var i := 0
    var f := from
    if f < to && to - f < 8 {
        d := to - f
        p := d * ((8 + d - 1) / d)
        k := if p > n { n } else { p }
        for i < k {
            w[to + i] = w[f + i]
            i += 1
        }
        f = to - p
    }
    for n - i >= 8 {
        x := Le64(w[..], f + i)
        PutLe64(w, to + i, x)
        i += 8
    }
    for i < n {
        w[to + i] = w[f + i]
        i += 1
    }
}

// ZBlock decodes the compressed block src[s..e] into w at op and returns
// the output's new end, or -1 when the block is corrupt. hist is the
// history before op a match may reach (at most the window), old the end
// of the window's previous segment when it has wrapped (0 when not), bmax
// the block's largest output. lit is scratch of at least bmax bytes.
// O(e - s + output); allocates nothing.
ZBlock(
    z: mut ZTabs,
    src: []u8,
    s: int,
    e: int,
    lit: mut []u8,
    w: mut []u8,
    op: int,
    hist: int,
    old: int,
    bmax: int,
): int {
    var nlit := 0
    var i := ZLiterals(z, src, s, e, lit, bmax, mut nlit)
    if i < 0 || i >= e {
        return -1
    }
    b0 := int(src[i])
    i += 1
    var nseq := 0
    if b0 < 128 {
        nseq = b0
    } else if b0 < 255 {
        if i >= e {
            return -1
        }
        nseq = ((b0 - 128) << 8) + int(src[i])
        i += 1
    } else {
        if i + 1 >= e {
            return -1
        }
        nseq = int(src[i]) + (int(src[i + 1]) << 8) + 0x7F00
        i += 2
    }
    if nseq == 0 {
        // No sequences, in any of the three forms: the section ends here.
        if i != e {
            return -1
        }
        (mut w[op..op + nlit]).CopyFrom(lit[0..nlit])
        return op + nlit
    }
    if i >= e {
        return -1
    }
    m := int(src[i])
    i += 1
    if m & 3 != 0 {
        return -1
    }
    i = ZSetTable(ZKLl, m >> 6, src, i, e, mut z.ll, mut z.lll)
    if i < 0 {
        return -1
    }
    i = ZSetTable(ZKOf, (m >> 4) & 3, src, i, e, mut z.of, mut z.ofl)
    if i < 0 {
        return -1
    }
    i = ZSetTable(ZKMl, (m >> 2) & 3, src, i, e, mut z.ml, mut z.mll)
    if i < 0 {
        return -1
    }
    q := ZSequences(z, src, i, e, nseq, lit[0..nlit], w, op, hist, old, bmax)
    return q
}

// ZSequences decodes and executes the nseq sequences of the bitstream
// src[i..e] with z's tables, copying literals from lit and matches from w
// (reaching into its old segment, which ends at old, when the window has
// wrapped), and then the literals left; returns the output's end, or -1.
ZSequences(
    z: mut ZTabs,
    src: []u8,
    i: int,
    e: int,
    nseq: int,
    lit: []u8,
    w: mut []u8,
    op: int,
    hist: int,
    old: int,
    bmax: int,
): int {
    var b := Zero[ZBits]()
    if !ZBitsInit(mut b, src, i, e) {
        return -1
    }
    ll := &z.ll
    of := &z.of
    ml := &z.ml
    var sl := Trunc[int](ZRead(mut b, Trunc[u64](z.lll)))
    var so := Trunc[int](ZRead(mut b, Trunc[u64](z.ofl)))
    var sm := Trunc[int](ZRead(mut b, Trunc[u64](z.mll)))
    var r1 := z.rep1
    var r2 := z.rep2
    var r3 := z.rep3
    lend := lit.Len()
    limit := op + bmax
    var lp := 0
    var q := op
    for k in 0..nseq {
        if !ZReload(mut b, src) {
            return -1
        }
        eo := of[so]
        em := ml[sm]
        el := ll[sl]
        ofa := (eo >> 32) & 0xFF
        ofv := (eo & 0xFFFFFFFF) + ZRead(mut b, ofa)
        if ofa > 16 {
            if !ZReload(mut b, src) {
                return -1
            }
        }
        mlv := (em & 0xFFFFFFFF) + ZRead(mut b, (em >> 32) & 0xFF)
        llv := (el & 0xFFFFFFFF) + ZRead(mut b, (el >> 32) & 0xFF)
        var off := 0
        if ofa > 1 {
            off = Trunc[int](ofv) - 3
            r3 = r2
            r2 = r1
            r1 = off
        } else {
            var v := Trunc[int](ofv)
            if llv == 0 {
                v += 1
            }
            if v == 1 {
                off = r1
            } else if v == 2 {
                off = r2
                r2 = r1
                r1 = off
            } else if v == 3 {
                off = r3
                r3 = r2
                r2 = r1
                r1 = off
            } else {
                off = r1 - 1
                r3 = r2
                r2 = r1
                r1 = off
            }
        }
        if k + 1 < nseq {
            if !ZReload(mut b, src) {
                return -1
            }
            sl = Trunc[int](el >> 48) + Trunc[int](ZRead(mut b, (el >> 40) & 0xFF))
            sm = Trunc[int](em >> 48) + Trunc[int](ZRead(mut b, (em >> 40) & 0xFF))
            so = Trunc[int](eo >> 48) + Trunc[int](ZRead(mut b, (eo >> 40) & 0xFF))
        }
        nl := Trunc[int](llv)
        nm := Trunc[int](mlv)
        if nl > lend - lp || nm > limit - q - nl {
            return -1
        }
        (mut w[q..q + nl]).CopyFrom(lit[lp..lp + nl])
        q += nl
        lp += nl
        if off <= 0 || off > hist + (q - op) {
            return -1
        }
        if off <= q {
            ZCopy(w, q - off, q, nm)
        } else {
            // The match starts in the old segment and may run on into this
            // one, which starts at 0 (zstd.mk keeps the old segment's last
            // hist bytes intact while this one is written).
            from := old - (off - q)
            k1 := if nm > off - q { off - q } else { nm }
            ZCopy(w, from, q, k1)
            if nm > k1 {
                ZCopy(w, 0, q + k1, nm - k1)
            }
        }
        q += nm
    }
    rest := lend - lp
    if rest > limit - q {
        return -1
    }
    (mut w[q..q + rest]).CopyFrom(lit[lp..lend])
    q += rest
    if !ZReload(mut b, src) || !ZDone(&b) {
        return -1
    }
    z.rep1 = r1
    z.rep2 = r2
    z.rep3 = r3
    return q
}
