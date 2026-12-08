// Why: a Brotli stream consists of meta-blocks whose framing and
// commands may span input chunks.
//
// What: stream and meta-block header parsing, block switching, and
// command execution into the sliding window.
//
// How: resume each phase in BState and stop when the output is full;
// copy from the window or the static dictionary as each command directs.

// BStepSwitch advances reading a block switch command for cat (0=L, 1=I, 2=D).
BStepSwitch(s: mut BState, r: mut Reader): ReadError!void {
    cat := s.sw_cat
    if s.sw_step == 0 {
        sym := try BDecodeSym(s, r, s.btype_trees[cat])
        var nb := 0
        if sym == 0 {
            nb = s.bprev[cat]
        } else if sym == 1 {
            nb = s.btype[cat] + 1
            if nb >= s.nbltypes[cat] {
                nb = 0
            }
        } else {
            nb = sym - 2
            if nb >= s.nbltypes[cat] {
                fail BSetErr(s, BBCorrupt)
            }
        }
        s.bprev[cat] = s.btype[cat]
        s.btype[cat] = nb
        s.sw_step = 1
    }
    if s.sw_step == 1 {
        s.sw_sym = try BDecodeSym(s, r, s.blen_trees[cat])
        s.sw_step = 2
    }
    extra := try BReadBits(s, r, int(BrBlkExtra[s.sw_sym]))
    s.blen[cat] = BrBlkBase[s.sw_sym] + extra
    s.sw_active = false
    s.sw_step = 0
}

// BSwitchDue reports whether the current block of category cat (0=L, 1=I,
// 2=D) is used up, so a block switch command precedes its next symbol. A
// category with one block type has no block switch codes: its single block
// spans the whole meta-block, however many symbols it holds, so its count is
// never consulted.
BSwitchDue(s: &BState, cat: int): bool {
    return s.nbltypes[cat] > 1 && s.blen[cat] == 0 && !s.sw_active
}

BStartSwitch(s: mut BState, cat: int) {
    s.sw_active = true
    s.sw_step = 0
    s.sw_cat = cat
}

// BEnsureWin ensures s.win can hold at least need_add additional bytes before wrapping.
BEnsureWin(s: mut BState, need_add: int): ReadError!void {
    if s.win_cap == s.win_max && s.win_cap > 0 {
        return
    }
    if s.total_written + need_add <= s.win_cap {
        return
    }
    var nc := if s.win_cap == 0 { BInitialWinCap } else { s.win_cap }
    for nc < s.total_written + need_add && nc < s.win_max {
        nc = nc * 2
    }
    if nc > s.win_max {
        nc = s.win_max
    }
    next := s.arena.Slice[u8](nc) else {
        fail BSetErr(s, BBOom)
    }
    if old := &s.win {
        if s.total_written > 0 {
            (mut next[0..s.total_written]).CopyFrom(old[0..s.total_written])
        }
    }
    s.win = some(next)
    s.win_cap = nc
}

// BContextIdL computes the 0..63 literal context ID from p1 and p2 (RFC 7.1).
BContextIdL(mode: u8, p1: u8, p2: u8): int {
    m := int(mode)
    if m == 0 {
        return int(p1 & 0x3F)
    }
    if m == 1 {
        return int(p1 >> 2)
    }
    if m == 2 {
        return int(BrLut0[int(p1)] | BrLut1[int(p2)])
    }
    return (int(BrLut2[int(p1)]) << 3) | int(BrLut2[int(p2)])
}

BEmitByte(s: mut BState, b: u8, dst: mut []u8, dst_off: int) {
    dst[dst_off] = b
    pos := s.total_written & (s.win_cap - 1)
    if w := mut s.win {
        w[pos] = b
    }
    s.p2 = s.p1
    s.p1 = b
    s.total_written += 1
    s.mb_written += 1
}

BWinGet(s: &BState, idx: int): u8 {
    if w := &s.win {
        return w[idx]
    }
    return 0
}

BTreeGet(s: &BState, idx: int): BTree {
    if ts := &s.trees {
        return ts[idx]
    }
    return BEmptyTree()
}

BTreeSet(s: mut BState, idx: int, t: BTree) {
    if ts := mut s.trees {
        ts[idx] = t
    }
}

BInitWindowSpec(s: mut BState, wbits: int): ReadError!void {
    ws := (1 << wbits) - 16
    if ws > s.win_limit {
        fail BSetErr(s, BBTooLarge)
    }
    s.wsize = ws
    s.win_max = 1 << wbits
    s.phase = BPMbStart
}

