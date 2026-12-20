// Why: decode WebP lossy (VP8) keyframes in pure safe Mk following RFC 6386,
// including bool arithmetic coding, WHT, 4x4 IDCT, intra 16x16/8x8/4x4
// prediction, and BT.601 YUV420-to-RGB8 conversion under bounded dimensions.
//
// What: DecodeVp8Chunk (called by webp.mk over a VP8 chunk payload).
//
// How: parses frame tag and partition 0 header, decodes macroblock modes from
// partition 0 and DCT tokens from per-row token partitions, reconstructs planes,
// and converts YUV to RGB8.

import std.image

plain view struct Vp8Bool {
    data: []u8
    pos: int
    range: u32
    value: u32
    bit_count: int
}

NewVp8Bool(data: []u8): image.Error!Vp8Bool from data {
    if data.Len() < 1 {
        fail image.Invalid(why: image.Why.Truncated)
    }
    b0 := u32(data[0])
    b1 := if data.Len() > 1 { u32(data[1]) } else { 0 }
    // The second byte may already be the arithmetic coder's zero lookahead.
    pos := 2
    return Vp8Bool(
        data,
        pos,
        range: 255,
        value: (b0 << 8) | b1,
        bit_count: 8,
    )
}

Vp8Bool.ReadBit(mut self, prob: u8): int {
    split := 1 + (((self.range - 1) * u32(prob)) >> 8)
    bigsplit := split << 8
    var bit := 0
    if self.value >= bigsplit {
        self.range -= split
        self.value -= bigsplit
        bit = 1
    } else {
        self.range = split
    }
    for self.range < 128 {
        self.range <<= 1
        self.value <<= 1
        self.bit_count -= 1
        if self.bit_count == 0 {
            if self.pos < self.data.Len() {
                self.value |= u32(self.data[self.pos])
            }
            self.pos += 1
            self.bit_count = 8
        }
    }
    return bit
}

// The decoder looks ahead by one byte. Once that zero byte has also
// been consumed, more arithmetic symbols would invent token data.
Vp8Bool.Check(&self): image.Error!void {
    if self.pos > self.data.Len() + 1 {
        fail image.Invalid(why: image.Why.Truncated)
    }
}

Vp8Bool.ReadBits(mut self, n: int): int {
    var v := 0
    for _ in 0..n {
        v = (v << 1) | self.ReadBit(128)
    }
    return v
}

Vp8Bool.ReadSigned(mut self, n: int): i32 {
    v := self.ReadBits(n)
    if self.ReadBit(128) != 0 {
        return -Trunc[i32](v)
    }
    return Trunc[i32](v)
}

ClampQi(q: i32): int {
    if q < 0 {
        return 0
    }
    if q > 127 {
        return 127
    }
    return Cast[int](q)
}

struct Vp8Dequant {
    y1_dc: i32
    y1_ac: i32
    y2_dc: i32
    y2_ac: i32
    uv_dc: i32
    uv_ac: i32
}

