// Why: decode WebP lossless (VP8L) images in pure safe Mk with support for
// all four inverse transforms, canonical prefix codes, meta prefix trees,
// color cache, and 2D LZ77 backward references under strict dimension limits.
//
// What: DecodeVp8lChunk (called by webp.mk over the VP8L chunk payload).
//
// How: LSB-first bit reader, binary-trie + 8-bit LUT Huffman decoder, and
// reverse-ordered transform pipeline producing RGBA8 output.

import std.image

const Vp8lCodeLenOrder: [19]int = [
    17, 18, 0, 1, 2, 3, 4, 5, 16, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15,
]

const Vp8lExtraLenBits: [24]int = [
    0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4,
    5, 5, 6, 6, 7, 7, 8, 8, 9, 9, 10, 10,
]

const Vp8lExtraLenBase: [24]int = [
    1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49,
    65, 97, 129, 193, 257, 385, 513, 769, 1025, 1537, 2049, 3073,
]

// RFC 9649 spatial distances. The high nibble counts rows back.
// Eight minus the low nibble gives the signed horizontal distance.
const Vp8lDistMap: [120]u8 = [
    0x18, 0x07, 0x17, 0x19, 0x28, 0x06, 0x27, 0x29, 0x16, 0x1A,
    0x26, 0x2A, 0x38, 0x05, 0x37, 0x39, 0x15, 0x1B, 0x36, 0x3A,
    0x25, 0x2B, 0x48, 0x04, 0x47, 0x49, 0x14, 0x1C, 0x35, 0x3B,
    0x46, 0x4A, 0x24, 0x2C, 0x58, 0x45, 0x4B, 0x34, 0x3C, 0x03,
    0x57, 0x59, 0x13, 0x1D, 0x56, 0x5A, 0x23, 0x2D, 0x44, 0x4C,
    0x55, 0x5B, 0x33, 0x3D, 0x68, 0x02, 0x67, 0x69, 0x12, 0x1E,
    0x66, 0x6A, 0x22, 0x2E, 0x54, 0x5C, 0x43, 0x4D, 0x65, 0x6B,
    0x32, 0x3E, 0x78, 0x01, 0x77, 0x79, 0x53, 0x5D, 0x11, 0x1F,
    0x64, 0x6C, 0x42, 0x4E, 0x76, 0x7A, 0x21, 0x2F, 0x75, 0x7B,
    0x31, 0x3F, 0x63, 0x6D, 0x52, 0x5E, 0x00, 0x74, 0x7C, 0x41,
    0x4F, 0x10, 0x20, 0x62, 0x6E, 0x30, 0x73, 0x7D, 0x51, 0x5F,
    0x40, 0x72, 0x7E, 0x61, 0x6F, 0x50, 0x71, 0x7F, 0x60, 0x70,
]

view struct Vp8lBits {
    data: []u8
    pos: int
    buf: u64
    nbits: int
}

NewVp8lBits(data: []u8): Vp8lBits from data {
    return Vp8lBits(data, ..zero)
}

Vp8lBits.Fill(mut self, need: int) {
    for self.nbits < need && self.pos < self.data.Len() && self.nbits <= 56 {
        self.buf |= u64(self.data[self.pos]) << Trunc[u64](self.nbits)
        self.pos += 1
        self.nbits += 8
    }
}

Vp8lBits.ReadBits(mut self, n: int): image.Error!int {
    if n == 0 {
        return 0
    }
    if n > 24 {
        fail image.Invalid(why: image.Why.BadImage)
    }
    self.Fill(n)
    if self.nbits < n {
        fail image.Invalid(why: image.Why.Truncated)
    }
    mask := (u64(1) << Trunc[u64](n)) - 1
    out := Cast[int](self.buf & mask)
    self.buf >>= Trunc[u64](n)
    self.nbits -= n
    return out
}

