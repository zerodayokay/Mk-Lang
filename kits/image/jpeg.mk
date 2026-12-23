// Why: decode baseline (SOF0) and progressive (SOF2) JPEG images in pure safe
// Mk with bounded dimensions, memory usage, work, restart intervals, and integer
// IDCT.
//
// What: DecodeJpeg (using Limits and std.image types).
//
// How: the blocks of every scan are counted before it is decoded, because a scan
// without data goes through as many as a full one. Then: marker scanner, canonical Huffman tables with 8-bit fast LUT, unified
// SOF0/SOF2 MCU & progressive scan decoder, IJG-scaled 8x8 integer IDCT, chroma
// upsampling, and clamped YCbCr/Gray/CMYK to RGB output.

import std.image

const ZigZag: [64]int = [
    0, 1, 8, 16, 9, 2, 3, 10,
    17, 24, 32, 25, 18, 11, 4, 5,
    12, 19, 26, 33, 40, 48, 41, 34,
    27, 20, 13, 6, 7, 14, 21, 28,
    35, 42, 49, 56, 57, 50, 43, 36,
    29, 22, 15, 23, 30, 37, 44, 51,
    58, 59, 52, 45, 38, 31, 39, 46,
    53, 60, 61, 54, 47, 55, 62, 63,
]

struct HuffTable {
    defined: bool
    lut_sym: [256]u8
    lut_len: [256]u8
    mincode: [17]i32
    maxcode: [17]i32
    valptr: [17]i32
    vals: [256]u8
}

EmptyHuffTable(): HuffTable {
    return HuffTable(maxcode: [-1; 17], ..zero)
}

BuildHuffTable(counts: []u8, symbols: []u8): HuffTable {
    var t := EmptyHuffTable()
    t.defined = true
    for i in 0..symbols.Len() {
        t.vals[i] = symbols[i]
    }
    var code: i32 = 0
    var p: i32 = 0
    for bits in 1..17 {
        cnt := i32(counts[bits - 1])
        if cnt > 0 {
            t.valptr[bits] = p
            t.mincode[bits] = code
            if bits <= 8 {
                for j in 0..cnt {
                    sym := symbols[Cast[int](p + j)]
                    c := code + j
                    shift := 8 - bits
                    base := Cast[int](c << Trunc[u32](shift))
                    fill := 1 << shift
                    for k in 0..fill {
                        idx := base + k
                        if idx < 256 {
                            t.lut_sym[idx] = sym
                            t.lut_len[idx] = Trunc[u8](bits)
                        }
                    }
                }
            }
            p += cnt
            code += cnt
            t.maxcode[bits] = code - 1
        } else {
            t.maxcode[bits] = -1
        }
        code <<= 1
    }
    return t
}

view struct JpegBits {
    data: []u8
    pos: int
    buf: u32
    nbits: int
    marker: u8
    eof: bool
}

NewJpegBits(data: []u8, pos: int): JpegBits from data {
    return JpegBits(data, pos, ..zero)
}

JpegBits.Fill(mut self, need: int) {
    for self.nbits < need && self.nbits <= 24 {
        if self.eof || self.marker != 0 {
            break
        }
        if self.pos >= self.data.Len() {
            self.eof = true
            break
        }
        b := self.data[self.pos]
        if b == 0xFF {
            if self.pos + 1 >= self.data.Len() {
                self.eof = true
                break
            }
            nxt := self.data[self.pos + 1]
            if nxt == 0x00 {
                self.pos += 2
                self.buf = (self.buf << 8) | 0xFF
                self.nbits += 8
                continue
            }
            // Skip duplicate fill 0xFF bytes per ITU-T.81 B.1.1.2.
            if nxt == 0xFF {
                self.pos += 1
                continue
            }
            self.marker = nxt
            break
        }
        self.pos += 1
        self.buf = (self.buf << 8) | u32(b)
        self.nbits += 8
    }
}

JpegBits.ReadBits(mut self, n: int): image.Error!i32 {
    if n == 0 {
        return 0
    }
    if n > 16 {
        fail image.Invalid(why: image.Why.BadImage)
    }
    self.Fill(n)
    if self.nbits < n {
        // A whole scan has all its bits before the next marker. With zeros for
        // the missing ones, a scan without data would cost a code and a number
        // for every pixel, and no byte of the file would pay for them.
        fail image.Invalid(why: image.Why.Truncated)
    }
    shift := self.nbits - n
    mask := (u32(1) << Trunc[u32](n)) - 1
    out := (self.buf >> Trunc[u32](shift)) & mask
    self.nbits = shift
    self.buf &= (u32(1) << Trunc[u32](shift)) - 1
    return Trunc[i32](out)
}