/// DecodeVp8Chunk decodes a VP8 lossy keyframe chunk into an RGB8 Image under limits.
export DecodeVp8Chunk(a: &Arena, chunk: []u8, limits: Limits): image.Error!image.Image from a {
    if chunk.Len() < 10 {
        fail image.Invalid(why: image.Why.Truncated)
    }
    tag := u32(chunk[0]) | (u32(chunk[1]) << 8) | (u32(chunk[2]) << 16)
    is_key := (tag & 1) == 0
    if !is_key {
        fail image.Unsupported
    }
    first_part_len := Cast[int](tag >> 5)
    if chunk[3] != 0x9D || chunk[4] != 0x01 || chunk[5] != 0x2A {
        fail image.Invalid(why: image.Why.BadSignature)
    }
    w := (try ReadU16LE(chunk, 6)) & 0x3FFF
    h := (try ReadU16LE(chunk, 8)) & 0x3FFF
    out_bytes := try CheckImageDims(w, h, 3, limits)

    p0_start := 10
    p0_end := p0_start + first_part_len
    if p0_end > chunk.Len() {
        fail image.Invalid(why: image.Why.Truncated)
    }

    var b0 := try NewVp8Bool(chunk[p0_start..p0_end])
    // Color space and clamping (keyframe only).
    _ = b0.ReadBit(128)
    _ = b0.ReadBit(128)

    // Segmentation header.
    use_seg := b0.ReadBit(128) != 0
    var seg_abs := false
    var seg_filter: [4]int = Zero()
    var seg_q: [4]i32 = [0; 4]
    var seg_probs: [3]u8 = [255; 3]
    var update_mb_seg_map := false
    if use_seg {
        update_mb_seg_map = b0.ReadBit(128) != 0
        upd_data := b0.ReadBit(128) != 0
        if upd_data {
            seg_abs = b0.ReadBit(128) != 0
            for i in 0..4 {
                if b0.ReadBit(128) != 0 {
                    seg_q[i] = b0.ReadSigned(7)
                }
            }
            for i in 0..4 {
                if b0.ReadBit(128) != 0 {
                    seg_filter[i] = int(b0.ReadSigned(6))
                }
            }
        }
        if update_mb_seg_map {
            for i in 0..3 {
                if b0.ReadBit(128) != 0 {
                    seg_probs[i] = Trunc[u8](b0.ReadBits(8))
                }
            }
        }
    }

    filter := ReadVp8Filter(mut b0)

    // Token partitions (RFC 6386 allows 1, 2, 4, or 8 partitions).
    part_log2 := b0.ReadBits(2)
    num_parts := 1 << part_log2
    sz_bytes := (num_parts - 1) * 3
    if p0_end + sz_bytes > chunk.Len() {
        fail image.Invalid(why: image.Why.Truncated)
    }
    var part_dec: [8]Vp8Bool = [b0; 8]
    var p_off := p0_end + sz_bytes
    for i in 0..num_parts - 1 {
        so := p0_end + i * 3
        psz := Cast[int](u32(chunk[so]) | (u32(chunk[so + 1]) << 8) | (u32(chunk[so + 2]) << 16))
        if p_off + psz > chunk.Len() {
            fail image.Invalid(why: image.Why.Truncated)
        }
        part_dec[i] = try NewVp8Bool(chunk[p_off..p_off + psz])
        p_off += psz
    }
    part_dec[num_parts - 1] = try NewVp8Bool(chunk[p_off..])

    // Quantizer indices.
    y_ac_qi := Trunc[i32](b0.ReadBits(7))
    var y_dc_d: i32 = 0
    var y2_dc_d: i32 = 0
    var y2_ac_d: i32 = 0
    var uv_dc_d: i32 = 0
    var uv_ac_d: i32 = 0
    if b0.ReadBit(128) != 0 { y_dc_d = b0.ReadSigned(4) }
    if b0.ReadBit(128) != 0 { y2_dc_d = b0.ReadSigned(4) }
    if b0.ReadBit(128) != 0 { y2_ac_d = b0.ReadSigned(4) }
    if b0.ReadBit(128) != 0 { uv_dc_d = b0.ReadSigned(4) }
    if b0.ReadBit(128) != 0 { uv_ac_d = b0.ReadSigned(4) }

    var dequants: [4]Vp8Dequant = Zero()
    for s in 0..4 {
        qi := if !use_seg {
            y_ac_qi
        } else if seg_abs {
            seg_q[s]
        } else {
            y_ac_qi + seg_q[s]
        }
        uv_dc_v := Vp8DcQ[ClampQi(qi + uv_dc_d)]
        y2_ac_v := (Vp8AcQ[ClampQi(qi + y2_ac_d)] * 155) / 100
        dequants[s] = Vp8Dequant(
            y1_dc: Vp8DcQ[ClampQi(qi + y_dc_d)],
            y1_ac: Vp8AcQ[ClampQi(qi)],
            y2_dc: Vp8DcQ[ClampQi(qi + y2_dc_d)] * 2,
            y2_ac: if y2_ac_v < 8 { 8 } else { y2_ac_v },
            uv_dc: if uv_dc_v > 132 { 132 } else { uv_dc_v },
            uv_ac: Vp8AcQ[ClampQi(qi + uv_ac_d)],
        )
    }

    _ = b0.ReadBit(128) // refresh_entropy_probs

    var cprobs := Vp8DefaultCoeffProbs
    for pl in 0..4 {
        for bd in 0..8 {
            for ctx in 0..3 {
                for nd in 0..11 {
                    if b0.ReadBit(Vp8CoeffUpdateProbs[pl][bd][ctx][nd]) != 0 {
                        cprobs[pl][bd][ctx][nd] = Trunc[u8](b0.ReadBits(8))
                    }
                }
            }
        }
    }

    has_skip := b0.ReadBit(128) != 0
    var prob_skip: u8 = 0
    if has_skip {
        prob_skip = Trunc[u8](b0.ReadBits(8))
    }

    try b0.Check()
    mb_w := (w + 15) >> 4
    mb_h := (h + 15) >> 4
    yw := mb_w * 16
    yh := mb_h * 16
    cw := mb_w * 8
    ch := mb_h * 8
    var scratch := try a.Sub()
    defer scratch.Free()
    controls := try scratch.Slice[u8](if filter.level == 0 { 0 } else { mb_w * mb_h })
    y_plane := try scratch.Slice[u8](yw * yh)
    u_plane := try scratch.Slice[u8](cw * ch)
    v_plane := try scratch.Slice[u8](cw * ch)

    // Nonzero context tracking arrays (top row across MBs + left per MB).
    top_nz_y := try scratch.Slice[u8](mb_w * 4)
    top_nz_u := try scratch.Slice[u8](mb_w * 2)
    top_nz_v := try scratch.Slice[u8](mb_w * 2)
    top_nz_y2 := try scratch.Slice[u8](mb_w)
    top_bmode := try scratch.Slice[u8](mb_w * 4)

    for my in 0..mb_h {
        var left_nz_y: [4]u8 = [0; 4]
        var left_nz_u: [2]u8 = [0; 2]
        var left_nz_v: [2]u8 = [0; 2]
        var left_nz_y2: u8 = 0
        var left_bmode: [4]u8 = [0; 4]
        pidx := my & (num_parts - 1)

        for mx in 0..mb_w {
            var seg := 0
            if use_seg && update_mb_seg_map {
                seg = if b0.ReadBit(seg_probs[0]) == 0 {
                    b0.ReadBit(seg_probs[1])
                } else {
                    2 + b0.ReadBit(seg_probs[2])
                }
            }
            dq := dequants[seg]
            skip := if has_skip { b0.ReadBit(prob_skip) != 0 } else { false }

            // Decode Y prediction mode from Partition 0.
            y_mode := ReadYMode(mut b0)
            var b_modes: [16]int = [0; 16]
            if y_mode == 4 {
                for by in 0..4 {
                    for bx in 0..4 {
                        tm := Cast[int](if by == 0 { top_bmode[mx * 4 + bx] } else { Trunc[u8](b_modes[(by - 1) * 4 + bx]) })
                        lm := Cast[int](if bx == 0 { left_bmode[by] } else { Trunc[u8](b_modes[by * 4 + bx - 1]) })
                        bm := ReadBMode(mut b0, &Vp8KfBModeProbs[tm][lm])
                        b_modes[by * 4 + bx] = bm
                    }
                }
                for bx in 0..4 {
                    top_bmode[mx * 4 + bx] = Trunc[u8](b_modes[12 + bx])
                }
                for by in 0..4 {
                    left_bmode[by] = Trunc[u8](b_modes[by * 4 + 3])
                }
            } else {
                mode_to_b: [4]u8 = [0, 2, 3, 1]
                bm := mode_to_b[y_mode]
                for bx in 0..4 {
                    top_bmode[mx * 4 + bx] = bm
                }
                for by in 0..4 {
                    left_bmode[by] = bm
                }
            }

            uv_mode := ReadUvMode(mut b0)
            try b0.Check()

            var y2_dc: [16]i32 = [0; 16]
            var y_coeffs: [256]i32 = [0; 256]
            var u_coeffs: [64]i32 = [0; 64]
            var v_coeffs: [64]i32 = [0; 64]

            var residual := false
            if !skip {
                var td := part_dec[pidx]
                if y_mode != 4 {
                    var wht_in: [16]i32 = [0; 16]
                    ctx0 := Cast[int](top_nz_y2[mx]) + Cast[int](left_nz_y2)
                    nz2 := DecodeVp8Block(
                        mut td,
                        &cprobs,
                        1,
                        0,
                        ctx0,
                        dq.y2_dc,
                        dq.y2_ac,
                        mut wht_in,
                    )
                    top_nz_y2[mx] = nz2
                    left_nz_y2 = nz2
                    Wht4x4(&wht_in, mut y2_dc)
                }
                y_plane_type := if y_mode == 4 { 3 } else { 0 }
                first_y_k := if y_mode == 4 { 0 } else { 1 }
                for by in 0..4 {
                    for bx in 0..4 {
                        bi := by * 4 + bx
                        ctx := Cast[int](top_nz_y[mx * 4 + bx]) + Cast[int](left_nz_y[by])
                        var blk: [16]i32 = [0; 16]
                        nz := DecodeVp8Block(
                            mut td,
                            &cprobs,
                            y_plane_type,
                            first_y_k,
                            ctx,
                            dq.y1_dc,
                            dq.y1_ac,
                            mut blk,
                        )
                        if y_mode != 4 {
                            blk[0] = y2_dc[bi]
                        }
                        if nz != 0 || blk[0] != 0 { residual = true }
                        top_nz_y[mx * 4 + bx] = nz
                        left_nz_y[by] = nz
                        bo := bi * 16
                        for k in 0..16 {
                            y_coeffs[bo + k] = blk[k]
                        }
                    }
                }
                for cy in 0..2 {
                    for cx in 0..2 {
                        bi := cy * 2 + cx
                        ctx := Cast[int](top_nz_u[mx * 2 + cx]) + Cast[int](left_nz_u[cy])
                        var blk: [16]i32 = [0; 16]
                        nz := DecodeVp8Block(
                            mut td,
                            &cprobs,
                            2,
                            0,
                            ctx,
                            dq.uv_dc,
                            dq.uv_ac,
                            mut blk,
                        )
                        if nz != 0 { residual = true }
                        top_nz_u[mx * 2 + cx] = nz
                        left_nz_u[cy] = nz
                        bo := bi * 16
                        for k in 0..16 {
                            u_coeffs[bo + k] = blk[k]
                        }
                    }
                }
                for cy in 0..2 {
                    for cx in 0..2 {
                        bi := cy * 2 + cx
                        ctx := Cast[int](top_nz_v[mx * 2 + cx]) + Cast[int](left_nz_v[cy])
                        var blk: [16]i32 = [0; 16]
                        nz := DecodeVp8Block(
                            mut td,
                            &cprobs,
                            2,
                            0,
                            ctx,
                            dq.uv_dc,
                            dq.uv_ac,
                            mut blk,
                        )
                        if nz != 0 { residual = true }
                        top_nz_v[mx * 2 + cx] = nz
                        left_nz_v[cy] = nz
                        bo := bi * 16
                        for k in 0..16 {
                            v_coeffs[bo + k] = blk[k]
                        }
                    }
                }
                try td.Check()
                part_dec[pidx] = td
            } else {
                if y_mode != 4 {
                    top_nz_y2[mx] = 0
                    left_nz_y2 = 0
                }
                for k in 0..4 {
                    top_nz_y[mx * 4 + k] = 0
                    left_nz_y[k] = 0
                }
                for k in 0..2 {
                    top_nz_u[mx * 2 + k] = 0
                    left_nz_u[k] = 0
                    top_nz_v[mx * 2 + k] = 0
                    left_nz_v[k] = 0
                }
            }

            if filter.level != 0 {
                controls[my * mb_w + mx] = filter.Control(
                    seg_filter[seg],
                    seg_abs,
                    y_mode == 4,
                    residual,
                )
            }

            // Reconstruct Y macroblock (16x16 or 4x4 B_PRED).
            if y_mode != 4 {
                PredictPlane16(y_plane, yw, mx * 16, my * 16, y_mode)
                for by in 0..4 {
                    for bx in 0..4 {
                        bo := (by * 4 + bx) * 16
                        AddIdct4x4(
                            y_coeffs[bo..bo + 16],
                            y_plane,
                            yw,
                            mx * 16 + bx * 4,
                            my * 16 + by * 4,
                        )
                    }
                }
            } else {
                for by in 0..4 {
                    for bx in 0..4 {
                        bi := by * 4 + bx
                        PredictBlock4(
                            y_plane,
                            yw,
                            mx * 16 + bx * 4,
                            my * 16 + by * 4,
                            bx == 3 && by > 0,
                            b_modes[bi],
                        )
                        bo := bi * 16
                        AddIdct4x4(
                            y_coeffs[bo..bo + 16],
                            y_plane,
                            yw,
                            mx * 16 + bx * 4,
                            my * 16 + by * 4,
                        )
                    }
                }
            }

            // Reconstruct U and V 8x8 macroblocks.
            PredictPlane8(u_plane, cw, mx * 8, my * 8, uv_mode)
            PredictPlane8(v_plane, cw, mx * 8, my * 8, uv_mode)
            for cy in 0..2 {
                for cx in 0..2 {
                    bo := (cy * 2 + cx) * 16
                    AddIdct4x4(u_coeffs[bo..bo + 16], u_plane, cw, mx * 8 + cx * 4, my * 8 + cy * 4)
                    AddIdct4x4(v_coeffs[bo..bo + 16], v_plane, cw, mx * 8 + cx * 4, my * 8 + cy * 4)
                }
            }
        }
    }

    if filter.level != 0 {
        filter.Apply(y_plane, 16, mb_w, mb_h, controls[..])
        if !filter.simple {
            filter.Apply(u_plane, 8, mb_w, mb_h, controls[..])
            filter.Apply(v_plane, 8, mb_w, mb_h, controls[..])
        }
    }
    out := try a.Slice[u8](out_bytes)
    Vp8Rgb(out, w, h, y_plane[..], u_plane[..], v_plane[..], yw)
    return image.Image(width: w, height: h, pixels: image.Pixels.Rgb8, data: out[..])
}