// Trie node: children >= 0 point to child node indices; <= -2 encode symbol = (-v - 2); -1 = unused.
plain view struct Vp8lTree {
    is_single: bool
    single_sym: int
    lut: [256]i32 // >= 0: (sym << 4) | len; < 0: walk trie
    left: []i32
    right: []i32
}

Vp8lTree.ReadSym(self, bits: mut Vp8lBits): image.Error!int {
    if self.is_single {
        return self.single_sym
    }
    bits.Fill(8)
    if bits.nbits >= 8 {
        entry := self.lut[Cast[int](bits.buf & 0xFF)]
        if entry >= 0 {
            blen := Cast[int](entry & 0x0F)
            bits.buf >>= Trunc[u64](blen)
            bits.nbits -= blen
            return Cast[int](entry >> 4)
        }
    }
    var node := 0
    for node >= 0 {
        if node >= self.left.Len() {
            fail image.Invalid(why: image.Why.BadImage)
        }
        b := try bits.ReadBits(1)
        nxt := Cast[int](if b == 0 { self.left[node] } else { self.right[node] })
        if nxt <= -2 {
            return -nxt - 2
        }
        if nxt < 0 {
            fail image.Invalid(why: image.Why.BadImage)
        }
        node = nxt
    }
    fail image.Invalid(why: image.Why.BadImage)
}

BuildVp8lTree(a: &Arena, code_lens: []int): image.Error!Vp8lTree from a {
    var nonzero_cnt := 0
    var only_sym := 0
    var counts: [16]int = [0; 16]
    for i, cl in code_lens {
        if cl < 0 || cl > 15 {
            fail image.Invalid(why: image.Why.BadImage)
        }
        if cl > 0 {
            nonzero_cnt += 1
            only_sym = i
            counts[cl] += 1
        }
    }
    if nonzero_cnt == 0 {
        e := try a.Slice[i32](0)
        return Vp8lTree(is_single: true, single_sym: 0, lut: [-1; 256], left: e[..], right: e[..])
    }
    if nonzero_cnt == 1 {
        e := try a.Slice[i32](0)
        return Vp8lTree(
            is_single: true,
            single_sym: only_sym,
            lut: [-1; 256],
            left: e[..],
            right: e[..],
        )
    }
    // Two or more lengths must form a complete prefix code: the Kraft sum of
    // 2^-len is exactly 1. Over-subscribed codes would alias, incomplete ones
    // would leave dead branches. A complete code with n leaves is a full
    // binary trie of n - 1 interior nodes, so the node arrays are exact.
    var kraft := 0
    for len in 1..16 {
        kraft += counts[len] << (15 - len)
    }
    if kraft != 1 << 15 {
        fail image.Invalid(why: image.Why.BadImage)
    }

    var next_code: [16]int = [0; 16]
    var code := 0
    for bits in 1..16 {
        code = (code + counts[bits - 1]) << 1
        next_code[bits] = code
    }

    interior := nonzero_cnt - 1
    left := try a.Slice[i32](interior)
    right := try a.Slice[i32](interior)
    for k in 0..interior {
        left[k] = -1
        right[k] = -1
    }
    var nodes := 1
    var lut: [256]i32 = [-1; 256]

    for sym, cl in code_lens {
        if cl == 0 {
            continue
        }
        c := next_code[cl]
        next_code[cl] += 1
        // Insert LSB-reversed canonical code into binary trie (and LUT if cl <= 8).
        var rev := 0
        for b in 0..cl {
            bit := (c >> (cl - 1 - b)) & 1
            rev |= bit << b
        }
        if cl <= 8 {
            step := 1 << cl
            var fill := rev
            for fill < 256 {
                lut[fill] = Trunc[i32]((sym << 4) | cl)
                fill += step
            }
        }
        var cur := 0
        for b in 0..cl - 1 {
            bit := (rev >> b) & 1
            nxt := if bit == 0 { Cast[int](left[cur]) } else { Cast[int](right[cur]) }
            if nxt < 0 {
                if nxt <= -2 {
                    fail image.Invalid(why: image.Why.BadImage)
                }
                if nodes >= interior {
                    fail image.Invalid(why: image.Why.BadImage)
                }
                nid := nodes
                nodes += 1
                if bit == 0 {
                    left[cur] = Trunc[i32](nid)
                } else {
                    right[cur] = Trunc[i32](nid)
                }
                cur = nid
            } else {
                cur = nxt
            }
        }
        last_bit := (rev >> (cl - 1)) & 1
        leaf := Trunc[i32](-sym - 2)
        if last_bit == 0 {
            left[cur] = leaf
        } else {
            right[cur] = leaf
        }
    }

    return Vp8lTree(
        lut,
        left: left[..],
        right: right[..],
        ..zero
    )
}

