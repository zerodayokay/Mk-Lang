// Why: DEFLATE compression spends nearly all its CPU in the LZ77 hash-table
// matcher and Huffman symbol bit-packer; moving both hot loops into unchecked
// kernels with an interleaved 7-byte table, pre-packed match symbols and
// branchless 64-bit bit-buffer flushes removes bounds checks, cache misses and
// branch mispredicts.
//
// What: DeflateScanBlock (fastEncL6 matcher filling one symbol block),
// DeflateWriteSyms (branchless 64-bit bit-packer) and DeflateRebase.
//
// How: DeflateScanBlock interleaves the 7-byte table's current and previous
// entries into one []u64 (halving cache misses), reads unaligned u64/u32 words
// directly, compares matches 8 bytes at a time via Ctz64, and packs each match
// symbol as bit31=1 | (dextra << 13) | (dc << 8) | (len - 3) so DeflateWriteSyms
// never recomputes DistCode. DeflateWriteSyms precomputes a 256-entry combined
// length-code+extra table and flushes 8 bytes branchlessly keeping cnt in 0..7.

import std.raw

const DefWSize = 32768
const DefTSize = 32768
const DefMargin = 11
const DefSkipLog = 7
const DefMaxLong = 1048576
const DefRebaseAt = 2147483648
const DefRebaseStep = 1073741824

const DefLenBase: [29]u32 = [
    3,
    4,
    5,
    6,
    7,
    8,
    9,
    10,
    11,
    13,
    15,
    17,
    19,
    23,
    27,
    31,
    35,
    43,
    51,
    59,
    67,
    83,
    99,
    115,
    131,
    163,
    195,
    227,
    258,
]
const DefLenExtra: [29]u32 = [
    0,
    0,
    0,
    0,
    0,
    0,
    0,
    0,
    1,
    1,
    1,
    1,
    2,
    2,
    2,
    2,
    3,
    3,
    3,
    3,
    4,
    4,
    4,
    4,
    5,
    5,
    5,
    5,
    0,
]
const DefDistBase: [30]u32 = [
    1,
    2,
    3,
    4,
    5,
    7,
    9,
    13,
    17,
    25,
    33,
    49,
    65,
    97,
    129,
    193,
    257,
    385,
    513,
    769,
    1025,
    1537,
    2049,
    3073,
    4097,
    6145,
    8193,
    12289,
    16385,
    24577,
]
const DefDistExtra: [30]u32 = [
    0,
    0,
    0,
    0,
    1,
    1,
    2,
    2,
    3,
    3,
    4,
    4,
    5,
    5,
    6,
    6,
    7,
    7,
    8,
    8,
    9,
    9,
    10,
    10,
    11,
    11,
    12,
    12,
    13,
    13,
]

DefLenSymTable(): [256]u8 {
    var t: [256]u8 = [0; 256]
    base := &DefLenBase
    extra := &DefLenExtra
    for c in 0..28 {
        b := int(base[c]) - 3
        (mut t[b..b + (1 << int(extra[c]))]).Fill(Trunc[u8](c))
    }
    t[255] = 28
    return t
}

DefDistSymTable(): [512]u8 {
    var t: [512]u8 = [0; 512]
    base := &DefDistBase
    extra := &DefDistExtra
    for c in 0..30 {
        b := int(base[c]) - 1
        span := 1 << int(extra[c])
        if b < 256 {
            (mut t[b..b + span]).Fill(Trunc[u8](c))
        } else {
            var d := b
            for d < b + span {
                t[256 + (d >> 7)] = Trunc[u8](c)
                d += 128
            }
        }
    }
    return t
}

const DefLenSym: [256]u8 = DefLenSymTable()
const DefDistSym: [512]u8 = DefDistSymTable()