ReadYMode(b: mut Vp8Bool): int {
    if b.ReadBit(Vp8YModeProbs[0]) == 0 {
        return 4 // B_PRED
    }
    // In the 16 by 16 subtree the next bit selects a pair of modes.
    if b.ReadBit(Vp8YModeProbs[1]) == 0 {
        return b.ReadBit(Vp8YModeProbs[2]) // DC or vertical
    }
    return 2 + b.ReadBit(Vp8YModeProbs[3]) // horizontal or true motion
}

ReadUvMode(b: mut Vp8Bool): int {
    if b.ReadBit(Vp8UvModeProbs[0]) == 0 {
        return 0
    }
    if b.ReadBit(Vp8UvModeProbs[1]) == 0 {
        return 1
    }
    if b.ReadBit(Vp8UvModeProbs[2]) == 0 {
        return 2
    }
    return 3
}

ReadBMode(b: mut Vp8Bool, probs: &[9]u8): int {
    var i := 0
    for {
        bit := b.ReadBit(probs[i >> 1])
        v := Vp8BModeTree[i + bit]
        if v <= 0 {
            return -Cast[int](v) - 1
        }
        i = Cast[int](v)
    }
}

ReadExtraCat(b: mut Vp8Bool, cat_probs: []u8, base: int): int {
    var v := 0
    for p in cat_probs {
        v = (v << 1) | b.ReadBit(p)
    }
    return base + v
}