// Vp8lMaxAlphabet is the largest alphabet a prefix code reads: the green
// alphabet of 256 literals, 24 length codes and a 2,048-entry colour cache.
const Vp8lMaxAlphabet: int = 256 + 24 + 2048

ReadPrefixCode(a: &Arena, bits: mut Vp8lBits, alphabet_size: int): image.Error!Vp8lTree from a {
    is_simple := try bits.ReadBits(1)
    if is_simple == 1 {
        num_syms := (try bits.ReadBits(1)) + 1
        is_first_8 := try bits.ReadBits(1)
        sym0 := try bits.ReadBits(if is_first_8 == 1 { 8 } else { 1 })
        if sym0 >= alphabet_size {
            fail image.Invalid(why: image.Why.BadImage)
        }
        if num_syms == 1 {
            e := try a.Slice[i32](0)
            return Vp8lTree(
                is_single: true,
                single_sym: sym0,
                lut: [-1; 256],
                left: e[..],
                right: e[..],
            )
        }
        sym1 := try bits.ReadBits(8)
        if sym1 >= alphabet_size {
            fail image.Invalid(why: image.Why.BadImage)
        }
        // RFC 9649 Simple Code Length Code assigns bit 0 -> sym0 and bit 1 -> sym1
        // regardless of numerical ordering between sym0 and sym1.
        var lut: [256]i32 = [-1; 256]
        for k in 0..256 {
            s := if (k & 1) == 0 { sym0 } else { sym1 }
            lut[k] = Trunc[i32]((s << 4) | 1)
        }
        l_arr := try a.Slice[i32](1)
        r_arr := try a.Slice[i32](1)
        l_arr[0] = Trunc[i32](-sym0 - 2)
        r_arr[0] = Trunc[i32](-sym1 - 2)
        return Vp8lTree(lut, left: l_arr[..], right: r_arr[..], ..zero)
    }

    num_cl_codes := (try bits.ReadBits(4)) + 4
    if num_cl_codes > 19 {
        fail image.Invalid(why: image.Why.BadImage)
    }
    var cl_lens: [19]int = [0; 19]
    for i in 0..num_cl_codes {
        cl_lens[Vp8lCodeLenOrder[i]] = try bits.ReadBits(3)
    }
    cl_tree := try BuildVp8lTree(a, &cl_lens)

    var max_symbol := alphabet_size
    if (try bits.ReadBits(1)) == 1 {
        nb := 2 + 2 * (try bits.ReadBits(3))
        max_symbol = 2 + (try bits.ReadBits(nb))
        if max_symbol > alphabet_size {
            fail image.Invalid(why: image.Why.BadImage)
        }
    }

    if alphabet_size > Vp8lMaxAlphabet {
        fail image.Invalid(why: image.Why.BadImage)
    }
    var lens_buf: [Vp8lMaxAlphabet]int = [0; Vp8lMaxAlphabet]
    lens := mut lens_buf[0..alphabet_size]
    var sym := 0
    var rem := max_symbol
    var prev_nonzero := 8
    for sym < alphabet_size && rem > 0 {
        code := try cl_tree.ReadSym(bits)
        rem -= 1
        if code < 16 {
            lens[sym] = code
            sym += 1
            if code != 0 {
                prev_nonzero = code
            }
            continue
        }
        var rep := 0
        var val := 0
        if code == 16 {
            rep = 3 + (try bits.ReadBits(2))
            val = prev_nonzero
        } else if code == 17 {
            rep = 3 + (try bits.ReadBits(3))
        } else {
            rep = 11 + (try bits.ReadBits(7))
        }
        if sym + rep > alphabet_size {
            fail image.Invalid(why: image.Why.BadImage)
        }
        for _ in 0..rep {
            lens[sym] = val
            sym += 1
        }
    }
    return try BuildVp8lTree(a, lens[..])
}

