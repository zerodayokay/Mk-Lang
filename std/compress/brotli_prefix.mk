// Why: a Brotli meta-block describes the codes and contexts used to
// interpret its compressed symbols.
//
// What: prefix table construction and lookup, resumable prefix-code
// parsing, and literal and distance context maps.
//
// How: store canonical codes in root tables and subtables, then
// restore context maps from their prefix-coded and move-to-front forms.

// BAlphaBits returns the smallest integer width representing [0..alpha-1].
BAlphaBits(alpha: int): int {
    var b := 0
    var x := alpha - 1
    for x > 0 {
        b += 1
        x = x >> 1
    }
    return b
}

// BBitReverse reverses the bottom width bits of v (width in 1..15).
BBitReverse(v: int, width: int): int {
    var x := v
    var res := 0
    var i := 0
    for i < width {
        res = (res << 1) | (x & 1)
        x = x >> 1
        i += 1
    }
    return res
}

// BReplicate fills dst[off + idx], stepped by step up to size, with entry.
BReplicate(dst: mut []u32, off: int, idx: int, step: int, size: int, entry: u32) {
    var k := idx
    for k < size {
        dst[off + k] = entry
        k += step
    }
}

// BEnsurePool ensures s.pool has at least need additional slots past s.pool_used.
BEnsurePool(s: mut BState, need: int): ReadError!void {
    if s.pool_used + need <= s.pool_cap {
        return
    }
    var cap := if s.pool_cap == 0 { BInitialPoolCap } else { s.pool_cap }
    for cap < s.pool_used + need {
        cap = cap * 2
    }
    next := s.arena.Slice[u32](cap) else fail BSetErr(s, BBOom)
    if old := &s.pool {
        if s.pool_used > 0 {
            (mut next[0..s.pool_used]).CopyFrom(old[0..s.pool_used])
        }
    }
    s.pool = some(next)
    s.pool_cap = cap
}

BPoolSetZero(s: mut BState, start: int, count: int) {
    if p := mut s.pool {
        var i := 0
        for i < count {
            p[start + i] = 0
            i += 1
        }
    }
}

BPoolRep(s: mut BState, off: int, idx: int, step: int, size: int, entry: u32) {
    if p := mut s.pool {
        BReplicate(mut p[..], off, idx, step, size, entry)
    }
}

BPoolGet(s: &BState, idx: int): u32 {
    if p := &s.pool {
        return p[idx]
    }
    return 0
}

BPoolSet(s: mut BState, idx: int, v: u32) {
    if p := mut s.pool {
        p[idx] = v
    }
}