// BEnsureCmapCap ensures the literal or distance context map holds at
// least need entries, growing as BEnsureTreeCap does up to the 64 literal
// or 4 distance contexts of 256 block types.
BEnsureCmapCap(s: mut BState, is_dist: bool, need: int): ReadError!void {
    have := if is_dist { s.cmap_d_cap } else { s.cmap_l_cap }
    if have >= need {
        return
    }
    cap := BGrowCap(have, need, if is_dist { 4 * 256 } else { 64 * 256 })
    next := s.arena.Slice[u8](cap) else {
        fail BSetErr(s, BBOom)
    }
    if is_dist {
        s.cmap_d = some(next)
        s.cmap_d_cap = cap
    } else {
        s.cmap_l = some(next)
        s.cmap_l_cap = cap
    }
}

// BEnsureTreeCap ensures s.trees holds at least need descriptors. It
// grows to twice the old capacity or need, whichever is more, up to the
// 768 a meta-block can declare, so meta-blocks that each declare more
// trees leave at most twice the largest array in the arena.
BEnsureTreeCap(s: mut BState, need: int): ReadError!void {
    if s.trees_cap >= need {
        return
    }
    cap := BGrowCap(s.trees_cap, need, BMaxTrees)
    next := s.arena.Slice[BTree](cap) else {
        fail BSetErr(s, BBOom)
    }
    s.trees = some(next)
    s.trees_cap = cap
}

// BGrowCap is the capacity a buffer of cap entries grows to for need:
// twice cap or need, whichever is more, but at most max when need is.
BGrowCap(cap: int, need: int, max: int): int {
    var c := 2 * cap
    if c < need {
        c = need
    }
    if c > max && need <= max {
        c = max
    }
    return c
}

BFinishMetaBlock(s: mut BState) {
    s.phase = if s.is_last { BPTailAlign } else { BPMbStart }
}

// BStepUncompCopy copies raw literal bytes from an uncompressed meta-block.
BStepUncompCopy(s: mut BState, r: mut Reader, dst: mut []u8, dp: mut int): ReadError!bool {
    dcap := dst.Len()
    for s.mb_written < s.mlen {
        if *dp == dcap {
            return true
        }
        rem := s.mlen - s.mb_written
        avail := dcap - *dp
        take := if rem < avail { rem } else { avail }
        try BEnsureWin(s, take)
        var i := 0
        for i < take {
            b := try BConsumeAlignedByte(s, r)
            BEmitByte(s, b, dst, *dp)
            *dp += 1
            i += 1
        }
    }
    s.phase = BPMbStart
    return false
}