struct Vp8lHtreeGroup {
    green: Vp8lTree
    red: Vp8lTree
    blue: Vp8lTree
    alpha: Vp8lTree
    dist: Vp8lTree
}

plain view struct Vp8lTransform {
    kind: int
    bits: int
    xsize: int
    ysize: int
    data: []u32
}

/// DecodeVp8lChunk decodes a VP8L chunk payload into an RGBA8 Image under limits.
export DecodeVp8lChunk(a: &Arena, chunk: []u8, limits: Limits): image.Error!image.Image from a {
    if chunk.Len() < 5 || chunk[0] != 0x2F {
        fail image.Invalid(why: image.Why.BadSignature)
    }
    var bits := NewVp8lBits(chunk[1..])
    w := (try bits.ReadBits(14)) + 1
    h := (try bits.ReadBits(14)) + 1
    _ = try bits.ReadBits(1) // alpha_is_used hint
    ver := try bits.ReadBits(3)
    if ver != 0 {
        fail image.Invalid(why: image.Why.BadHeader)
    }
    return try DecodeVp8lBody(a, chunk[5..], w, h, limits)
}

DecodeVp8lBody(
    a: &Arena, data: []u8, w: int, h: int, limits: Limits,
): image.Error!image.Image from a {
    out_bytes := try CheckImageDims(w, h, 4, limits)
    var scratch := try a.Sub()
    defer scratch.Free()
    cur := try DecodeVp8lWords(&scratch, data, w, h, limits)
    out := try a.Slice[u8](out_bytes)
    for i in 0..w * h {
        argb := cur[i]
        out[i * 4] = Trunc[u8]((argb >> 16) & 0xFF)
        out[i * 4 + 1] = Trunc[u8]((argb >> 8) & 0xFF)
        out[i * 4 + 2] = Trunc[u8](argb & 0xFF)
        out[i * 4 + 3] = Trunc[u8]((argb >> 24) & 0xFF)
    }
    return image.Image(width: w, height: h, pixels: image.Pixels.Rgba8, data: out[..])
}