JpegBits.DecodeHuff(mut self, t: &HuffTable): image.Error!int {
    if !t.defined {
        fail image.Invalid(why: image.Why.BadImage)
    }
    self.Fill(16)
    if self.nbits >= 8 {
        top8 := (self.buf >> Trunc[u32](self.nbits - 8)) & 0xFF
        blen := Cast[int](t.lut_len[top8])
        if blen > 0 {
            self.nbits -= blen
            self.buf &= (u32(1) << Trunc[u32](self.nbits)) - 1
            return Cast[int](t.lut_sym[top8])
        }
    }
    var code: i32 = 0
    for bits in 1..17 {
        bit := try self.ReadBits(1)
        code = (code << 1) | bit
        if t.maxcode[bits] >= 0 && code <= t.maxcode[bits] {
            idx := Cast[int](t.valptr[bits] + (code - t.mincode[bits]))
            if idx < 0 || idx >= 256 {
                fail image.Invalid(why: image.Why.BadImage)
            }
            return Cast[int](t.vals[idx])
        }
    }
    fail image.Invalid(why: image.Why.BadImage)
}

ReceiveExtend(bits: mut JpegBits, s: int): image.Error!i32 {
    if s == 0 {
        return 0
    }
    if s > 15 {
        fail image.Invalid(why: image.Why.BadImage)
    }
    v := try bits.ReadBits(s)
    half := i32(1) << Trunc[u32](s - 1)
    if v < half {
        return v + ((-1) << Trunc[u32](s)) + 1
    }
    return v
}

struct JpegComp {
    id: u8
    h: int
    v: int
    qt: int
    bx: int
    by: int
    off: int
    dc_pred: i32
}

struct ScanCompSpec {
    comp_idx: int
    dc_tab: int
    ac_tab: int
}

struct JpegFrame {
    width: int
    height: int
    ncomp: int
    is_prog: bool
    has_sof: bool
    max_h: int
    max_v: int
    mcu_cols: int
    mcu_rows: int
    restart_interval: int
    adobe_transform: int
    has_adobe: bool
    // The blocks that further scans may still go through.
    visits_left: i64
    qts: [4][64]i32
    qt_defined: [4]bool
    dc_huff: [4]HuffTable
    ac_huff: [4]HuffTable
    comps: [4]JpegComp
}

NewJpegFrame(): JpegFrame {
    zero_c := JpegComp(h: 1, v: 1, ..zero)
    zero_h := EmptyHuffTable()
    return JpegFrame(
        max_h: 1,
        max_v: 1,
        adobe_transform: -1,
        dc_huff: [zero_h; 4],
        ac_huff: [zero_h; 4],
        comps: [zero_c; 4],
        ..zero
    )
}