// BBuildTable builds a canonical Huffman table from s.ts_cl_lens (cl=true)
// or s.ts_lens (cl=false). Small trees (<= 8 bits) build a flat table; taller
// trees build an 8-bit root table with exact subtables.
BBuildTable(s: mut BState, alpha: int, is_cl: bool): ReadError!BTree {
    var bl_count: [16]int = [0; 16]
    var max_len := 0
    var nz := 0
    var only_sym := 0
    var sym := 0
    for sym < alpha {
        l := if is_cl { int(s.ts_cl_lens[sym]) } else { int(s.ts_lens[sym]) }
        if l > 0 {
            bl_count[l] += 1
            if l > max_len {
                max_len = l
            }
            nz += 1
            only_sym = sym
        }
        sym += 1
    }
    if nz == 0 {
        fail BSetErr(s, BBCorrupt)
    }
    if nz == 1 {
        return BTree(off: 0, root_bits: 0, single: only_sym)
    }
    var code := 0
    var next_code: [16]int = [0; 16]
    var bits := 1
    for bits <= 15 {
        code = (code + bl_count[bits - 1]) << 1
        next_code[bits] = code
        bits += 1
    }
    sym = 0
    for sym < alpha {
        l := if is_cl { int(s.ts_cl_lens[sym]) } else { int(s.ts_lens[sym]) }
        if l > 0 {
            s.ts_codes[sym] = Trunc[u16](next_code[l])
            next_code[l] += 1
        }
        sym += 1
    }
    root_bits := if max_len <= 8 { max_len } else { 8 }
    root_size := 1 << root_bits
    if is_cl {
        var j := 0
        for j < root_size {
            s.ts_cl_table[j] = 0
            j += 1
        }
        sym = 0
        for sym < alpha {
            l := int(s.ts_cl_lens[sym])
            if l > 0 {
                rev := BBitReverse(int(s.ts_codes[sym]), l)
                entry := Trunc[u32](l) | (Trunc[u32](sym) << 8)
                BReplicate(mut s.ts_cl_table[0..root_size], 0, rev, 1 << l, root_size, entry)
            }
            sym += 1
        }
        s.ts_cl_root_bits = root_bits
        s.ts_cl_single = 0
        return BTree(off: 0, root_bits, single: 0)
    }
    root_off := s.pool_used
    try BEnsurePool(s, root_size)
    BPoolSetZero(s, root_off, root_size)
    s.pool_used += root_size
    if max_len <= 8 {
        sym = 0
        for sym < alpha {
            l := int(s.ts_lens[sym])
            if l > 0 {
                rev := BBitReverse(int(s.ts_codes[sym]), l)
                entry := Trunc[u32](l) | (Trunc[u32](sym) << 8)
                BPoolRep(s, root_off, rev, 1 << l, root_size, entry)
            }
            sym += 1
        }
        return BTree(off: root_off, root_bits, single: 0)
    }
    var sub_bits: [256]int = [0; 256]
    sym = 0
    for sym < alpha {
        l := int(s.ts_lens[sym])
        if l > 0 && l <= 8 {
            rev := BBitReverse(int(s.ts_codes[sym]), l)
            entry := Trunc[u32](l) | (Trunc[u32](sym) << 8)
            BPoolRep(s, root_off, rev, 1 << l, 256, entry)
        } else if l > 8 {
            c := int(s.ts_codes[sym])
            r := BBitReverse(c >> (l - 8), 8)
            slen := l - 8
            if slen > sub_bits[r] {
                sub_bits[r] = slen
            }
        }
        sym += 1
    }
    var r := 0
    for r < 256 {
        sb := sub_bits[r]
        if sb > 0 {
            sub_sz := 1 << sb
            sub_off := s.pool_used
            try BEnsurePool(s, sub_sz)
            BPoolSetZero(s, sub_off, sub_sz)
            s.pool_used += sub_sz
            BPoolSet(s, root_off + r, Trunc[u32](15 + sb) | (Trunc[u32](sub_off - root_off) << 8))
        }
        r += 1
    }
    sym = 0
    for sym < alpha {
        l := int(s.ts_lens[sym])
        if l > 8 {
            c := int(s.ts_codes[sym])
            root_idx := BBitReverse(c >> (l - 8), 8)
            link := BPoolGet(&s, root_off + root_idx)
            sb := Trunc[int](link & 0xFF) - 15
            sub_off := root_off + Trunc[int](link >> 8)
            rem := l - 8
            suf := c & ((1 << rem) - 1)
            rev_suf := BBitReverse(suf, rem)
            entry := Trunc[u32](rem) | (Trunc[u32](sym) << 8)
            BPoolRep(s, sub_off, rev_suf, 1 << rem, 1 << sb, entry)
        }
        sym += 1
    }
    return BTree(off: root_off, root_bits: 8, single: 0)
}

BLookupEntry(s: &BState, from_cl: bool, idx: int): u32 {
    if from_cl {
        return s.ts_cl_table[idx]
    }
    return BPoolGet(s, idx)
}

// BDecodeTable decodes one symbol from the pool tree (from_cl=false) or CL table.
BDecodeTable(
    s: mut BState,
    r: mut Reader,
    from_cl: bool,
    off: int,
    root_bits: int,
    single: int,
): ReadError!int {
    if root_bits == 0 {
        return single
    }
    try BFillMin(s, r, 15)
    mask := (u64(1) << root_bits) - 1
    entry := BLookupEntry(&s, from_cl, off + Trunc[int](s.bb & mask))
    op := Trunc[int](entry & 0xFF)
    if op == 0 {
        fail BSetErr(s, BBCorrupt)
    }
    if op <= 15 {
        if op > s.nb {
            fail BSetErr(s, BBTruncated)
        }
        s.bb = s.bb >> op
        s.nb -= op
        return Trunc[int](entry >> 8)
    }
    sub_bits := op - 15
    sub_off := off + Trunc[int](entry >> 8)
    if s.nb <= 8 {
        fail BSetErr(s, BBTruncated)
    }
    sub_mask := (u64(1) << sub_bits) - 1
    se := BLookupEntry(&s, from_cl, sub_off + Trunc[int]((s.bb >> 8) & sub_mask))
    sop := Trunc[int](se & 0xFF)
    if sop == 0 {
        fail BSetErr(s, BBCorrupt)
    }
    tot := 8 + sop
    if tot > s.nb {
        fail BSetErr(s, BBTruncated)
    }
    s.bb = s.bb >> tot
    s.nb -= tot
    return Trunc[int](se >> 8)
}