// Transform tables, prefix trees and the intermediate ARGB words share
// a scratch arena. Only the final RGBA bytes belong to the caller.
DecodeVp8lWords(
    a: &Arena, data: []u8, w: int, h: int, limits: Limits,
): image.Error![]u32 from a {
    var bits := NewVp8lBits(data)
    var coded_w := w
    var transforms := List[Vp8lTransform].New(a)
    var seen_mask: u32 = 0
    for (try bits.ReadBits(1)) == 1 {
        kind := try bits.ReadBits(2)
        tbit := u32(1) << Trunc[u32](kind)
        if (seen_mask & tbit) != 0 {
            fail image.Invalid(why: image.Why.BadHeader)
        }
        seen_mask |= tbit

        if kind == 0 || kind == 1 {
            tbits := (try bits.ReadBits(3)) + 2
            bx := (coded_w + (1 << tbits) - 1) >> tbits
            by := (h + (1 << tbits) - 1) >> tbits
            tdata := try DecodeVp8lPixels(a, mut bits, bx, by, false, limits)
            try transforms.Push(Vp8lTransform(
                kind,
                bits: tbits,
                xsize: bx,
                ysize: by,
                data: tdata[..],
            ))
        } else if kind == 2 {
            eu := try a.Slice[u32](0)
            try transforms.Push(Vp8lTransform(
                kind: 2,
                bits: 0,
                xsize: coded_w,
                ysize: h,
                data: eu[..],
            ))
        } else {
            pal_sz := (try bits.ReadBits(8)) + 1
            // A palette is a one-row table of at most 256 entries. It can
            // be wider than the display. Keep the existing byte bound.
            var table := limits
            table.max_width = 256
            pal := try DecodeVp8lPixels(a, mut bits, pal_sz, 1, false, table)
            // Palette entries are delta-encoded per ARGB byte.
            var acc: u32 = 0
            for i in 0..pal_sz {
                p := pal[i]
                pa := ((acc >> 24) + (p >> 24)) & 0xFF
                pr := (((acc >> 16) & 0xFF) + ((p >> 16) & 0xFF)) & 0xFF
                pg := (((acc >> 8) & 0xFF) + ((p >> 8) & 0xFF)) & 0xFF
                pb := ((acc & 0xFF) + (p & 0xFF)) & 0xFF
                acc = (pa << 24) | (pr << 16) | (pg << 8) | pb
                pal[i] = acc
            }
            var wbits := 0
            if pal_sz <= 2 {
                wbits = 3
            } else if pal_sz <= 4 {
                wbits = 2
            } else if pal_sz <= 16 {
                wbits = 1
            }
            prev_w := coded_w
            coded_w = (coded_w + (1 << wbits) - 1) >> wbits
            try transforms.Push(Vp8lTransform(
                kind: 3,
                bits: wbits,
                xsize: prev_w,
                ysize: pal_sz,
                data: pal[..],
            ))
        }
    }

    pixels := try DecodeVp8lPixels(a, mut bits, coded_w, h, true, limits)
    var cur := pixels
    var cur_w := coded_w

    // Apply transforms in reverse order of bitstream declaration.
    var ti := transforms.Len() - 1
    for ti >= 0 {
        tr := transforms[ti]
        if tr.kind == 3 {
            next_buf := try a.Slice[u32](tr.xsize * h)
            ApplyColorIndexingInv(cur[..], cur_w, h, next_buf, tr.xsize, tr.bits, tr.data)
            cur = next_buf
            cur_w = tr.xsize
        } else if tr.kind == 2 {
            ApplySubtractGreenInv(cur)
        } else if tr.kind == 1 {
            ApplyColorTransformInv(cur, cur_w, h, tr.bits, tr.xsize, tr.data)
        } else {
            ApplyPredictorInv(cur, cur_w, h, tr.bits, tr.xsize, tr.data)
        }
        ti -= 1
    }

    return cur[..]
}