/// DecodeJpeg decodes a baseline (SOF0) or progressive (SOF2) JPEG bitstream under
/// limits. O(bytes + pixels + blocks visited by the scans), and fails with
/// std.image.TooLarge before a scan that would pass limits.max_block_visits.
/// A scan whose data end before its last block fails with
/// std.image.Invalid(Why.Truncated), at a marker as at the end of the file.
export DecodeJpeg(a: &Arena, data: []u8, limits: Limits): image.Error!image.Image from a {
    if data.Len() < 4 || data[0] != 0xFF || data[1] != 0xD8 {
        fail image.Invalid(why: image.Why.BadSignature)
    }
    var fr := NewJpegFrame()
    fr.visits_left = i64(if limits.max_block_visits > 0 {
        limits.max_block_visits
    } else {
        DefaultMaxBlockVisits
    })
    var coeffs := try a.Slice[i16](0)
    var eob_run: i32 = 0
    var pos := 2

    for pos < data.Len() {
        // Seek next 0xFF marker byte.
        for pos < data.Len() && data[pos] != 0xFF {
            pos += 1
        }
        for pos < data.Len() && data[pos] == 0xFF {
            pos += 1
        }
        if pos >= data.Len() {
            break
        }
        marker := data[pos]
        pos += 1

        if marker == 0x00 || (marker >= 0xD0 && marker <= 0xD7) || marker == 0x01 || marker == 0xD8 {
            continue
        }
        if marker == 0xD9 {
            break
        }
        seg_len := try ReadU16BE(data, pos)
        if seg_len < 2 || pos + seg_len > data.Len() {
            fail image.Invalid(why: image.Why.Truncated)
        }
        seg := data[pos + 2..pos + seg_len]
        pos += seg_len

        if marker == 0xDB {
            try ParseDqt(seg, mut fr)
        } else if marker == 0xC4 {
            try ParseDht(seg, mut fr)
        } else if marker == 0xDD {
            if seg.Len() != 2 {
                fail image.Invalid(why: image.Why.BadHeader)
            }
            fr.restart_interval = try ReadU16BE(seg, 0)
        } else if marker == 0xEE {
            if seg.Len() >= 12 && MatchesMagic(seg, "Adobe") {
                fr.has_adobe = true
                fr.adobe_transform = Cast[int](seg[11])
            }
        } else if marker == 0xC0 || marker == 0xC2 {
            if fr.has_sof {
                fail image.Invalid(why: image.Why.BadHeader)
            }
            fr.is_prog = marker == 0xC2
            coeffs = try ParseSof(a, seg, limits, mut fr)
        } else if marker >= 0xC1 && marker <= 0xCF && marker != 0xC4 && marker != 0xC8 && marker != 0xCC {
            fail image.Unsupported
        } else if marker == 0xDA {
            if !fr.has_sof {
                fail image.Invalid(why: image.Why.BadHeader)
            }
            pos = try DecodeScan(seg, data, pos, mut fr, coeffs, mut eob_run)
        }
    }

    if !fr.has_sof || coeffs.Len() == 0 {
        fail image.Invalid(why: image.Why.BadHeader)
    }
    return try RenderJpeg(a, &fr, coeffs[..], limits)
}

ParseDqt(seg: []u8, fr: mut JpegFrame): image.Error!void {
    var i := 0
    for i < seg.Len() {
        info := seg[i]
        i += 1
        pq := info >> 4
        tq := Cast[int](info & 0x0F)
        if pq > 1 || tq >= 4 {
            fail image.Invalid(why: image.Why.BadHeader)
        }
        need := if pq == 0 { 64 } else { 128 }
        if i + need > seg.Len() {
            fail image.Invalid(why: image.Why.Truncated)
        }
        for k in 0..64 {
            val := if pq == 0 {
                i32(seg[i + k])
            } else {
                Trunc[i32](try ReadU16BE(seg, i + k * 2))
            }
            if val <= 0 {
                fail image.Invalid(why: image.Why.BadHeader)
            }
            fr.qts[tq][ZigZag[k]] = val
        }
        fr.qt_defined[tq] = true
        i += need
    }
}

ParseDht(seg: []u8, fr: mut JpegFrame): image.Error!void {
    var i := 0
    for i < seg.Len() {
        info := seg[i]
        i += 1
        tc := info >> 4
        th := Cast[int](info & 0x0F)
        if tc > 1 || th >= 4 || i + 16 > seg.Len() {
            fail image.Invalid(why: image.Why.BadHeader)
        }
        counts := seg[i..i + 16]
        i += 16
        var total := 0
        for c in counts {
            total += Cast[int](c)
        }
        if total > 256 || i + total > seg.Len() {
            fail image.Invalid(why: image.Why.BadHeader)
        }
        syms := seg[i..i + total]
        i += total
        tab := BuildHuffTable(counts, syms)
        if tc == 0 {
            fr.dc_huff[th] = tab
        } else {
            fr.ac_huff[th] = tab
        }
    }
}