DecodeVp8Block(
    b: mut Vp8Bool,
    cprobs: &[4][8][3][11]u8,
    plane: int,
    first_k: int,
    ctx0: int,
    dc_q: i32,
    ac_q: i32,
    out: mut [16]i32,
): u8 {
    var k := first_k
    var ctx := ctx0
    var has_nz: u8 = 0
    for k < 16 {
        band := Vp8CoeffBands[k]
        var ps := &cprobs[plane][band][ctx]
        if b.ReadBit(ps[0]) == 0 {
            break // EOB
        }
        for b.ReadBit(ps[1]) == 0 {
            k += 1
            if k >= 16 {
                return has_nz
            }
            ps = &cprobs[plane][Vp8CoeffBands[k]][0]
        }
        var mag := 0
        if b.ReadBit(ps[2]) == 0 {
            mag = 1
        } else if b.ReadBit(ps[3]) == 0 {
            if b.ReadBit(ps[4]) == 0 {
                mag = 2
            } else if b.ReadBit(ps[5]) == 0 {
                mag = 3
            } else {
                mag = 4
            }
        } else if b.ReadBit(ps[6]) == 0 {
            if b.ReadBit(ps[7]) == 0 {
                mag = ReadExtraCat(b, &Vp8Cat1Probs, 5)
            } else {
                mag = ReadExtraCat(b, &Vp8Cat2Probs, 7)
            }
        } else if b.ReadBit(ps[8]) == 0 {
            if b.ReadBit(ps[9]) == 0 {
                mag = ReadExtraCat(b, &Vp8Cat3Probs, 11)
            } else {
                mag = ReadExtraCat(b, &Vp8Cat4Probs, 19)
            }
        } else if b.ReadBit(ps[10]) == 0 {
            mag = ReadExtraCat(b, &Vp8Cat5Probs, 35)
        } else {
            mag = ReadExtraCat(b, &Vp8Cat6Probs, 67)
        }
        if b.ReadBit(128) != 0 {
            mag = -mag
        }
        q := if k == 0 { dc_q } else { ac_q }
        out[Vp8ZigZag[k]] = Trunc[i32](mag) * q
        has_nz = 1
        ctx = if mag == 1 || mag == -1 { 1 } else { 2 }
        k += 1
    }
    return has_nz
}