// BStepHeader advances meta-block header parsing after MNIBBLES > 0.
BStepHeader(s: mut BState, r: mut Reader): ReadError!void {
    if s.phase == BPHdrCat {
        for s.hdr_cat < 3 {
            cat := s.hdr_cat
            if s.hdr_sub == 0 {
                nb := try BReadVlc(s, r)
                s.nbltypes[cat] = nb
                s.btype[cat] = 0
                s.bprev[cat] = 1
                if nb == 1 {
                    // One block type: no switch codes follow, and BSwitchDue
                    // never ends this block.
                    s.blen[cat] = 16777216
                    s.hdr_cat += 1
                    continue
                }
                BStartTree(s, nb + 2)
                s.hdr_sub = 1
            }
            if s.hdr_sub == 1 {
                if t := try BStepTree(s, r) {
                    s.btype_trees[cat] = t
                    BStartTree(s, 26)
                    s.hdr_sub = 2
                } else {
                    continue
                }
            }
            if s.hdr_sub == 2 {
                if t := try BStepTree(s, r) {
                    s.blen_trees[cat] = t
                    s.hdr_sub = 3
                } else {
                    continue
                }
            }
            if s.hdr_sub == 3 {
                s.sw_sym = try BDecodeSym(s, r, s.blen_trees[cat])
                s.hdr_sub = 4
            }
            extra := try BReadBits(s, r, int(BrBlkExtra[s.sw_sym]))
            s.blen[cat] = BrBlkBase[s.sw_sym] + extra
            s.hdr_sub = 0
            s.hdr_cat += 1
        }
        s.phase = BPHdrDistParams
        return
    }
    if s.phase == BPHdrDistParams {
        v := try BReadBits(s, r, 6)
        s.npostfix = v & 3
        s.ndirect = (v >> 2) << s.npostfix
        s.dist_alpha = 16 + s.ndirect + (48 << s.npostfix)
        s.cmode_i = 0
        s.phase = BPHdrCmodes
        return
    }
    if s.phase == BPHdrCmodes {
        for s.cmode_i < s.nbltypes[0] {
            m := try BReadBits(s, r, 2)
            s.cmode[s.cmode_i] = Trunc[u8](m)
            s.cmode_i += 1
        }
        s.phase = BPHdrNTreesL
        return
    }
    if s.phase == BPHdrNTreesL {
        nt := try BReadVlc(s, r)
        s.ntrees_l = nt
        cm_sz := 64 * s.nbltypes[0]
        try BEnsureCmapCap(s, false, cm_sz)
        if nt == 1 {
            if cm := mut s.cmap_l {
                var j := 0
                for j < cm_sz {
                    cm[j] = 0
                    j += 1
                }
            }
            s.phase = BPHdrNTreesD
        } else {
            BStartCmap(s, cm_sz, nt)
            s.phase = BPHdrCmapL
        }
        return
    }
    if s.phase == BPHdrCmapL {
        done := try BStepCmap(s, r, false)
        if done {
            s.phase = BPHdrNTreesD
        }
        return
    }
    if s.phase == BPHdrNTreesD {
        nt := try BReadVlc(s, r)
        s.ntrees_d = nt
        cm_sz := 4 * s.nbltypes[2]
        try BEnsureCmapCap(s, true, cm_sz)
        if nt == 1 {
            if cm := mut s.cmap_d {
                var j := 0
                for j < cm_sz {
                    cm[j] = 0
                    j += 1
                }
            }
            s.tree_total = s.ntrees_l + s.nbltypes[1] + s.ntrees_d
            s.tree_idx = 0
            try BEnsureTreeCap(s, s.tree_total)
            BStartTree(s, 256)
            s.phase = BPHdrTrees
        } else {
            BStartCmap(s, cm_sz, nt)
            s.phase = BPHdrCmapD
        }
        return
    }
    if s.phase == BPHdrCmapD {
        done := try BStepCmap(s, r, true)
        if done {
            s.tree_total = s.ntrees_l + s.nbltypes[1] + s.ntrees_d
            s.tree_idx = 0
            try BEnsureTreeCap(s, s.tree_total)
            BStartTree(s, 256)
            s.phase = BPHdrTrees
        }
        return
    }
    for s.tree_idx < s.tree_total {
        if t := try BStepTree(s, r) {
            BTreeSet(s, s.tree_idx, t)
            s.tree_idx += 1
            if s.tree_idx < s.tree_total {
                alpha := if s.tree_idx < s.ntrees_l {
                    256
                } else if s.tree_idx < s.ntrees_l + s.nbltypes[1] {
                    704
                } else {
                    s.dist_alpha
                }
                BStartTree(s, alpha)
            }
        }
    }
    s.phase = BPDataIaC
}

// BStepStreamAndMb handles stream WBITS and meta-block framing headers.
BStepStreamAndMb(s: mut BState, r: mut Reader, dst: mut []u8, dp: mut int): ReadError!bool {
    if s.phase == BPWbits0 {
        b0 := try BReadBits(s, r, 1)
        if b0 == 0 {
            try BInitWindowSpec(s, 16)
        } else {
            s.phase = BPWbits1
        }
        return false
    }
    if s.phase == BPWbits1 {
        v := try BReadBits(s, r, 3)
        if v != 0 {
            try BInitWindowSpec(s, 17 + v)
        } else {
            s.phase = BPWbits2
        }
        return false
    }
    if s.phase == BPWbits2 {
        v := try BReadBits(s, r, 3)
        if v == 1 {
            fail BSetErr(s, BBCorrupt)
        }
        wb := if v == 0 { 17 } else { 8 + v }
        try BInitWindowSpec(s, wb)
        return false
    }
    if s.phase == BPMbStart {
        s.is_last = (try BReadBits(s, r, 1)) != 0
        s.phase = if s.is_last { BPMbEmptyFlag } else { BPMbMnibbles }
        return false
    }
    if s.phase == BPMbEmptyFlag {
        empty := try BReadBits(s, r, 1)
        s.phase = if empty != 0 { BPTailAlign } else { BPMbMnibbles }
        return false
    }
    if s.phase == BPMbMnibbles {
        m := try BReadBits(s, r, 2)
        if m == 3 {
            s.mnibbles = 0
            s.phase = BPMbMetaFlags
        } else {
            s.mnibbles = 4 + m
            s.phase = BPMbMlen
        }
        return false
    }
    if s.phase == BPMbMetaFlags {
        f := try BReadBits(s, r, 3)
        if (f & 1) != 0 {
            fail BSetErr(s, BBCorrupt)
        }
        s.mskip_bytes = f >> 1
        if s.mskip_bytes == 0 {
            s.mskip_len = 0
            s.phase = BPMbMetaAlign
        } else {
            s.phase = BPMbMetaLen
        }
        return false
    }
    if s.phase == BPMbMetaLen {
        v := try BReadBits(s, r, s.mskip_bytes * 8)
        if s.mskip_bytes > 1 && (v >> ((s.mskip_bytes - 1) * 8)) == 0 {
            fail BSetErr(s, BBCorrupt)
        }
        s.mskip_len = v + 1
        s.phase = BPMbMetaAlign
        return false
    }
    if s.phase == BPMbMetaAlign {
        try BDropAlign(s)
        s.phase = BPMbMetaSkip
        return false
    }
    if s.phase == BPMbMetaSkip {
        for s.mskip_len > 0 {
            _ = try BConsumeAlignedByte(s, r)
            s.mskip_len -= 1
        }
        s.phase = if s.is_last { BPDone } else { BPMbStart }
        return false
    }
    if s.phase == BPMbMlen {
        v := try BReadBits(s, r, s.mnibbles * 4)
        if s.mnibbles > 4 && ((v >> ((s.mnibbles - 1) * 4)) & 15) == 0 {
            fail BSetErr(s, BBCorrupt)
        }
        s.mlen = v + 1
        s.mb_written = 0
        if s.is_last {
            s.pool_used = 0
            s.hdr_cat = 0
            s.hdr_sub = 0
            s.phase = BPHdrCat
        } else {
            s.phase = BPMbUncompFlag
        }
        return false
    }
    if s.phase == BPMbUncompFlag {
        u := try BReadBits(s, r, 1)
        if u != 0 {
            s.phase = BPMbUncompAlign
        } else {
            s.pool_used = 0
            s.hdr_cat = 0
            s.hdr_sub = 0
            s.phase = BPHdrCat
        }
        return false
    }
    if s.phase == BPMbUncompAlign {
        try BDropAlign(s)
        s.phase = BPMbUncompCopy
        return false
    }
    return try BStepUncompCopy(s, r, dst, dp)
}