/// Result of one DeflateScanBlock call: updated matcher state and whether the
/// input reached slimit (done == true) or syms filled up (done == false, caller
/// should flush syms[0..nsym] covering data[bstart..emit] and call again).
export struct DeflateScanRes {
    export s: int
    export emit: int
    export repeat: int
    export base: int
    export nsym: int
    export done: bool
}

DefHashS(cv: u64): int {
    return int((Trunc[u32](cv) *% 0x9E3779B1) >> 17)
}

DefHashL(cv: u64): int {
    return Trunc[int](((cv << 8) *% 58295818150454627) >> 49)
}

CommonRaw(dp: *u8, a: int, b: int, max: int): int {
    unsafe "caller guarantees 0 <= a, b and a + max, b + max <= data.Len()" {
        var k := 0
        for k +% 8 <= max {
            x := raw.ReadUnaligned(raw.PtrCast[
                u8,
                u64,
            ](raw.Offset(
                dp,
                a +% k,
            ))) ^ raw.ReadUnaligned(raw.PtrCast[u8, u64](raw.Offset(dp, b +% k)))
            if x != 0 {
                return k +% (raw.Ctz64(x) >> 3)
            }
            k = k +% 8
        }
        for k < max && raw.Read(raw.Offset(dp, a +% k)) == raw.Read(raw.Offset(dp, b +% k)) {
            k = k +% 1
        }
        return k
    }
}

/// Lowers every entry of st and lt by DefRebaseStep (clamping to 0).
export DeflateRebase(st: mut []u32, lt: mut []u64) {
    step := Trunc[u32](DefRebaseStep)
    sn := st.Len()
    ln := lt.Len()
    unsafe "loops stay strictly within 0..sn and 0..ln" {
        stp := raw.DataMut(st)
        for i in 0..sn {
            x := raw.Read(raw.Offset(stp, i))
            raw.Write(raw.Offset(stp, i), if x > step { x -% step } else { 0 })
        }
        ltp := raw.DataMut(lt)
        for i in 0..ln {
            v := raw.Read(raw.Offset(ltp, i))
            lo := Trunc[u32](v)
            hi := Trunc[u32](v >> 32)
            nlo := if lo > step { lo -% step } else { 0 }
            nhi := if hi > step { hi -% step } else { 0 }
            raw.Write(raw.Offset(ltp, i), u64(nlo) | (u64(nhi) << 32))
        }
    }
}