DecodeVp8lPixels(
    a: &Arena,
    bits: mut Vp8lBits,
    width: int,
    height: int,
    top_level: bool,
    limits: Limits,
): image.Error!mut []u32 from a {
    _ = try CheckImageDims(width, height, 4, limits)
    var cc_bits := 0
    if (try bits.ReadBits(1)) == 1 {
        cc_bits = try bits.ReadBits(4)
        if cc_bits < 1 || cc_bits > 11 {
            fail image.Invalid(why: image.Why.BadHeader)
        }
    }
    var cc_size := if cc_bits > 0 { 1 << cc_bits } else { 0 }

    var huff_bits := 0
    var hx_size := 0
    var meta_img: []u32 = (try a.Slice[u32](0))[..]
    var num_groups := 1
    if top_level && (try bits.ReadBits(1)) == 1 {
        huff_bits = (try bits.ReadBits(3)) + 2
        hx_size = (width + (1 << huff_bits) - 1) >> huff_bits
        hy_size := (height + (1 << huff_bits) - 1) >> huff_bits
        m_px := try DecodeVp8lPixels(a, bits, hx_size, hy_size, false, limits)
        for v in m_px {
            gid := Cast[int]((v >> 8) & 0xFFFF)
            if gid + 1 > num_groups {
                num_groups = gid + 1
            }
        }
        meta_img = m_px[..]
    }

    if num_groups > 65536 {
        fail image.TooLarge
    }
    // A small meta image can name 65,536 groups. Every group after the first,
    // with its trie nodes, is counted against limits.max_bytes; the first is
    // fixed working memory every image has.
    group_bytes := SizeOf[Vp8lHtreeGroup]()
    if limits.max_bytes > 0 && num_groups - 1 > limits.max_bytes / group_bytes {
        fail image.TooLarge
    }
    var huff_bytes := (num_groups - 1) * group_bytes
    green_alpha_sz := 256 + 24 + cc_size
    // One allocation of num_groups groups, filled in place below.
    e := try a.Slice[i32](0)
    blank := Vp8lTree(is_single: true, single_sym: 0, lut: [-1; 256], left: e[..], right: e[..])
    var groups := List[Vp8lHtreeGroup].New(a)
    try groups.Resize(
        num_groups,
        Vp8lHtreeGroup(green: blank, red: blank, blue: blank, alpha: blank, dist: blank),
    )
    for gi in 0..num_groups {
        g := try ReadPrefixCode(a, bits, green_alpha_sz)
        r := try ReadPrefixCode(a, bits, 256)
        b := try ReadPrefixCode(a, bits, 256)
        al := try ReadPrefixCode(a, bits, 256)
        d := try ReadPrefixCode(a, bits, 40)
        nodes := g.left.Len() + r.left.Len() + b.left.Len() + al.left.Len() + d.left.Len()
        if gi > 0 {
            huff_bytes += nodes * 2 * SizeOf[i32]()
        }
        if limits.max_bytes > 0 && huff_bytes > limits.max_bytes {
            fail image.TooLarge
        }
        groups[gi] = Vp8lHtreeGroup(green: g, red: r, blue: b, alpha: al, dist: d)
    }

    total_px := width * height
    out := try a.Slice[u32](total_px)
    var cache := if cc_size > 0 { try a.Slice[u32](cc_size) } else { try a.Slice[u32](0) }
    cc_shift := if cc_bits > 0 { 32 - cc_bits } else { 0 }

    var i := 0
    var x := 0
    var y := 0
    for i < total_px {
        var gidx := 0
        if meta_img.Len() > 0 {
            gidx = Cast[int]((meta_img[(y >> huff_bits) * hx_size + (x >> huff_bits)] >> 8) & 0xFFFF)
        }
        ht := groups[gidx]
        sym := try ht.green.ReadSym(bits)
        if sym < 256 {
            r := Trunc[u32](try ht.red.ReadSym(bits))
            b := Trunc[u32](try ht.blue.ReadSym(bits))
            al := Trunc[u32](try ht.alpha.ReadSym(bits))
            argb := (al << 24) | (r << 16) | (Trunc[u32](sym) << 8) | b
            out[i] = argb
            if cc_bits > 0 {
                cache[Cast[int]((u32(0x1e35a7bd) *% argb) >> Trunc[u32](cc_shift))] = argb
            }
            i += 1
            x += 1
            if x >= width {
                x = 0
                y += 1
            }
            continue
        }
        if sym < 280 {
            lcode := sym - 256
            eb := Vp8lExtraLenBits[lcode]
            copy_len := Vp8lExtraLenBase[lcode] + (try bits.ReadBits(eb))
            dsym := try ht.dist.ReadSym(bits)
            if dsym >= 40 {
                fail image.Invalid(why: image.Why.BadImage)
            }
            var dist_code := dsym + 1
            if dsym >= 4 {
                deb := (dsym - 2) >> 1
                doff := (2 + (dsym & 1)) << deb
                dist_code = doff + (try bits.ReadBits(deb)) + 1
            }
            dist := DistCodeToOffset(dist_code, width)
            if dist <= 0 || dist > i || i + copy_len > total_px {
                fail image.Invalid(why: image.Why.BadImage)
            }
            for _ in 0..copy_len {
                argb := out[i - dist]
                out[i] = argb
                if cc_bits > 0 {
                    cache[Cast[int]((u32(0x1e35a7bd) *% argb) >> Trunc[u32](cc_shift))] = argb
                }
                i += 1
                x += 1
                if x >= width {
                    x = 0
                    y += 1
                }
            }
            continue
        }
        cidx := sym - 280
        if cidx >= cc_size {
            fail image.Invalid(why: image.Why.BadImage)
        }
        argb := cache[cidx]
        out[i] = argb
        if cc_bits > 0 {
            cache[Cast[int]((u32(0x1e35a7bd) *% argb) >> Trunc[u32](cc_shift))] = argb
        }
        i += 1
        x += 1
        if x >= width {
            x = 0
            y += 1
        }
    }
    return out
}