// BPrepareCopy resolves backward copy vs static dictionary lookup after dist is known.
BPrepareCopy(s: mut BState, push_dist: bool): ReadError!void {
    max_b := if s.total_written < s.wsize { s.total_written } else { s.wsize }
    if s.dist <= max_b {
        if push_dist {
            s.dist_rb[s.rb_idx & 3] = s.dist
            s.rb_idx = (s.rb_idx + 1) & 3
        }
        if s.clen > s.mlen - s.mb_written {
            fail BSetErr(s, BBCorrupt)
        }
        s.rem_copy = s.clen
        s.copy_dist = s.dist
        s.phase = BPDataBackCopy
        return
    }
    if s.clen < 4 || s.clen > 24 {
        fail BSetErr(s, BBCorrupt)
    }
    word_id := s.dist - (max_b + 1)
    ndb := int(BrNdBits[s.clen])
    idx := word_id & ((1 << ndb) - 1)
    tid := word_id >> ndb
    if tid > 120 {
        fail BSetErr(s, BBCorrupt)
    }
    xlen := BrApplyTransform(BrDictWord(s.clen, idx), tid, mut s.xform_buf)
    if xlen > s.mlen - s.mb_written {
        fail BSetErr(s, BBCorrupt)
    }
    s.xform_len = xlen
    s.xform_off = 0
    s.phase = BPDataDictCopy
}