ParseSof(a: &Arena, seg: []u8, limits: Limits, fr: mut JpegFrame): image.Error!mut []i16 from a {
    if seg.Len() < 6 {
        fail image.Invalid(why: image.Why.BadHeader)
    }
    prec := seg[0]
    if prec != 8 {
        fail image.Unsupported
    }
    h := try ReadU16BE(seg, 1)
    w := try ReadU16BE(seg, 3)
    nc := Cast[int](seg[5])
    if nc != 1 && nc != 3 && nc != 4 {
        fail image.Unsupported
    }
    out_bpp := if nc == 1 { 1 } else { 3 }
    _ = try CheckImageDims(w, h, out_bpp, limits)
    if seg.Len() != 6 + nc * 3 {
        fail image.Invalid(why: image.Why.BadHeader)
    }

    fr.width = w
    fr.height = h
    fr.ncomp = nc
    fr.has_sof = true
    var max_h := 1
    var max_v := 1
    for i in 0..nc {
        cid := seg[6 + i * 3]
        hv := seg[6 + i * 3 + 1]
        qt := Cast[int](seg[6 + i * 3 + 2])
        hs := Cast[int](hv >> 4)
        vs := Cast[int](hv & 0x0F)
        if hs <= 0 || hs > 4 || vs <= 0 || vs > 4 || qt >= 4 {
            fail image.Invalid(why: image.Why.BadHeader)
        }
        if hs > max_h {
            max_h = hs
        }
        if vs > max_v {
            max_v = vs
        }
        fr.comps[i].id = cid
        fr.comps[i].h = hs
        fr.comps[i].v = vs
        fr.comps[i].qt = qt
    }
    fr.max_h = max_h
    fr.max_v = max_v
    fr.mcu_cols = (w + max_h * 8 - 1) / (max_h * 8)
    fr.mcu_rows = (h + max_v * 8 - 1) / (max_v * 8)

    var total_blocks: i64 = 0
    for i in 0..nc {
        bx := fr.mcu_cols * fr.comps[i].h
        by := fr.mcu_rows * fr.comps[i].v
        fr.comps[i].bx = bx
        fr.comps[i].by = by
        if i64(bx) * i64(by) > 64_000_000 {
            fail image.TooLarge
        }
        fr.comps[i].off = Trunc[int](total_blocks * 64)
        total_blocks += i64(bx) * i64(by)
    }
    // Enforce memory cap against decoded coefficient buffer as well.
    coeff_bytes := total_blocks * 64 * 2
    max_coeff := i64(MathMaxCoeff(limits.max_bytes))
    if limits.max_bytes > 0 && coeff_bytes > max_coeff {
        fail image.TooLarge
    }
    buf := try a.Slice[i16](Trunc[int](total_blocks * 64))
    return buf
}

MathMaxCoeff(max_bytes: int): int {
    // Allow progressive/4:4:4 coefficients up to max(max_bytes * 2, 1 MiB) when max_bytes is tiny,
    // while strictly rejecting excessive allocations above 4x max_bytes.
    if max_bytes <= 0 {
        return 268435456
    }
    if max_bytes > 500_000_000 {
        return 2_000_000_000
    }
    return max_bytes * 4
}