// RFC 6386 Section 14.2 4x4 Walsh-Hadamard inverse transform.
Wht4x4(inp: &[16]i32, out: mut [16]i32) {
    var t: [16]i32 = [0; 16]
    for i in 0..4 {
        a1 := inp[i * 4 + 0] + inp[i * 4 + 3]
        b1 := inp[i * 4 + 1] + inp[i * 4 + 2]
        c1 := inp[i * 4 + 1] - inp[i * 4 + 2]
        d1 := inp[i * 4 + 0] - inp[i * 4 + 3]
        t[i * 4 + 0] = a1 + b1
        t[i * 4 + 1] = c1 + d1
        t[i * 4 + 2] = a1 - b1
        t[i * 4 + 3] = d1 - c1
    }
    for i in 0..4 {
        a1 := t[i + 0] + t[i + 12]
        b1 := t[i + 4] + t[i + 8]
        c1 := t[i + 4] - t[i + 8]
        d1 := t[i + 0] - t[i + 12]
        a2 := a1 + b1
        b2 := c1 + d1
        c2 := a1 - b1
        d2 := d1 - c1
        out[i + 0] = (a2 + 3) >> 3
        out[i + 4] = (b2 + 3) >> 3
        out[i + 8] = (c2 + 3) >> 3
        out[i + 12] = (d2 + 3) >> 3
    }
}