BDecodeSym(s: mut BState, r: mut Reader, t: BTree): ReadError!int {
    return try BDecodeTable(s, r, false, t.off, t.root_bits, t.single)
}

// BReadClVlc reads one code-length symbol length (0..5) per RFC 3.5 right-to-left table.
BReadClVlc(s: mut BState, r: mut Reader): ReadError!int {
    try BFillMin(s, r, 4)
    if s.nb < 2 {
        fail BSetErr(s, BBTruncated)
    }
    b2 := Trunc[int](s.bb & 3)
    if b2 != 3 {
        s.bb = s.bb >> 2
        s.nb -= 2
        if b2 == 0 {
            return 0
        }
        if b2 == 2 {
            return 3
        }
        return 4
    }
    if s.nb < 3 {
        fail BSetErr(s, BBTruncated)
    }
    if (s.bb & 4) == 0 {
        s.bb = s.bb >> 3
        s.nb -= 3
        return 2
    }
    if s.nb < 4 {
        fail BSetErr(s, BBTruncated)
    }
    v := if (s.bb & 8) == 0 { 1 } else { 5 }
    s.bb = s.bb >> 4
    s.nb -= 4
    return v
}

BStartTree(s: mut BState, alpha: int) {
    s.ts_state = BTsInit
    s.ts_alpha = alpha
    s.ts_sym_i = 0
}