DecodeScan(
    seg: []u8,
    data: []u8,
    pos: int,
    fr: mut JpegFrame,
    coeffs: mut []i16,
    eob_run: mut i32,
): image.Error!int {
    if seg.Len() < 1 {
        fail image.Invalid(why: image.Why.BadHeader)
    }
    ns := Cast[int](seg[0])
    if ns <= 0 || ns > fr.ncomp || ns > 4 || seg.Len() != 4 + ns * 2 {
        fail image.Invalid(why: image.Why.BadHeader)
    }
    var specs: [4]ScanCompSpec = Zero()
    for i in 0..ns {
        cid := seg[1 + i * 2]
        tabs := seg[2 + i * 2]
        var cidx := -1
        for k in 0..fr.ncomp {
            if fr.comps[k].id == cid {
                cidx = k
                break
            }
        }
        if cidx < 0 {
            fail image.Invalid(why: image.Why.BadHeader)
        }
        dc := Cast[int](tabs >> 4)
        ac := Cast[int](tabs & 0x0F)
        if dc >= 4 || ac >= 4 {
            fail image.Invalid(why: image.Why.BadHeader)
        }
        specs[i] = ScanCompSpec(comp_idx: cidx, dc_tab: dc, ac_tab: ac)
        fr.comps[cidx].dc_pred = 0
    }
    ss := Cast[int](seg[1 + ns * 2])
    se := Cast[int](seg[2 + ns * 2])
    ahal := seg[3 + ns * 2]
    ah := Cast[int](ahal >> 4)
    al := Cast[int](ahal & 0x0F)
    if ss > se || se >= 64 || ah > 13 || al > 13 {
        fail image.Invalid(why: image.Why.BadHeader)
    }
    if !fr.is_prog && (ss != 0 || se != 63 || ah != 0 || al != 0) {
        fail image.Invalid(why: image.Why.BadHeader)
    }
    *eob_run = 0

    var bits := NewJpegBits(data, pos)
    var mcu_done := 0
    ri := fr.restart_interval

    if ns == 1 {
        sp := specs[0]
        comp := fr.comps[sp.comp_idx]
        // Non-interleaved scan covers only existing component image blocks.
        c_px_w := (fr.width * comp.h + fr.max_h - 1) / fr.max_h
        c_px_h := (fr.height * comp.v + fr.max_v - 1) / fr.max_v
        nbx := (c_px_w + 7) / 8
        nby := (c_px_h + 7) / 8
        total_mcus := nbx * nby
        try TakeVisits(fr, i64(total_mcus))
        for by in 0..nby {
            for bx in 0..nbx {
                boff := comp.off + (by * comp.bx + bx) * 64
                try DecodeBlock(
                    mut bits,
                    fr,
                    sp,
                    ss,
                    se,
                    ah,
                    al,
                    mut coeffs[boff..boff + 64],
                    eob_run,
                )
                mcu_done += 1
                if ri > 0 && mcu_done % ri == 0 && mcu_done < total_mcus {
                    try SyncRestart(mut bits, fr, eob_run)
                }
            }
        }
    } else {
        total_mcus := fr.mcu_cols * fr.mcu_rows
        var blocks := 0
        for si in 0..ns {
            c := fr.comps[specs[si].comp_idx]
            blocks += c.h * c.v
        }
        try TakeVisits(fr, i64(total_mcus) * i64(blocks))
        for my in 0..fr.mcu_rows {
            for mx in 0..fr.mcu_cols {
                for si in 0..ns {
                    sp := specs[si]
                    c := fr.comps[sp.comp_idx]
                    for vy in 0..c.v {
                        for hx in 0..c.h {
                            bx := mx * c.h + hx
                            by := my * c.v + vy
                            boff := c.off + (by * c.bx + bx) * 64
                            try DecodeBlock(
                                mut bits,
                                fr,
                                sp,
                                ss,
                                se,
                                ah,
                                al,
                                mut coeffs[boff..boff + 64],
                                eob_run,
                            )
                        }
                    }
                }
                mcu_done += 1
                if ri > 0 && mcu_done % ri == 0 && mcu_done < total_mcus {
                    try SyncRestart(mut bits, fr, eob_run)
                }
            }
        }
    }
    return bits.pos
}

// TakeVisits charges the blocks of a scan, before any of them is decoded.
TakeVisits(fr: mut JpegFrame, blocks: i64): image.Error!void {
    if blocks > fr.visits_left {
        fail image.TooLarge
    }
    fr.visits_left -= blocks
}

SyncRestart(bits: mut JpegBits, fr: mut JpegFrame, eob_run: mut i32): image.Error!void {
    if bits.marker == 0 {
        bits.Fill(8)
    }
    if bits.marker >= 0xD0 && bits.marker <= 0xD7 {
        bits.pos += 2
        bits.marker = 0
        bits.buf = 0
        bits.nbits = 0
        for i in 0..4 {
            fr.comps[i].dc_pred = 0
        }
        *eob_run = 0
        return
    }
    // Recover gracefully if aligned to next marker.
    bits.buf = 0
    bits.nbits = 0
    for i in 0..4 {
        fr.comps[i].dc_pred = 0
    }
    *eob_run = 0
}