// RFC 6386 Section 14.3 exact 4x4 IDCT added to plane[y0..y0+4][x0..x0+4].
AddIdct4x4(inp: []i32, plane: mut []u8, stride: int, x0: int, y0: int) {
    // A quantized high-frequency coefficient can be 2114 * 284.
    // Multiply in int before either shift, including the second pass.
    c1: int = 20091
    c2: int = 35468
    var t: [16]int = [0; 16]
    for i in 0..4 {
        a1 := int(inp[i]) + int(inp[i + 8])
        b1 := int(inp[i]) - int(inp[i + 8])
        t1 := (int(inp[i + 4]) * c2) >> 16
        t2 := int(inp[i + 12]) + ((int(inp[i + 12]) * c1) >> 16)
        c1v := t1 - t2
        t3 := int(inp[i + 4]) + ((int(inp[i + 4]) * c1) >> 16)
        t4 := (int(inp[i + 12]) * c2) >> 16
        d1 := t3 + t4
        t[i] = a1 + d1
        t[i + 12] = a1 - d1
        t[i + 4] = b1 + c1v
        t[i + 8] = b1 - c1v
    }
    for i in 0..4 {
        a1 := t[i * 4 + 0] + t[i * 4 + 2]
        b1 := t[i * 4 + 0] - t[i * 4 + 2]
        t1 := (t[i * 4 + 1] * c2) >> 16
        t2 := t[i * 4 + 3] + ((t[i * 4 + 3] * c1) >> 16)
        c1v := t1 - t2
        t3 := t[i * 4 + 1] + ((t[i * 4 + 1] * c1) >> 16)
        t4 := (t[i * 4 + 3] * c2) >> 16
        d1 := t3 + t4
        off := (y0 + i) * stride + x0
        plane[off + 0] = ClampByte(Cast[int](plane[off + 0]) + ((a1 + d1 + 4) >> 3))
        plane[off + 3] = ClampByte(Cast[int](plane[off + 3]) + ((a1 - d1 + 4) >> 3))
        plane[off + 1] = ClampByte(Cast[int](plane[off + 1]) + Cast[int]((b1 + c1v + 4) >> 3))
        plane[off + 2] = ClampByte(Cast[int](plane[off + 2]) + Cast[int]((b1 - c1v + 4) >> 3))
    }
}

PredictPlane16(plane: mut []u8, stride: int, x0: int, y0: int, mode: int) {
    PredictSquare(plane, stride, x0, y0, 16, 4, mode)
}

PredictPlane8(plane: mut []u8, stride: int, x0: int, y0: int, mode: int) {
    PredictSquare(plane, stride, x0, y0, 8, 3, mode)
}