// BStepTree advances parsing a simple or complex prefix code of ts_alpha symbols.
BStepTree(s: mut BState, r: mut Reader): ReadError!?BTree {
    for {
        if s.ts_state == BTsInit {
            hskip := try BReadBits(s, r, 2)
            if hskip == 1 {
                s.ts_state = BTsSimpleCount
                continue
            }
            var k := 0
            for k < 18 {
                s.ts_cl_lens[k] = 0
                k += 1
            }
            s.ts_cl_idx = hskip
            s.ts_cl_space = 32
            s.ts_cl_nz = 0
            s.ts_cl_last = 0
            s.ts_state = BTsClLens
            continue
        }
        if s.ts_state == BTsSimpleCount {
            nm1 := try BReadBits(s, r, 2)
            s.ts_nsym = nm1 + 1
            s.ts_sym_i = 0
            s.ts_alpha_bits = BAlphaBits(s.ts_alpha)
            s.ts_state = BTsSimpleSyms
            continue
        }
        if s.ts_state == BTsSimpleSyms {
            for s.ts_sym_i < s.ts_nsym {
                sym := try BReadBits(s, r, s.ts_alpha_bits)
                if sym >= s.ts_alpha {
                    fail BSetErr(s, BBCorrupt)
                }
                var k := 0
                for k < s.ts_sym_i {
                    if s.ts_syms[k] == sym {
                        fail BSetErr(s, BBCorrupt)
                    }
                    k += 1
                }
                s.ts_syms[s.ts_sym_i] = sym
                s.ts_sym_i += 1
            }
            if s.ts_nsym == 4 {
                s.ts_state = BTsSimpleSelect
                continue
            }
            if s.ts_nsym == 1 {
                s.ts_state = BTsIdle
                return some(BTree(off: 0, root_bits: 0, single: s.ts_syms[0]))
            }
            var j := 0
            for j < s.ts_alpha {
                s.ts_lens[j] = 0
                j += 1
            }
            if s.ts_nsym == 2 {
                s.ts_lens[s.ts_syms[0]] = 1
                s.ts_lens[s.ts_syms[1]] = 1
            } else {
                s.ts_lens[s.ts_syms[0]] = 1
                s.ts_lens[s.ts_syms[1]] = 2
                s.ts_lens[s.ts_syms[2]] = 2
            }
            t := try BBuildTable(s, s.ts_alpha, false)
            s.ts_state = BTsIdle
            return some(t)
        }
        if s.ts_state == BTsSimpleSelect {
            sel := try BReadBits(s, r, 1)
            var j := 0
            for j < s.ts_alpha {
                s.ts_lens[j] = 0
                j += 1
            }
            if sel == 0 {
                s.ts_lens[s.ts_syms[0]] = 2
                s.ts_lens[s.ts_syms[1]] = 2
                s.ts_lens[s.ts_syms[2]] = 2
                s.ts_lens[s.ts_syms[3]] = 2
            } else {
                s.ts_lens[s.ts_syms[0]] = 1
                s.ts_lens[s.ts_syms[1]] = 2
                s.ts_lens[s.ts_syms[2]] = 3
                s.ts_lens[s.ts_syms[3]] = 3
            }
            t := try BBuildTable(s, s.ts_alpha, false)
            s.ts_state = BTsIdle
            return some(t)
        }
        if s.ts_state == BTsClLens {
            for s.ts_cl_idx < 18 && s.ts_cl_space > 0 {
                v := try BReadClVlc(s, r)
                cl_sym := BrClOrder[s.ts_cl_idx]
                s.ts_cl_lens[cl_sym] = Trunc[u8](v)
                s.ts_cl_idx += 1
                if v > 0 {
                    s.ts_cl_nz += 1
                    s.ts_cl_last = cl_sym
                    s.ts_cl_space -= (32 >> v)
                    if s.ts_cl_space < 0 {
                        fail BSetErr(s, BBCorrupt)
                    }
                }
            }
            if s.ts_cl_nz == 0 || (s.ts_cl_nz >= 2 && s.ts_cl_space != 0) {
                fail BSetErr(s, BBCorrupt)
            }
            if s.ts_cl_nz == 1 {
                s.ts_cl_root_bits = 0
                s.ts_cl_single = s.ts_cl_last
            } else {
                _ = try BBuildTable(s, 18, true)
            }
            var j := 0
            for j < s.ts_alpha {
                s.ts_lens[j] = 0
                j += 1
            }
            s.ts_sym = 0
            s.ts_prev_len = 8
            s.ts_rep = 0
            s.ts_rep_code = 0
            s.ts_space = 32768
            s.ts_nz = 0
            s.ts_state = BTsSymLens
            continue
        }
        if s.ts_state == BTsSymLens {
            for s.ts_sym < s.ts_alpha && s.ts_space > 0 {
                code := try BDecodeTable(s, r, true, 0, s.ts_cl_root_bits, s.ts_cl_single)
                if code < 16 {
                    s.ts_rep = 0
                    s.ts_rep_code = 0
                    s.ts_lens[s.ts_sym] = Trunc[u8](code)
                    s.ts_sym += 1
                    if code > 0 {
                        s.ts_prev_len = code
                        s.ts_nz += 1
                        s.ts_space -= (32768 >> code)
                        if s.ts_space < 0 {
                            fail BSetErr(s, BBCorrupt)
                        }
                    }
                } else {
                    s.ts_pending = code
                    s.ts_state = BTsSymRepExtra
                    break
                }
            }
            if s.ts_state == BTsSymRepExtra {
                continue
            }
            if s.ts_nz < 2 || s.ts_space != 0 {
                fail BSetErr(s, BBCorrupt)
            }
            t := try BBuildTable(s, s.ts_alpha, false)
            s.ts_state = BTsIdle
            return some(t)
        }
        if s.ts_state == BTsSymRepExtra {
            if s.ts_pending == 16 {
                extra := try BReadBits(s, r, 2)
                old := if s.ts_rep_code == 16 { s.ts_rep } else { 0 }
                nr := if old > 0 { 4 * (old - 2) + 3 + extra } else { 3 + extra }
                delta := nr - old
                s.ts_rep = nr
                s.ts_rep_code = 16
                if s.ts_sym + delta > s.ts_alpha {
                    fail BSetErr(s, BBCorrupt)
                }
                var j := 0
                for j < delta {
                    s.ts_lens[s.ts_sym] = Trunc[u8](s.ts_prev_len)
                    s.ts_sym += 1
                    s.ts_nz += 1
                    s.ts_space -= (32768 >> s.ts_prev_len)
                    if s.ts_space < 0 {
                        fail BSetErr(s, BBCorrupt)
                    }
                    j += 1
                }
            } else {
                extra := try BReadBits(s, r, 3)
                old := if s.ts_rep_code == 17 { s.ts_rep } else { 0 }
                nr := if old > 0 { 8 * (old - 2) + 3 + extra } else { 3 + extra }
                delta := nr - old
                s.ts_rep = nr
                s.ts_rep_code = 17
                if s.ts_sym + delta > s.ts_alpha {
                    fail BSetErr(s, BBCorrupt)
                }
                s.ts_sym += delta
            }
            s.ts_state = BTsSymLens
            continue
        }
        return none
    }
}