DecodeBlock(
    bits: mut JpegBits,
    fr: mut JpegFrame,
    sp: ScanCompSpec,
    ss: int,
    se: int,
    ah: int,
    al: int,
    blk: mut []i16,
    eob_run: mut i32,
): image.Error!void {
    if !fr.is_prog {
        s := try bits.DecodeHuff(&fr.dc_huff[sp.dc_tab])
        diff := try ReceiveExtend(bits, s)
        dc := fr.comps[sp.comp_idx].dc_pred +% diff
        fr.comps[sp.comp_idx].dc_pred = dc
        blk[0] = Trunc[i16](dc)
        var k := 1
        for k < 64 {
            rs := try bits.DecodeHuff(&fr.ac_huff[sp.ac_tab])
            r := rs >> 4
            ac_s := rs & 0x0F
            if ac_s == 0 {
                if r == 15 {
                    k += 16
                    continue
                }
                break
            }
            k += r
            if k >= 64 {
                fail image.Invalid(why: image.Why.BadImage)
            }
            v := try ReceiveExtend(bits, ac_s)
            blk[ZigZag[k]] = Trunc[i16](v)
            k += 1
        }
        return
    }
    // Progressive DC scan.
    if ss == 0 && se == 0 {
        if ah == 0 {
            s := try bits.DecodeHuff(&fr.dc_huff[sp.dc_tab])
            diff := try ReceiveExtend(bits, s)
            dc := fr.comps[sp.comp_idx].dc_pred +% diff
            fr.comps[sp.comp_idx].dc_pred = dc
            blk[0] = Trunc[i16](dc << Trunc[u32](al))
        } else {
            b := try bits.ReadBits(1)
            blk[0] = blk[0] +% Trunc[i16](b << Trunc[u32](al))
        }
        return
    }
    // Progressive AC initial scan.
    if ah == 0 {
        if *eob_run > 0 {
            *eob_run -= 1
            return
        }
        var k := ss
        for k <= se {
            rs := try bits.DecodeHuff(&fr.ac_huff[sp.ac_tab])
            r := rs >> 4
            ac_s := rs & 0x0F
            if ac_s == 0 {
                if r == 15 {
                    k += 16
                    continue
                }
                extra := try bits.ReadBits(r)
                *eob_run = (i32(1) << Trunc[u32](r)) + extra - 1
                break
            }
            k += r
            if k > se {
                fail image.Invalid(why: image.Why.BadImage)
            }
            v := try ReceiveExtend(bits, ac_s)
            blk[ZigZag[k]] = Trunc[i16](v << Trunc[u32](al))
            k += 1
        }
        return
    }
    // Progressive AC successive approximation refinement scan.
    try DecodeAcRefine(bits, &fr.ac_huff[sp.ac_tab], ss, se, al, blk, eob_run)
}

DecodeAcRefine(
    bits: mut JpegBits,
    ac_tab: &HuffTable,
    ss: int,
    se: int,
    al: int,
    blk: mut []i16,
    eob_run: mut i32,
): image.Error!void {
    p1 := i16(1) << Trunc[u16](al)
    var k := ss
    if *eob_run == 0 {
        for k <= se {
            rs := try bits.DecodeHuff(ac_tab)
            var r := rs >> 4
            s := rs & 0x0F
            var new_val: i16 = 0
            if s != 0 {
                if s != 1 {
                    fail image.Invalid(why: image.Why.BadImage)
                }
                sign_bit := try bits.ReadBits(1)
                new_val = if sign_bit != 0 { p1 } else { -p1 }
            } else if r != 15 {
                extra := try bits.ReadBits(r)
                *eob_run = (i32(1) << Trunc[u32](r)) + extra
                break
            }
            for k <= se {
                zi := ZigZag[k]
                c := blk[zi]
                if c != 0 {
                    rb := try bits.ReadBits(1)
                    if rb != 0 {
                        if c > 0 {
                            blk[zi] = c +% p1
                        } else {
                            blk[zi] = c -% p1
                        }
                    }
                    k += 1
                    continue
                }
                if r == 0 {
                    break
                }
                r -= 1
                k += 1
            }
            if s != 0 {
                if k > se {
                    fail image.Invalid(why: image.Why.BadImage)
                }
                blk[ZigZag[k]] = new_val
            }
            k += 1
        }
    }
    if *eob_run > 0 {
        for k <= se {
            zi := ZigZag[k]
            c := blk[zi]
            if c != 0 {
                rb := try bits.ReadBits(1)
                if rb != 0 {
                    if c > 0 {
                        blk[zi] = c +% p1
                    } else {
                        blk[zi] = c -% p1
                    }
                }
            }
            k += 1
        }
        *eob_run -= 1
    }
}

// YccToRgb converts one pixel by the equations of JFIF, in units of 1/65536 and
// rounded to the nearest. The shift rounds down, so the half has to be added to
// the whole sum before it, for green as well.
YccToRgb(y: int, cb: int, cr: int): [3]u8 {
    blue := cb - 128
    red := cr - 128
    return [
        ClampByte(y + ((91881 * red + 32768) >> 16)),
        ClampByte(y + ((32768 - 22554 * blue - 46802 * red) >> 16)),
        ClampByte(y + ((116130 * blue + 32768) >> 16)),
    ]
}