PredictSquare(plane: mut []u8, stride: int, x0: int, y0: int, sz: int, sh: int, mode: int) {
    if mode == 0 {
        var sum := 0
        var cnt := 0
        if y0 > 0 {
            for x in 0..sz {
                sum += Cast[int](plane[(y0 - 1) * stride + x0 + x])
            }
            cnt += sz
        }
        if x0 > 0 {
            for y in 0..sz {
                sum += Cast[int](plane[(y0 + y) * stride + x0 - 1])
            }
            cnt += sz
        }
        dc := Trunc[u8](if cnt == 0 {
            128
        } else if cnt == sz {
            (sum + (sz >> 1)) >> sh
        } else {
            (sum + sz) >> (sh + 1)
        })
        for y in 0..sz {
            for x in 0..sz {
                plane[(y0 + y) * stride + x0 + x] = dc
            }
        }
        return
    }
    if mode == 1 {
        for y in 0..sz {
            for x in 0..sz {
                v := if y0 > 0 { plane[(y0 - 1) * stride + x0 + x] } else { 127 }
                plane[(y0 + y) * stride + x0 + x] = v
            }
        }
        return
    }
    if mode == 2 {
        for y in 0..sz {
            h := if x0 > 0 { plane[(y0 + y) * stride + x0 - 1] } else { 129 }
            for x in 0..sz {
                plane[(y0 + y) * stride + x0 + x] = h
            }
        }
        return
    }
    // TM_PRED
    tl := if x0 > 0 && y0 > 0 {
        Cast[int](plane[(y0 - 1) * stride + x0 - 1])
    } else if y0 > 0 {
        129
    } else {
        127
    }
    for y in 0..sz {
        l := if x0 > 0 { Cast[int](plane[(y0 + y) * stride + x0 - 1]) } else { 129 }
        for x in 0..sz {
            a := if y0 > 0 { Cast[int](plane[(y0 - 1) * stride + x0 + x]) } else { 127 }
            plane[(y0 + y) * stride + x0 + x] = ClampByte(l + a - tl)
        }
    }
}

Avg2(a: int, b: int): u8 {
    return Trunc[u8]((a + b + 1) >> 1)
}

Avg3(a: int, b: int, c: int): u8 {
    return Trunc[u8]((a + 2 * b + c + 2) >> 2)
}