DistCodeToOffset(dist_code: int, width: int): int {
    if dist_code > 120 {
        return dist_code - 120
    }
    code := Vp8lDistMap[dist_code - 1]
    dx := 8 - Cast[int](code & 0x0F)
    dy := Cast[int](code >> 4)
    d := dy * width + dx
    if d < 1 {
        return 1
    }
    return d
}

ApplyColorIndexingInv(
    src: []u32,
    sw: int,
    h: int,
    dst: mut []u32,
    dw: int,
    wbits: int,
    pal: []u32,
) {
    if wbits == 0 {
        for i in 0..dw * h {
            idx := Cast[int]((src[i] >> 8) & 0xFF)
            dst[i] = if idx < pal.Len() { pal[idx] } else { 0 }
        }
        return
    }
    bits_per_px := 8 >> wbits
    mask := (1 << wbits) - 1
    px_mask := (1 << bits_per_px) - 1
    for y in 0..h {
        for x in 0..dw {
            packed_px := src[y * sw + (x >> wbits)]
            g := Cast[int]((packed_px >> 8) & 0xFF)
            shift := (x & mask) * bits_per_px
            idx := (g >> shift) & px_mask
            dst[y * dw + x] = if idx < pal.Len() { pal[idx] } else { 0 }
        }
    }
}

ApplySubtractGreenInv(pixels: mut []u32) {
    for i in 0..pixels.Len() {
        p := pixels[i]
        g := (p >> 8) & 0xFF
        r := ((p >> 16) + g) & 0xFF
        b := (p + g) & 0xFF
        pixels[i] = (p & 0xFF00FF00) | (r << 16) | b
    }
}

ColorMulDelta(t: u32, c: u32): i32 {
    // Signed 8-bit multiplication >> 5.
    st := if t >= 128 { Trunc[i32](t) - 256 } else { Trunc[i32](t) }
    sc := if c >= 128 { Trunc[i32](c) - 256 } else { Trunc[i32](c) }
    return (st * sc) >> 5
}

ApplyColorTransformInv(pixels: mut []u32, w: int, h: int, bits: int, bw: int, tdata: []u32) {
    for y in 0..h {
        for x in 0..w {
            p := pixels[y * w + x]
            ct := tdata[(y >> bits) * bw + (x >> bits)]
            g_to_r := ct & 0xFF
            g_to_b := (ct >> 8) & 0xFF
            r_to_b := (ct >> 16) & 0xFF
            g := (p >> 8) & 0xFF
            r := (((p >> 16) & 0xFF) +% Trunc[u32](ColorMulDelta(g_to_r, g))) & 0xFF
            b := ((p & 0xFF) +% Trunc[u32](ColorMulDelta(
                g_to_b,
                g,
            ) + ColorMulDelta(r_to_b, r))) & 0xFF
            pixels[y * w + x] = (p & 0xFF00FF00) | (r << 16) | b
        }
    }
}

Avg2Argb(a: u32, b: u32): u32 {
    return (((a ^ b) & 0xFEFEFEFE) >> 1) +% (a & b)
}