RenderJpeg(
    a: &Arena,
    fr: &JpegFrame,
    coeffs: []i16,
    limits: Limits,
): image.Error!image.Image from a {
    w := fr.width
    h := fr.height
    nc := fr.ncomp
    for i in 0..nc {
        if !fr.qt_defined[fr.comps[i].qt] {
            fail image.Invalid(why: image.Why.BadHeader)
        }
    }
    // Reconstruct per-component sample planes (bounded by component block counts * 64).
    empty_u8 := try a.Slice[u8](0)
    var comp_planes: [4][]u8 = [empty_u8[..]; 4]
    var comp_strides: [4]int = [0; 4]
    for ci in 0..nc {
        c := fr.comps[ci]
        pw := c.bx * 8
        ph := c.by * 8
        plane := try a.Slice[u8](pw * ph)
        qt := &fr.qts[c.qt]
        var block_in: [64]i64 = [0; 64]
        var block_out: [64]u8 = [0; 64]
        for by in 0..c.by {
            for bx in 0..c.bx {
                boff := c.off + (by * c.bx + bx) * 64
                for k in 0..64 {
                    block_in[k] = i64(coeffs[boff + k]) * i64(qt[k])
                }
                Idct8x8(&block_in, mut block_out)
                for py in 0..8 {
                    dst_row := (by * 8 + py) * pw + bx * 8
                    src_row := py * 8
                    for px in 0..8 {
                        plane[dst_row + px] = block_out[src_row + px]
                    }
                }
            }
        }
        comp_planes[ci] = plane[..]
        comp_strides[ci] = pw
    }

    if nc == 1 {
        out_len := try CheckImageDims(w, h, 1, limits)
        out := try a.Slice[u8](out_len)
        s0 := comp_strides[0]
        p0 := comp_planes[0]
        for y in 0..h {
            src_y := y * s0
            dst_y := y * w
            for x in 0..w {
                out[dst_y + x] = p0[src_y + x]
            }
        }
        return image.Image(width: w, height: h, pixels: image.Pixels.Gray8, data: out[..])
    }

    out_len := try CheckImageDims(w, h, 3, limits)
    out := try a.Slice[u8](out_len)
    is_rgb := nc == 3 && fr.has_adobe && fr.adobe_transform == 0

    for y in 0..h {
        dst_row := y * w * 3
        for x in 0..w {
            var s: [4]int = [0; 4]
            for ci in 0..nc {
                c := fr.comps[ci]
                sx := (x * c.h) / fr.max_h
                sy := (y * c.v) / fr.max_v
                s[ci] = Cast[int](comp_planes[ci][sy * comp_strides[ci] + sx])
            }
            if nc == 3 {
                if is_rgb {
                    out[dst_row + x * 3] = Trunc[u8](s[0])
                    out[dst_row + x * 3 + 1] = Trunc[u8](s[1])
                    out[dst_row + x * 3 + 2] = Trunc[u8](s[2])
                } else {
                    rgb := YccToRgb(s[0], s[1], s[2])
                    for i in 0..3 {
                        out[dst_row + x * 3 + i] = rgb[i]
                    }
                }
            } else {
                // 4-component Adobe CMYK or YCCK (Adobe convention stores inverted channels).
                var c0 := s[0]
                var m0 := s[1]
                var y0 := s[2]
                if fr.has_adobe && fr.adobe_transform == 2 {
                    cmy := YccToRgb(s[0], s[1], s[2])
                    c0 = int(cmy[0])
                    m0 = int(cmy[1])
                    y0 = int(cmy[2])
                }
                k := s[3]
                out[dst_row + x * 3] = Trunc[u8]((c0 * k + 127) / 255)
                out[dst_row + x * 3 + 1] = Trunc[u8]((m0 * k + 127) / 255)
                out[dst_row + x * 3 + 2] = Trunc[u8]((y0 * k + 127) / 255)
            }
        }
    }
    return image.Image(width: w, height: h, pixels: image.Pixels.Rgb8, data: out[..])
}