/// Runs the fastEncL6 LZ77 matcher over data[s0..] until either the input
/// nears its end (done == true) or the symbol buffer syms reaches capacity
/// (done == false). Packed match symbols have bit 31 set, bits 0..7 = len-3,
/// bits 8..12 = dist_code, bits 13..25 = dist_extra. O(bytes scanned); allocates nothing.
export DeflateScanBlock(
    data: []u8,
    s0: int,
    emit0: int,
    repeat0: int,
    base0: int,
    st: mut []u32,
    lt: mut []u64,
    syms: mut []u32,
    nsym0: int,
    litf: mut []int,
    distf: mut []int,
): DeflateScanRes {
    n := data.Len()
    slimit := n - DefMargin
    scaps := syms.Len()
    if s0 < 0 || emit0 < 0 || emit0 > s0 || s0 >= slimit || n < 13 || st.Len() < DefTSize || lt.Len() < DefTSize || litf.Len() < 286 || distf.Len() < 30 || nsym0 < 0 || nsym0 > scaps {
        return DeflateScanRes(
            s: s0,
            emit: emit0,
            repeat: repeat0,
            base: base0,
            nsym: nsym0,
            done: true,
        )
    }
    len_sym := &DefLenSym
    dist_sym := &DefDistSym
    dist_base := &DefDistBase
    var base := base0
    var s := s0
    var emit := emit0
    var repeat := if repeat0 > 0 { repeat0 } else { 1 }
    var nsym := nsym0
    unsafe "entry checks guarantee valid slice sizes and s, emit, nsym bounds" {
        dp := raw.Data(data)
        stp := raw.DataMut(st)
        ltp := raw.DataMut(lt)
        symsp := raw.DataMut(syms)
        litfp := raw.DataMut(litf)
        distfp := raw.DataMut(distf)
        var cv := raw.ReadUnaligned(raw.PtrCast[u8, u64](raw.Offset(dp, s)))
        outer: for {
            var nexts := s
            var l := 0
            var t := 0
            for {
                var hs := DefHashS(cv)
                var hl := DefHashL(cv)
                s = nexts
                nexts = s +% 1 +% ((s -% emit) >> DefSkipLog)
                if nexts > slimit {
                    break outer
                }
                if nexts - base >= DefRebaseAt {
                    DeflateRebase(st, lt)
                    base += DefRebaseStep
                }
                sc := raw.Read(raw.Offset(stp, hs))
                lv := raw.Read(raw.Offset(ltp, hl))
                lcur := Trunc[u32](lv)
                lprev := Trunc[u32](lv >> 32)
                next := raw.ReadUnaligned(raw.PtrCast[u8, u64](raw.Offset(dp, nexts)))
                ent := Trunc[u32](s -% base +% DefWSize)
                raw.Write(raw.Offset(stp, hs), ent)
                raw.Write(raw.Offset(ltp, hl), u64(ent) | (u64(lcur) << 32))
                hs = DefHashS(next)
                hl = DefHashL(next)
                nent := Trunc[u32](nexts -% base +% DefWSize)
                c4 := Trunc[u32](cv)
                t = base +% int(lcur) -% DefWSize
                if t >= 0 && s > t && s -% t < DefWSize {
                    if c4 == raw.ReadUnaligned(raw.PtrCast[u8, u32](raw.Offset(dp, t))) {
                        raw.Write(raw.Offset(stp, hs), nent)
                        nlv := raw.Read(raw.Offset(ltp, hl))
                        raw.Write(raw.Offset(ltp, hl), u64(nent) | (u64(Trunc[u32](nlv)) << 32))
                        t2 := base +% int(lprev) -% DefWSize
                        if t2 >= 0 && s > t2 && s -% t2 < DefWSize && c4 == raw.ReadUnaligned(raw.PtrCast[
                            u8,
                            u32,
                        ](raw.Offset(dp, t2))) {
                            max1 := if n -% (s +% 4) > 254 { 254 } else { n -% (s +% 4) }
                            l = CommonRaw(dp, t +% 4, s +% 4, max1) +% 4
                            l1 := CommonRaw(dp, t2 +% 4, s +% 4, max1) +% 4
                            if l1 > l {
                                t = t2
                                l = l1
                            }
                        }
                        break
                    }
                    t = base +% int(lprev) -% DefWSize
                    if t >= 0 && s > t && s -% t < DefWSize && c4 == raw.ReadUnaligned(raw.PtrCast[
                        u8,
                        u32,
                    ](raw.Offset(dp, t))) {
                        raw.Write(raw.Offset(stp, hs), nent)
                        nlv := raw.Read(raw.Offset(ltp, hl))
                        raw.Write(raw.Offset(ltp, hl), u64(nent) | (u64(Trunc[u32](nlv)) << 32))
                        break
                    }
                }
                t = base +% int(sc) -% DefWSize
                if t >= 0 && s > t && s -% t < DefWSize && c4 == raw.ReadUnaligned(raw.PtrCast[
                    u8,
                    u32,
                ](raw.Offset(dp, t))) {
                    max0 := if n -% (s +% 4) > 254 { 254 } else { n -% (s +% 4) }
                    l = CommonRaw(dp, t +% 4, s +% 4, max0) +% 4
                    nlv := raw.Read(raw.Offset(ltp, hl))
                    ncur := Trunc[u32](nlv)
                    nprev := Trunc[u32](nlv >> 32)
                    raw.Write(raw.Offset(stp, hs), nent)
                    raw.Write(raw.Offset(ltp, hl), u64(nent) | (u64(ncur) << 32))
                    t2 := s -% repeat +% 1
                    if t2 >= 0 && raw.ReadUnaligned(raw.PtrCast[
                        u8,
                        u32,
                    ](raw.Offset(dp, t2))) == Trunc[u32](cv >> 8) {
                        maxr := if n -% (s +% 5) > 254 { 254 } else { n -% (s +% 5) }
                        ml := CommonRaw(dp, t2 +% 4, s +% 5, maxr) +% 4
                        if ml > l {
                            t = t2
                            l = ml
                            s = s +% 1
                            break
                        }
                    }
                    t3 := base +% int(ncur) -% DefWSize
                    if t3 >= 0 && nexts > t3 && nexts -% t3 < DefWSize {
                        if raw.ReadUnaligned(raw.PtrCast[
                            u8,
                            u32,
                        ](raw.Offset(dp, t3))) == Trunc[u32](next) {
                            max3 := if n -% (nexts +% 4) > 254 { 254 } else { n -% (nexts +% 4) }
                            ml := CommonRaw(dp, t3 +% 4, nexts +% 4, max3) +% 4
                            if ml > l {
                                t = t3
                                s = nexts
                                l = ml
                            }
                        }
                        t4 := base +% int(nprev) -% DefWSize
                        if t4 >= 0 && nexts > t4 && nexts -% t4 < DefWSize && raw.ReadUnaligned(raw.PtrCast[
                            u8,
                            u32,
                        ](raw.Offset(dp, t4))) == Trunc[u32](next) {
                            max4 := if n -% (nexts +% 4) > 254 { 254 } else { n -% (nexts +% 4) }
                            ml := CommonRaw(dp, t4 +% 4, nexts +% 4, max4) +% 4
                            if ml > l {
                                t = t4
                                s = nexts
                                l = ml
                                break
                            }
                        }
                    }
                    break
                }
                cv = next
            }
            if l == 0 {
                maxl := if n -% (s +% 4) > DefMaxLong { DefMaxLong } else { n -% (s +% 4) }
                l = CommonRaw(dp, t +% 4, s +% 4, maxl) +% 4
            } else if l == 258 {
                maxl := if n -% (s +% l) > DefMaxLong { DefMaxLong } else { n -% (s +% l) }
                l = l +% CommonRaw(dp, t +% l, s +% l, maxl)
            }
            at := s +% l
            if at < slimit {
                hh := DefHashL(raw.ReadUnaligned(raw.PtrCast[u8, u64](raw.Offset(dp, at))))
                hlv := raw.Read(raw.Offset(ltp, hh))
                s2 := s +% 2
                var t2 := base +% int(Trunc[u32](hlv)) -% DefWSize -% l +% 2
                if s2 -% t2 < DefWSize {
                    if s2 > t2 && t2 >= 0 {
                        max2 := if n -% s2 > DefMaxLong { DefMaxLong } else { n -% s2 }
                        k2 := CommonRaw(dp, t2, s2, max2)
                        if k2 > l {
                            t = t2
                            l = k2
                            s = s2
                        }
                    }
                    t2 = base +% int(Trunc[u32](hlv >> 32)) -% DefWSize -% l +% 2
                    if s2 > t2 && s2 -% t2 < DefWSize && t2 >= 0 {
                        max2 := if n -% s2 > DefMaxLong { DefMaxLong } else { n -% s2 }
                        k2 := CommonRaw(dp, t2, s2, max2)
                        if k2 > l {
                            t = t2
                            l = k2
                            s = s2
                        }
                    }
                }
            }
            for t > 0 && s > emit && raw.Read(raw.Offset(
                dp,
                t -% 1,
            )) == raw.Read(raw.Offset(dp, s -% 1)) {
                s = s -% 1
                t = t -% 1
                l = l +% 1
            }
            // Emit literals emit..s into syms, pausing if the block fills.
            lits := s -% emit
            if lits > 0 {
                room := scaps -% nsym
                if lits >= room {
                    var p := emit
                    endp := emit +% room
                    for p < endp {
                        c := raw.Read(raw.Offset(dp, p))
                        ci := int(c)
                        raw.Write(raw.Offset(litfp, ci), raw.Read(raw.Offset(litfp, ci)) +% 1)
                        raw.Write(raw.Offset(symsp, nsym), u32(c))
                        nsym = nsym +% 1
                        p = p +% 1
                    }
                    return DeflateScanRes(s: endp, emit: endp, repeat, base, nsym, done: false)
                }
                var p := emit
                for p < s {
                    c := raw.Read(raw.Offset(dp, p))
                    ci := int(c)
                    raw.Write(raw.Offset(litfp, ci), raw.Read(raw.Offset(litfp, ci)) +% 1)
                    raw.Write(raw.Offset(symsp, nsym), u32(c))
                    nsym = nsym +% 1
                    p = p +% 1
                }
            }
            // Check whether the entire match fits in the remaining symbol slots.
            mchunks := if l <= 258 { 1 } else { (l +% 257) / 258 +% 1 }
            if nsym +% mchunks > scaps {
                return DeflateScanRes(s, emit: s, repeat, base, nsym, done: false)
            }
            dist := s -% t
            d1 := dist -% 1
            dc := if d1 < 256 { int(dist_sym[d1]) } else { int(dist_sym[256 +% (d1 >> 7)]) }
            dextra := Cast[u32](dist -% int(dist_base[dc]))
            mword: u32 = 0x80000000 | (dextra << 13) | (Cast[u32](dc) << 8)
            var left := l
            if left <= 258 {
                l3 := left -% 3
                raw.Write(raw.Offset(symsp, nsym), mword | Cast[u32](l3))
                nsym = nsym +% 1
                ls := 257 +% int(len_sym[l3])
                raw.Write(raw.Offset(litfp, ls), raw.Read(raw.Offset(litfp, ls)) +% 1)
                raw.Write(raw.Offset(distfp, dc), raw.Read(raw.Offset(distfp, dc)) +% 1)
            } else {
                for left > 0 {
                    k := if left <= 258 { left } else if left > 261 { 258 } else { 255 }
                    left = left -% k
                    l3 := k -% 3
                    raw.Write(raw.Offset(symsp, nsym), mword | Cast[u32](l3))
                    nsym = nsym +% 1
                    ls := 257 +% int(len_sym[l3])
                    raw.Write(raw.Offset(litfp, ls), raw.Read(raw.Offset(litfp, ls)) +% 1)
                    raw.Write(raw.Offset(distfp, dc), raw.Read(raw.Offset(distfp, dc)) +% 1)
                }
            }
            repeat = dist
            s = s +% l
            emit = s
            if nsym >= scaps {
                return DeflateScanRes(s, emit, repeat, base, nsym, done: false)
            }
            if nexts >= s {
                s = nexts +% 1
            }
            if s >= slimit {
                break
            }
            var i := nexts +% 1
            for i < s -% 1 {
                x := raw.ReadUnaligned(raw.PtrCast[u8, u64](raw.Offset(dp, i)))
                v := Trunc[u32](i -% base +% DefWSize)
                h1 := DefHashL(x)
                h2 := DefHashL(x >> 8)
                raw.Write(raw.Offset(stp, DefHashS(x)), v)
                lv1 := raw.Read(raw.Offset(ltp, h1))
                raw.Write(raw.Offset(ltp, h1), u64(v) | (u64(Trunc[u32](lv1)) << 32))
                lv2 := raw.Read(raw.Offset(ltp, h2))
                raw.Write(raw.Offset(ltp, h2), u64(v +% 1) | (u64(Trunc[u32](lv2)) << 32))
                i = i +% 2
            }
            cv = raw.ReadUnaligned(raw.PtrCast[u8, u64](raw.Offset(dp, s)))
        }
    }
    return DeflateScanRes(s, emit, repeat, base, nsym, done: true)
}