PredictBlock4(plane: mut []u8, stride: int, x0: int, y0: int, rep_tr: bool, mode: int) {
    var top: [8]int = [127; 8]
    var left: [4]int = [129; 4]
    var tl := 127
    if y0 > 0 {
        for i in 0..4 {
            top[i] = Cast[int](plane[(y0 - 1) * stride + x0 + i])
        }
        // The rightmost column of each macroblock shares the four
        // pixels above the next macroblock, including on lower rows.
        above := if rep_tr { y0 - (y0 % 16) } else { y0 }
        if above != 0 {
            for i in 4..8 {
                col := if x0 + i < stride { x0 + i } else { stride - 1 }
                top[i] = int(plane[(above - 1) * stride + col])
            }
        }
    }
    if x0 > 0 {
        for i in 0..4 {
            left[i] = Cast[int](plane[(y0 + i) * stride + x0 - 1])
        }
        if y0 > 0 {
            tl = Cast[int](plane[(y0 - 1) * stride + x0 - 1])
        } else {
            tl = 127
        }
    } else if y0 > 0 {
        tl = 129
    }

    var p: [16]u8 = [0; 16]
    if mode == 0 {
        // B_DC_PRED (RFC 6386 12.3 always averages all 4 top + 4 left edge bytes).
        var sum := 4
        for i in 0..4 {
            sum += top[i] + left[i]
        }
        dc := Trunc[u8](sum >> 3)
        for i in 0..16 {
            p[i] = dc
        }
    } else if mode == 1 {
        // B_TM_PRED
        for y in 0..4 {
            for x in 0..4 {
                p[y * 4 + x] = ClampByte(left[y] + top[x] - tl)
            }
        }
    } else if mode == 2 {
        // B_VE_PRED
        e0 := Avg3(tl, top[0], top[1])
        e1 := Avg3(top[0], top[1], top[2])
        e2 := Avg3(top[1], top[2], top[3])
        e3 := Avg3(top[2], top[3], top[4])
        for y in 0..4 {
            p[y * 4 + 0] = e0
            p[y * 4 + 1] = e1
            p[y * 4 + 2] = e2
            p[y * 4 + 3] = e3
        }
    } else if mode == 3 {
        // B_HE_PRED
        e0 := Avg3(tl, left[0], left[1])
        e1 := Avg3(left[0], left[1], left[2])
        e2 := Avg3(left[1], left[2], left[3])
        e3 := Avg3(left[2], left[3], left[3])
        for x in 0..4 {
            p[0 * 4 + x] = e0
            p[1 * 4 + x] = e1
            p[2 * 4 + x] = e2
            p[3 * 4 + x] = e3
        }
    } else if mode == 4 {
        // B_LD_PRED
        p[0] = Avg3(top[0], top[1], top[2])
        d1 := Avg3(top[1], top[2], top[3])
        d2 := Avg3(top[2], top[3], top[4])
        d3 := Avg3(top[3], top[4], top[5])
        d4 := Avg3(top[4], top[5], top[6])
        d5 := Avg3(top[5], top[6], top[7])
        d6 := Avg3(top[6], top[7], top[7])
        p[1] = d1
        p[4] = d1
        p[2] = d2
        p[5] = d2
        p[8] = d2
        p[3] = d3
        p[6] = d3
        p[9] = d3
        p[12] = d3
        p[7] = d4
        p[10] = d4
        p[13] = d4
        p[11] = d5
        p[14] = d5
        p[15] = d6
    } else if mode == 5 {
        // B_RD_PRED
        p[12] = Avg3(left[3], left[2], left[1])
        d1 := Avg3(left[2], left[1], left[0])
        d2 := Avg3(left[1], left[0], tl)
        d3 := Avg3(left[0], tl, top[0])
        d4 := Avg3(tl, top[0], top[1])
        d5 := Avg3(top[0], top[1], top[2])
        d6 := Avg3(top[1], top[2], top[3])
        p[8] = d1
        p[13] = d1
        p[4] = d2
        p[9] = d2
        p[14] = d2
        p[0] = d3
        p[5] = d3
        p[10] = d3
        p[15] = d3
        p[1] = d4
        p[6] = d4
        p[11] = d4
        p[2] = d5
        p[7] = d5
        p[3] = d6
    } else if mode == 6 {
        // B_VR_PRED
        p[0] = Avg2(tl, top[0])
        p[1] = Avg2(top[0], top[1])
        p[2] = Avg2(top[1], top[2])
        p[3] = Avg2(top[2], top[3])
        p[4] = Avg3(left[0], tl, top[0])
        p[5] = Avg3(tl, top[0], top[1])
        p[6] = Avg3(top[0], top[1], top[2])
        p[7] = Avg3(top[1], top[2], top[3])
        p[8] = Avg3(left[1], left[0], tl)
        p[9] = p[0]
        p[10] = p[1]
        p[11] = p[2]
        p[12] = Avg3(left[2], left[1], left[0])
        p[13] = p[4]
        p[14] = p[5]
        p[15] = p[6]
    } else if mode == 7 {
        // B_VL_PRED
        p[0] = Avg2(top[0], top[1])
        p[1] = Avg2(top[1], top[2])
        p[2] = Avg2(top[2], top[3])
        p[3] = Avg2(top[3], top[4])
        p[4] = Avg3(top[0], top[1], top[2])
        p[5] = Avg3(top[1], top[2], top[3])
        p[6] = Avg3(top[2], top[3], top[4])
        p[7] = Avg3(top[3], top[4], top[5])
        p[8] = p[1]
        p[9] = p[2]
        p[10] = p[3]
        p[11] = Avg3(top[4], top[5], top[6])
        p[12] = p[5]
        p[13] = p[6]
        p[14] = p[7]
        p[15] = Avg3(top[5], top[6], top[7])
    } else if mode == 8 {
        // B_HD_PRED
        p[12] = Avg2(left[2], left[3])
        p[13] = Avg3(left[1], left[2], left[3])
        p[8] = Avg2(left[1], left[2])
        p[9] = Avg3(left[0], left[1], left[2])
        p[4] = Avg2(left[0], left[1])
        p[5] = Avg3(tl, left[0], left[1])
        p[0] = Avg2(tl, left[0])
        p[1] = Avg3(left[0], tl, top[0])
        p[2] = Avg3(tl, top[0], top[1])
        p[3] = Avg3(top[0], top[1], top[2])
        p[14] = p[8]
        p[15] = p[9]
        p[10] = p[4]
        p[11] = p[5]
        p[6] = p[0]
        p[7] = p[1]
    } else {
        // B_HU_PRED
        p[0] = Avg2(left[0], left[1])
        p[1] = Avg3(left[0], left[1], left[2])
        p[2] = Avg2(left[1], left[2])
        p[3] = Avg3(left[1], left[2], left[3])
        p[4] = p[2]
        p[5] = p[3]
        p[6] = Avg2(left[2], left[3])
        p[7] = Avg3(left[2], left[3], left[3])
        p[8] = p[6]
        p[9] = p[7]
        p[10] = Trunc[u8](left[3])
        p[11] = Trunc[u8](left[3])
        p[12] = Trunc[u8](left[3])
        p[13] = Trunc[u8](left[3])
        p[14] = Trunc[u8](left[3])
        p[15] = Trunc[u8](left[3])
    }

    for y in 0..4 {
        off := (y0 + y) * stride + x0
        for x in 0..4 {
            plane[off + x] = p[y * 4 + x]
        }
    }
}