// IJG integer slow IDCT (ITU-T.81 A.3.3, 13-bit fixed-point Loeffler scaled).
// Intermediate products widen to i64 so malformed quantized blocks never trap on i32 overflow.
Idct8x8(block: &[64]i64, out: mut [64]u8) {
    var ws: [64]i64 = [0; 64]
    // Pass 1: process columns -> ws.
    for col in 0..8 {
        if block[8 + col] == 0 && block[16 + col] == 0 && block[24 + col] == 0 &&
            block[32 + col] == 0 && block[40 + col] == 0 && block[48 + col] == 0 && block[56 + col] == 0 {
            dc := block[col] << 2
            for row in 0..8 {
                ws[row * 8 + col] = dc
            }
            continue
        }
        z2 := block[16 + col]
        z3 := block[48 + col]
        z1 := (z2 + z3) * 4433
        tmp2 := z1 + z3 * -15137
        tmp3 := z1 + z2 * 6270
        z2e := block[col]
        z3e := block[32 + col]
        tmp0 := (z2e + z3e) << 13
        tmp1 := (z2e - z3e) << 13
        tmp10 := tmp0 + tmp3
        tmp13 := tmp0 - tmp3
        tmp11 := tmp1 + tmp2
        tmp12 := tmp1 - tmp2

        t0 := block[56 + col]
        t1 := block[40 + col]
        t2 := block[24 + col]
        t3 := block[8 + col]
        za1 := t0 + t3
        za2 := t1 + t2
        za3 := t0 + t2
        za4 := t1 + t3
        za5 := (za3 + za4) * 9633
        xt0 := t0 * 2446 + za1 * -7373 + za3 * -16069 + za5
        xt1 := t1 * 16819 + za2 * -20995 + za4 * -3196 + za5
        xt2 := t2 * 25172 + za2 * -20995 + za3 * -16069 + za5
        xt3 := t3 * 12299 + za1 * -7373 + za4 * -3196 + za5

        ws[col] = (tmp10 + xt3 + 1024) >> 11
        ws[56 + col] = (tmp10 - xt3 + 1024) >> 11
        ws[8 + col] = (tmp11 + xt2 + 1024) >> 11
        ws[48 + col] = (tmp11 - xt2 + 1024) >> 11
        ws[16 + col] = (tmp12 + xt1 + 1024) >> 11
        ws[40 + col] = (tmp12 - xt1 + 1024) >> 11
        ws[24 + col] = (tmp13 + xt0 + 1024) >> 11
        ws[32 + col] = (tmp13 - xt0 + 1024) >> 11
    }
    // Pass 2: process rows of ws -> clamp [0..255] into out.
    for row in 0..8 {
        r := row * 8
        if ws[r + 1] == 0 && ws[r + 2] == 0 && ws[r + 3] == 0 &&
            ws[r + 4] == 0 && ws[r + 5] == 0 && ws[r + 6] == 0 && ws[r + 7] == 0 {
            dc := ClampByte(Cast[int](((ws[r] + 16) >> 5) + 128))
            for col in 0..8 {
                out[r + col] = dc
            }
            continue
        }
        z2 := ws[r + 2]
        z3 := ws[r + 6]
        z1 := (z2 + z3) * 4433
        tmp2 := z1 + z3 * -15137
        tmp3 := z1 + z2 * 6270
        tmp0 := (ws[r] + ws[r + 4]) << 13
        tmp1 := (ws[r] - ws[r + 4]) << 13
        tmp10 := tmp0 + tmp3
        tmp13 := tmp0 - tmp3
        tmp11 := tmp1 + tmp2
        tmp12 := tmp1 - tmp2

        t0 := ws[r + 7]
        t1 := ws[r + 5]
        t2 := ws[r + 3]
        t3 := ws[r + 1]
        za1 := t0 + t3
        za2 := t1 + t2
        za3 := t0 + t2
        za4 := t1 + t3
        za5 := (za3 + za4) * 9633
        xt0 := t0 * 2446 + za1 * -7373 + za3 * -16069 + za5
        xt1 := t1 * 16819 + za2 * -20995 + za4 * -3196 + za5
        xt2 := t2 * 25172 + za2 * -20995 + za3 * -16069 + za5
        xt3 := t3 * 12299 + za1 * -7373 + za4 * -3196 + za5

        out[r + 0] = ClampByte(Cast[int](((tmp10 + xt3 + 131072) >> 18) + 128))
        out[r + 7] = ClampByte(Cast[int](((tmp10 - xt3 + 131072) >> 18) + 128))
        out[r + 1] = ClampByte(Cast[int](((tmp11 + xt2 + 131072) >> 18) + 128))
        out[r + 6] = ClampByte(Cast[int](((tmp11 - xt2 + 131072) >> 18) + 128))
        out[r + 2] = ClampByte(Cast[int](((tmp12 + xt1 + 131072) >> 18) + 128))
        out[r + 5] = ClampByte(Cast[int](((tmp12 - xt1 + 131072) >> 18) + 128))
        out[r + 3] = ClampByte(Cast[int](((tmp13 + xt0 + 131072) >> 18) + 128))
        out[r + 4] = ClampByte(Cast[int](((tmp13 - xt0 + 131072) >> 18) + 128))
    }
}