/// Bit-packs packed DEFLATE symbols syms into out using Huffman tables lc/ll
/// and dc/dl, plus end-of-block symbol 256. Uses a 256-entry merged
/// length+extra table and branchless 64-bit stores. O(syms.Len()); allocates nothing.
export DeflateWriteSyms(
    out: mut []u8,
    acc_in: u64,
    cnt_in: u64,
    q_in: int,
    syms: []u32,
    lc: []u16,
    ll: []u8,
    dc: []u16,
    dl: []u8,
): (acc: u64, cnt: u64, q: int) {
    if lc.Len() < 286 || ll.Len() < 286 || dc.Len() < 30 || dl.Len() < 30 || q_in < 0 || q_in > out.Len() {
        raw.Fail(2, "DeflateWriteSyms: invalid slice length")
    }
    len_sym := &DefLenSym
    len_base := &DefLenBase
    len_extra := &DefLenExtra
    dist_extra := &DefDistExtra
    var lcode: [256]u32 = [0; 256]
    var lenpack: [256]u32 = [0; 256]
    var dpack: [32]u32 = [0; 32]
    unsafe "tables have verified lengths >= 286 and >= 30" {
        lcp := raw.Data(lc)
        llp := raw.Data(ll)
        dcp := raw.Data(dc)
        dlp := raw.Data(dl)
        lcodep := raw.DataMut(mut lcode)
        lenpackp := raw.DataMut(mut lenpack)
        dpackp := raw.DataMut(mut dpack)
        for i in 0..256 {
            c := u32(raw.Read(raw.Offset(lcp, i)))
            b := u32(raw.Read(raw.Offset(llp, i)))
            raw.Write(raw.Offset(lcodep, i), c | (b << 16))
        }
        for l3 in 0..256 {
            sc := int(len_sym[l3])
            c := u32(raw.Read(raw.Offset(lcp, 257 +% sc)))
            lb := u32(raw.Read(raw.Offset(llp, 257 +% sc)))
            xb := len_extra[sc]
            xv := Cast[u32](l3 +% 3 -% int(len_base[sc]))
            raw.Write(raw.Offset(lenpackp, l3), (c | (xv << (lb & 31))) | ((lb +% xb) << 24))
        }
        for d in 0..30 {
            c := u32(raw.Read(raw.Offset(dcp, d)))
            db := u32(raw.Read(raw.Offset(dlp, d)))
            xb := dist_extra[d]
            raw.Write(raw.Offset(dpackp, d), c | (db << 16) | (xb << 24))
        }
        var acc := acc_in
        var cnt := cnt_in
        var q := q_in
        outp := raw.DataMut(out)
        out_lim := out.Len() - 16
        symsp := raw.Data(syms)
        ns := syms.Len()
        // Drain held bytes so cnt < 8 before entering the branchless fast loop.
        for cnt >= 8 && q < out.Len() {
            raw.Write(raw.Offset(outp, q), Trunc[u8](acc))
            q = q +% 1
            acc = acc >> 8
            cnt = cnt -% 8
        }
        var i := 0
        for i < ns && q <= out_lim {
            s := raw.Read(raw.Offset(symsp, i))
            if (s & 0x80000000) == 0 {
                // Pack up to 3 literals before one branchless 8-byte flush (7 + 3*15 = 52 <= 63).
                lv0 := raw.Read(raw.Offset(lcodep, Trunc[int](s & 0xFF)))
                acc = acc | (u64(lv0 & 0xFFFF) << (cnt & 63))
                cnt = cnt +% u64(lv0 >> 16)
                i = i +% 1
                if i < ns {
                    s1 := raw.Read(raw.Offset(symsp, i))
                    if (s1 & 0x80000000) == 0 {
                        lv1 := raw.Read(raw.Offset(lcodep, Trunc[int](s1 & 0xFF)))
                        acc = acc | (u64(lv1 & 0xFFFF) << (cnt & 63))
                        cnt = cnt +% u64(lv1 >> 16)
                        i = i +% 1
                        if i < ns {
                            s2 := raw.Read(raw.Offset(symsp, i))
                            if (s2 & 0x80000000) == 0 {
                                lv2 := raw.Read(raw.Offset(lcodep, Trunc[int](s2 & 0xFF)))
                                acc = acc | (u64(lv2 & 0xFFFF) << (cnt & 63))
                                cnt = cnt +% u64(lv2 >> 16)
                                i = i +% 1
                            }
                        }
                    }
                }
            } else {
                // Match: cnt <= 7, lenpack <= 20 bits, dist <= 28 bits -> total <= 55 <= 63 bits.
                lp := raw.Read(raw.Offset(lenpackp, Trunc[int](s & 0xFF)))
                acc = acc | (u64(lp & 0x00FFFFFF) << (cnt & 63))
                cnt = cnt +% u64(lp >> 24)
                dp := raw.Read(raw.Offset(dpackp, Trunc[int]((s >> 8) & 31)))
                db := u64((dp >> 16) & 0xFF)
                acc = acc | ((u64(dp & 0xFFFF) | (u64((s >> 13) & 0x1FFF) << (db & 63))) << (cnt & 63))
                cnt = cnt +% db +% u64(dp >> 24)
                i = i +% 1
            }
            raw.WriteUnaligned(raw.PtrCast[u8, u64](raw.Offset(outp, q)), acc)
            bytes := cnt >> 3
            q = q +% Trunc[int](bytes)
            acc = acc >> ((bytes << 3) & 63)
            cnt = cnt & 7
        }
        // Safe byte-by-byte tail if near end of out.
        for i < ns {
            s := raw.Read(raw.Offset(symsp, i))
            if (s & 0x80000000) == 0 {
                lv := raw.Read(raw.Offset(lcodep, Trunc[int](s & 0xFF)))
                acc = acc | (u64(lv & 0xFFFF) << (cnt & 63))
                cnt = cnt +% u64(lv >> 16)
            } else {
                lp := raw.Read(raw.Offset(lenpackp, Trunc[int](s & 0xFF)))
                acc = acc | (u64(lp & 0x00FFFFFF) << (cnt & 63))
                cnt = cnt +% u64(lp >> 24)
                dp := raw.Read(raw.Offset(dpackp, Trunc[int]((s >> 8) & 31)))
                db := u64((dp >> 16) & 0xFF)
                acc = acc | ((u64(dp & 0xFFFF) | (u64((s >> 13) & 0x1FFF) << (db & 63))) << (cnt & 63))
                cnt = cnt +% db +% u64(dp >> 24)
            }
            for cnt >= 8 {
                if q >= out.Len() {
                    raw.Fail(2, "DeflateWriteSyms: output overflow")
                }
                raw.Write(raw.Offset(outp, q), Trunc[u8](acc))
                q = q +% 1
                acc = acc >> 8
                cnt = cnt -% 8
            }
            i = i +% 1
        }
        // Emit end-of-block symbol 256.
        eob_c := u64(raw.Read(raw.Offset(lcp, 256)))
        eob_l := u64(raw.Read(raw.Offset(llp, 256)))
        acc = acc | (eob_c << (cnt & 63))
        cnt = cnt +% eob_l
        for cnt >= 8 {
            if q >= out.Len() {
                raw.Fail(2, "DeflateWriteSyms: output overflow")
            }
            raw.Write(raw.Offset(outp, q), Trunc[u8](acc))
            q = q +% 1
            acc = acc >> 8
            cnt = cnt -% 8
        }
        return (acc, cnt, q)
    }
}