BInverseMtf(v: mut []u8) {
    var mtf: [256]u8 = [0; 256]
    var i := 0
    for i < 256 {
        mtf[i] = Trunc[u8](i)
        i += 1
    }
    n := v.Len()
    i = 0
    for i < n {
        idx := int(v[i])
        val := mtf[idx]
        v[i] = val
        var j := idx
        for j > 0 {
            mtf[j] = mtf[j - 1]
            j -= 1
        }
        mtf[0] = val
        i += 1
    }
}

BCmapSet(s: mut BState, is_dist: bool, idx: int, v: u8) {
    if is_dist {
        if cm := mut s.cmap_d {
            cm[idx] = v
        }
    } else {
        if cm := mut s.cmap_l {
            cm[idx] = v
        }
    }
}

BCmapGet(s: &BState, is_dist: bool, idx: int): u8 {
    if is_dist {
        if cm := &s.cmap_d {
            return cm[idx]
        }
    } else {
        if cm := &s.cmap_l {
            return cm[idx]
        }
    }
    return 0
}

BStartCmap(s: mut BState, size: int, ntrees: int) {
    s.cm_state = BCmRleFlag
    s.cm_size = size
    s.cm_ntrees = ntrees
    s.cm_rle_max = 0
    s.cm_idx = 0
}

// BStepCmap advances decoding the literal or distance context map.
BStepCmap(s: mut BState, r: mut Reader, is_dist: bool): ReadError!bool {
    for {
        if s.cm_state == BCmRleFlag {
            use_rle := try BReadBits(s, r, 1)
            if use_rle == 0 {
                s.cm_rle_max = 0
                BStartTree(s, s.cm_ntrees)
                s.cm_state = BCmTree
                continue
            }
            s.cm_state = BCmRleVal
            continue
        }
        if s.cm_state == BCmRleVal {
            rm1 := try BReadBits(s, r, 4)
            s.cm_rle_max = rm1 + 1
            BStartTree(s, s.cm_ntrees + s.cm_rle_max)
            s.cm_state = BCmTree
            continue
        }
        if s.cm_state == BCmTree {
            if t := try BStepTree(s, r) {
                s.cm_tree = t
                s.cm_state = BCmSyms
            }
            continue
        }
        if s.cm_state == BCmSyms {
            for s.cm_idx < s.cm_size {
                sym := try BDecodeSym(s, r, s.cm_tree)
                if sym == 0 {
                    BCmapSet(s, is_dist, s.cm_idx, 0)
                    s.cm_idx += 1
                } else if sym <= s.cm_rle_max {
                    s.cm_sym = sym
                    s.cm_state = BCmRleExtra
                    break
                } else {
                    BCmapSet(s, is_dist, s.cm_idx, Trunc[u8](sym - s.cm_rle_max))
                    s.cm_idx += 1
                }
            }
            if s.cm_state == BCmRleExtra {
                continue
            }
            s.cm_state = BCmImtf
            continue
        }
        if s.cm_state == BCmRleExtra {
            extra := try BReadBits(s, r, s.cm_sym)
            reps := (1 << s.cm_sym) + extra
            if s.cm_idx + reps > s.cm_size {
                fail BSetErr(s, BBCorrupt)
            }
            var j := 0
            for j < reps {
                BCmapSet(s, is_dist, s.cm_idx, 0)
                s.cm_idx += 1
                j += 1
            }
            s.cm_state = BCmSyms
            continue
        }
        if s.cm_state == BCmImtf {
            imtf := try BReadBits(s, r, 1)
            if imtf != 0 {
                if is_dist {
                    if cm := mut s.cmap_d {
                        BInverseMtf(mut cm[0..s.cm_size])
                    }
                } else {
                    if cm := mut s.cmap_l {
                        BInverseMtf(mut cm[0..s.cm_size])
                    }
                }
            }
            s.cm_state = BCmIdle
            return true
        }
        return true
    }
}