ClampAddSubFull(a: u32, b: u32, c: u32): u32 {
    var out: u32 = 0
    for sh in 0..4 {
        s := sh * 8
        va := Cast[int]((a >> Trunc[u32](s)) & 0xFF)
        vb := Cast[int]((b >> Trunc[u32](s)) & 0xFF)
        vc := Cast[int]((c >> Trunc[u32](s)) & 0xFF)
        out |= u32(ClampByte(va + vb - vc)) << Trunc[u32](s)
    }
    return out
}

ClampAddSubHalf(a: u32, b: u32): u32 {
    var out: u32 = 0
    for sh in 0..4 {
        s := sh * 8
        va := Cast[int]((a >> Trunc[u32](s)) & 0xFF)
        vb := Cast[int]((b >> Trunc[u32](s)) & 0xFF)
        out |= u32(ClampByte(va + (va - vb) / 2)) << Trunc[u32](s)
    }
    return out
}

SelectArgb(l: u32, t: u32, tl: u32): u32 {
    var sum_l := 0
    var sum_t := 0
    for sh in 0..4 {
        s := sh * 8
        vl := Cast[int]((l >> Trunc[u32](s)) & 0xFF)
        vt := Cast[int]((t >> Trunc[u32](s)) & 0xFF)
        vtl := Cast[int]((tl >> Trunc[u32](s)) & 0xFF)
        pred := vl + vt - vtl
        sum_l += if pred >= vl { pred - vl } else { vl - pred }
        sum_t += if pred >= vt { pred - vt } else { vt - pred }
    }
    return if sum_l < sum_t { l } else { t }
}

AddArgbBytes(a: u32, b: u32): u32 {
    aa := ((a >> 24) + (b >> 24)) & 0xFF
    rr := (((a >> 16) & 0xFF) + ((b >> 16) & 0xFF)) & 0xFF
    gg := (((a >> 8) & 0xFF) + ((b >> 8) & 0xFF)) & 0xFF
    bb := ((a & 0xFF) + (b & 0xFF)) & 0xFF
    return (aa << 24) | (rr << 16) | (gg << 8) | bb
}

ApplyPredictorInv(pixels: mut []u32, w: int, h: int, bits: int, bw: int, tdata: []u32) {
    if w <= 0 || h <= 0 {
        return
    }
    pixels[0] = AddArgbBytes(pixels[0], 0xFF000000)
    for x in 1..w {
        pixels[x] = AddArgbBytes(pixels[x], pixels[x - 1])
    }
    for y in 1..h {
        row := y * w
        pixels[row] = AddArgbBytes(pixels[row], pixels[row - w])
        for x in 1..w {
            idx := row + x
            mode := Cast[int]((tdata[(y >> bits) * bw + (x >> bits)] >> 8) & 0xFF)
            l := pixels[idx - 1]
            t := pixels[idx - w]
            tl := pixels[idx - w - 1]
            tr := pixels[idx - w + 1]
            var pred: u32 = 0xFF000000
            if mode == 1 {
                pred = l
            } else if mode == 2 {
                pred = t
            } else if mode == 3 {
                pred = tr
            } else if mode == 4 {
                pred = tl
            } else if mode == 5 {
                pred = Avg2Argb(Avg2Argb(l, tr), t)
            } else if mode == 6 {
                pred = Avg2Argb(l, tl)
            } else if mode == 7 {
                pred = Avg2Argb(l, t)
            } else if mode == 8 {
                pred = Avg2Argb(tl, t)
            } else if mode == 9 {
                pred = Avg2Argb(t, tr)
            } else if mode == 10 {
                pred = Avg2Argb(Avg2Argb(l, tl), Avg2Argb(t, tr))
            } else if mode == 11 {
                pred = SelectArgb(l, t, tl)
            } else if mode == 12 {
                pred = ClampAddSubFull(l, t, tl)
            } else if mode == 13 {
                pred = ClampAddSubHalf(Avg2Argb(l, t), tl)
            }
            pixels[idx] = AddArgbBytes(pixels[idx], pred)
        }
    }
}