// BStepCommand advances meta-block data decoding; returns true only when dst is full.
BStepCommand(s: mut BState, r: mut Reader, dst: mut []u8, dp: mut int): ReadError!bool {
    dcap := dst.Len()
    if s.phase == BPDataIaC {
        if BSwitchDue(&*s, 1) {
            BStartSwitch(s, 1)
        }
        if s.sw_active {
            try BStepSwitch(s, r)
        }
        s.blen[1] -= 1
        iac := try BDecodeSym(s, r, BTreeGet(&*s, s.ntrees_l + s.btype[1]))
        cell := iac >> 6
        s.ins_code = int(BrIacInsOff[cell]) + ((iac >> 3) & 7)
        s.copy_code = int(BrIacCopyOff[cell]) + (iac & 7)
        s.zero_dist = iac < 128
        s.phase = BPDataInsExtra
        return false
    }
    if s.phase == BPDataInsExtra {
        extra := try BReadBits(s, r, int(BrInsExtra[s.ins_code]))
        s.rem_lit = BrInsBase[s.ins_code] + extra
        s.phase = BPDataCopyExtra
        return false
    }
    if s.phase == BPDataCopyExtra {
        extra := try BReadBits(s, r, int(BrCopyExtra[s.copy_code]))
        s.clen = BrCopyBase[s.copy_code] + extra
        if s.rem_lit > s.mlen - s.mb_written {
            fail BSetErr(s, BBCorrupt)
        }
        s.phase = BPDataLitLoop
        return false
    }
    if s.phase == BPDataLitLoop {
        for s.rem_lit > 0 {
            if *dp == dcap {
                return true
            }
            if BSwitchDue(&*s, 0) {
                BStartSwitch(s, 0)
            }
            if s.sw_active {
                try BStepSwitch(s, r)
            }
            cid := BContextIdL(s.cmode[s.btype[0]], s.p1, s.p2)
            tid := int(BCmapGet(&*s, false, 64 * s.btype[0] + cid))
            lit := try BDecodeSym(s, r, BTreeGet(&*s, tid))
            s.blen[0] -= 1
            s.rem_lit -= 1
            try BEnsureWin(s, 1)
            BEmitByte(s, Trunc[u8](lit), dst, *dp)
            *dp += 1
        }
        if s.mb_written == s.mlen {
            BFinishMetaBlock(s)
            return false
        }
        if s.zero_dist {
            s.dist = s.dist_rb[(s.rb_idx - 1) & 3]
            try BPrepareCopy(s, false)
        } else {
            s.phase = BPDataDistSym
        }
        return false
    }
    if s.phase == BPDataDistSym {
        if BSwitchDue(&*s, 2) {
            BStartSwitch(s, 2)
        }
        if s.sw_active {
            try BStepSwitch(s, r)
        }
        s.blen[2] -= 1
        cid_d := if s.clen > 4 { 3 } else { s.clen - 2 }
        tid := int(BCmapGet(&*s, true, 4 * s.btype[2] + cid_d))
        dcode := try BDecodeSym(s, r, BTreeGet(&*s, s.ntrees_l + s.nbltypes[1] + tid))
        if dcode < 16 {
            if dcode < 4 {
                s.dist = s.dist_rb[(s.rb_idx - 1 - dcode) & 3]
            } else {
                slot := if dcode < 10 { s.rb_idx - 1 } else { s.rb_idx - 2 }
                s.dist = s.dist_rb[slot & 3] + BrShortDelta[dcode - 4]
            }
            if s.dist <= 0 {
                fail BSetErr(s, BBCorrupt)
            }
            try BPrepareCopy(s, dcode != 0)
            return false
        }
        if dcode < 16 + s.ndirect {
            s.dist = dcode - 15
            try BPrepareCopy(s, true)
            return false
        }
        dc := dcode - 16 - s.ndirect
        s.ndistbits = 1 + (dc >> (s.npostfix + 1))
        s.dist_hcode = dc >> s.npostfix
        s.dist_lcode = dc & ((1 << s.npostfix) - 1)
        s.phase = BPDataDistExtra
        return false
    }
    if s.phase == BPDataDistExtra {
        dextra := try BReadBits(s, r, s.ndistbits)
        off := ((2 + (s.dist_hcode & 1)) << s.ndistbits) - 4
        s.dist = ((off + dextra) << s.npostfix) + s.dist_lcode + s.ndirect + 1
        try BPrepareCopy(s, true)
        return false
    }
    if s.phase == BPDataBackCopy {
        if s.rem_copy > 0 {
            if *dp == dcap {
                return true
            }
            avail := dcap - *dp
            take := if s.rem_copy < avail { s.rem_copy } else { avail }
            try BEnsureWin(s, take)
            mask := s.win_cap - 1
            var j := 0
            for j < take {
                b := BWinGet(&*s, (s.total_written - s.copy_dist) & mask)
                BEmitByte(s, b, dst, *dp)
                *dp += 1
                j += 1
            }
            s.rem_copy -= take
            if s.rem_copy > 0 {
                return true
            }
        }
        if s.mb_written == s.mlen {
            BFinishMetaBlock(s)
        } else {
            s.phase = BPDataIaC
        }
        return false
    }
    // BPDataDictCopy
    if s.xform_off < s.xform_len {
        if *dp == dcap {
            return true
        }
        avail := dcap - *dp
        rem := s.xform_len - s.xform_off
        take := if rem < avail { rem } else { avail }
        try BEnsureWin(s, take)
        var j := 0
        for j < take {
            BEmitByte(s, s.xform_buf[s.xform_off], dst, *dp)
            s.xform_off += 1
            *dp += 1
            j += 1
        }
        if s.xform_off < s.xform_len {
            return true
        }
    }
    if s.mb_written == s.mlen {
        BFinishMetaBlock(s)
    } else {
        s.phase = BPDataIaC
    }
    return false
}
