// Why: base64 encoding and decoding of large payloads runs 3x-4x faster with
// AVX2 (32B) and AVX-512BW (64B) Lookup16 shuffles than 16B SSE, and encoding
// directly into a trusted ASCII str skips a redundant UTF-8 validation pass.
//
// What: Base64EncodeKernel, Base64EncodeStrKernel, and Base64DecodeKernel
// with AVX-512BW (48->64), AVX2 (24->32), and baseline 128-bit (12->16) loops.
//
// How: Mula and Lemire's SIMD base64 algorithm widened to 32 and 64 lanes
// using std.simd.Lookup16 (vpshufb). On decode, any invalid byte breaks out
// cleanly so the scalar caller reports the exact first offending byte offset.

import std.raw
import std.simd

const B64StdChars: str = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
const B64UrlChars: str = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"

B64EncTable(chars: str): [64]u8 {
    var t: [64]u8 = [0; 64]
    for i in 0..64 {
        t[i] = chars.Byte(i)
    }
    return t
}

B64EncShift(c62: u8, c63: u8): [16]u8 {
    var t: [16]u8 = [0; 16]
    t[0] = 0x61 - 26
    for k in 1..11 {
        t[k] = Trunc[u8](0x30 - 52)
    }
    t[11] = Trunc[u8](int(c62) - 62)
    t[12] = Trunc[u8](int(c63) - 63)
    t[13] = 0x41
    return t
}

B64ValidSets(chars: str): [16]u32 {
    var valid: [16]u32 = [0; 16]
    for i in 0..64 {
        c := chars.Byte(i)
        valid[int(c >> 4)] = valid[int(c >> 4)] | (u32(1) << u32(c & 15))
    }
    return valid
}

B64ClassOf(valid: &[16]u32, h: int): int {
    var k := 0
    for valid[k] != valid[h] {
        k += 1
    }
    return k
}

B64ClassRank(valid: &[16]u32, k: int): int {
    var r := 0
    for j in 0..k {
        if B64ClassOf(valid, j) == j {
            r += 1
        }
    }
    return r
}

B64DecHi(chars: str): [16]u8 {
    valid := B64ValidSets(chars)
    var t: [16]u8 = [0; 16]
    for h in 0..16 {
        t[h] = Trunc[u8](u32(1) << Trunc[u32](B64ClassRank(&valid, B64ClassOf(&valid, h))))
    }
    return t
}

B64DecLo(chars: str): [16]u8 {
    valid := B64ValidSets(chars)
    var t: [16]u8 = [0; 16]
    for l in 0..16 {
        var bits: u32 = 0
        for h in 0..16 {
            if valid[h] & (u32(1) << Trunc[u32](l)) == 0 {
                bits = bits | (u32(1) << Trunc[u32](B64ClassRank(&valid, B64ClassOf(&valid, h))))
            }
        }
        t[l] = Trunc[u8](bits)
    }
    return t
}

B64DecRoll(chars: str, special: u8, adjust: u8): [16]u8 {
    var t: [16]u8 = [0; 16]
    for i in 0..64 {
        c := chars.Byte(i)
        slot := if c == special { (int(c >> 4) + int(adjust)) & 0xFF } else { int(c >> 4) }
        t[slot] = Trunc[u8](i - int(c))
    }
    return t
}

const B64StdEnc: [64]u8 = B64EncTable(B64StdChars)
const B64UrlEnc: [64]u8 = B64EncTable(B64UrlChars)
const B64StdShift: [16]u8 = B64EncShift(b'+', b'/')
const B64UrlShift: [16]u8 = B64EncShift(b'-', b'_')
const B64StdLo: [16]u8 = B64DecLo(B64StdChars)
const B64StdHi: [16]u8 = B64DecHi(B64StdChars)
const B64UrlLo: [16]u8 = B64DecLo(B64UrlChars)
const B64UrlHi: [16]u8 = B64DecHi(B64UrlChars)
const B64StdRoll: [16]u8 = B64DecRoll(B64StdChars, b'/', 0xFF)
const B64UrlRoll: [16]u8 = B64DecRoll(B64UrlChars, b'_', 0xFC)

B64EncAvx512(dst: mut []u8, data: []u8, url: bool): (read: int, wrote: int) cpu "avx512bw" {
    shift := simd.Vec[u8, 16].FromArray(if url { B64UrlShift } else { B64StdShift })
    keep_hi := simd.Vec[u32, 16].Splat(0x0FC0FC00)
    keep_lo := simd.Vec[u32, 16].Splat(0x003F03F0)
    mul_hi := simd.Vec[u32, 16].Splat(0x04000040).Reinterpret[u16, 32]()
    mul_lo := simd.Vec[u32, 16].Splat(0x01000010).Reinterpret[u16, 32]()
    s51 := simd.Vec[u8, 64].Splat(51)
    s26 := simd.Vec[u8, 64].Splat(26)
    s13 := simd.Vec[u8, 64].Splat(13)
    zero := simd.Vec[u8, 64].Zero()
    n := data.Len()
    m := dst.Len()
    var i := 0
    var o := 0
    unsafe "loop guard ensures i + 64 <= n and o + 64 <= m" {
        dp := raw.Data(data)
        op := raw.DataMut(dst)
        for n -% i >= 64 && m -% o >= 64 {
            v := raw.Read(raw.PtrCast[u8, simd.Vec[u8, 64]](raw.Offset(dp, i))).Shuffle(zero, [
                1, 0, 2, 1, 4, 3, 5, 4, 7, 6, 8, 7, 10, 9, 11, 10,
                13, 12, 14, 13, 16, 15, 17, 16, 19, 18, 20, 19, 22, 21, 23, 22,
                25, 24, 26, 25, 28, 27, 29, 28, 31, 30, 32, 31, 34, 33, 35, 34,
                37, 36, 38, 37, 40, 39, 41, 40, 43, 42, 44, 43, 46, 45, 47, 46,
            ])
            w := v.Reinterpret[u32, 16]()
            t1 := (w & keep_hi).Reinterpret[u16, 32]().MulHigh(mul_hi)
            t3 := (w & keep_lo).Reinterpret[u16, 32]() *% mul_lo
            idx := (t1 | t3).Reinterpret[u8, 64]()
            reduced := idx.SubSat(s51) | (idx < s26).Select(s13, zero)
            out := simd.Lookup16[64](reduced, shift) +% idx
            raw.Write(raw.PtrCast[u8, simd.Vec[u8, 64]](raw.Offset(op, o)), out)
            i = i +% 48
            o = o +% 64
        }
    }
    return (read: i, wrote: o)
}

B64EncAvx2(
    dst: mut []u8,
    data: []u8,
    url: bool,
    i0: int,
    o0: int,
): (read: int, wrote: int) cpu "avx2" {
    shift := simd.Vec[u8, 16].FromArray(if url { B64UrlShift } else { B64StdShift })
    keep_hi := simd.Vec[u32, 8].Splat(0x0FC0FC00)
    keep_lo := simd.Vec[u32, 8].Splat(0x003F03F0)
    mul_hi := simd.Vec[u32, 8].Splat(0x04000040).Reinterpret[u16, 16]()
    mul_lo := simd.Vec[u32, 8].Splat(0x01000010).Reinterpret[u16, 16]()
    s51 := simd.Vec[u8, 32].Splat(51)
    s26 := simd.Vec[u8, 32].Splat(26)
    s13 := simd.Vec[u8, 32].Splat(13)
    zero := simd.Vec[u8, 32].Zero()
    n := data.Len()
    m := dst.Len()
    var i := i0
    var o := o0
    unsafe "loop guard ensures i + 32 <= n and o + 32 <= m" {
        dp := raw.Data(data)
        op := raw.DataMut(dst)
        for n -% i >= 32 && m -% o >= 32 {
            v := raw.Read(raw.PtrCast[u8, simd.Vec[u8, 32]](raw.Offset(dp, i))).Shuffle(zero, [
                1, 0, 2, 1, 4, 3, 5, 4, 7, 6, 8, 7, 10, 9, 11, 10,
                13, 12, 14, 13, 16, 15, 17, 16, 19, 18, 20, 19, 22, 21, 23, 22,
            ])
            w := v.Reinterpret[u32, 8]()
            t1 := (w & keep_hi).Reinterpret[u16, 16]().MulHigh(mul_hi)
            t3 := (w & keep_lo).Reinterpret[u16, 16]() *% mul_lo
            idx := (t1 | t3).Reinterpret[u8, 32]()
            reduced := idx.SubSat(s51) | (idx < s26).Select(s13, zero)
            out := simd.Lookup16[32](reduced, shift) +% idx
            raw.Write(raw.PtrCast[u8, simd.Vec[u8, 32]](raw.Offset(op, o)), out)
            i = i +% 24
            o = o +% 32
        }
    }
    return (read: i, wrote: o)
}

B64EncBase(dst: mut []u8, data: []u8, url: bool, i0: int, o0: int): (read: int, wrote: int) {
    shift := simd.Vec[u8, 16].FromArray(if url { B64UrlShift } else { B64StdShift })
    keep_hi := simd.Vec[u32, 4].Splat(0x0FC0FC00)
    keep_lo := simd.Vec[u32, 4].Splat(0x003F03F0)
    mul_hi := simd.Vec[u32, 4].Splat(0x04000040).Reinterpret[u16, 8]()
    mul_lo := simd.Vec[u32, 4].Splat(0x01000010).Reinterpret[u16, 8]()
    s51 := simd.Vec[u8, 16].Splat(51)
    s26 := simd.Vec[u8, 16].Splat(26)
    s13 := simd.Vec[u8, 16].Splat(13)
    zero := simd.Vec[u8, 16].Zero()
    n := data.Len()
    m := dst.Len()
    var i := i0
    var o := o0
    unsafe "loop guard ensures i + 16 <= n and o + 16 <= m" {
        dp := raw.Data(data)
        op := raw.DataMut(dst)
        for n -% i >= 16 && m -% o >= 16 {
            v := raw.Read(raw.PtrCast[u8, simd.Vec[u8, 16]](raw.Offset(dp, i))).Shuffle(zero, [
                1, 0, 2, 1, 4, 3, 5, 4, 7, 6, 8, 7, 10, 9, 11, 10,
            ])
            w := v.Reinterpret[u32, 4]()
            t1 := (w & keep_hi).Reinterpret[u16, 8]().MulHigh(mul_hi)
            t3 := (w & keep_lo).Reinterpret[u16, 8]() *% mul_lo
            idx := (t1 | t3).Reinterpret[u8, 16]()
            reduced := idx.SubSat(s51) | (idx < s26).Select(s13, zero)
            out := simd.Lookup16[16](reduced, shift) +% idx
            raw.Write(raw.PtrCast[u8, simd.Vec[u8, 16]](raw.Offset(op, o)), out)
            i = i +% 12
            o = o +% 16
        }
    }
    return (read: i, wrote: o)
}

/// Encodes whole SIMD blocks of data into dst using AVX-512BW, AVX2, or
/// baseline 128-bit shuffles, returning (read, wrote).
export Base64EncodeKernel(dst: mut []u8, data: []u8, url: bool): (read: int, wrote: int) {
    if Target.os == Os.Freestanding {
        return (read: 0, wrote: 0)
    }
    var i := 0
    var o := 0
    n := data.Len()
    if n >= 64 && dst.Len() >= 64 {
        if simd.Cpu().Has("avx512bw") {
            unsafe "Cpu() reports avx512bw, which B64EncAvx512 requires" {
                r := B64EncAvx512(dst, data, url)
                i = r.read
                o = r.wrote
            }
        } else if simd.Cpu().Has("avx2") {
            unsafe "Cpu() reports avx2, which B64EncAvx2 requires" {
                r := B64EncAvx2(dst, data, url, 0, 0)
                i = r.read
                o = r.wrote
            }
        }
    } else if n >= 32 && dst.Len() >= 32 && simd.Cpu().Has("avx2") {
        unsafe "Cpu() reports avx2, which B64EncAvx2 requires" {
            r := B64EncAvx2(dst, data, url, 0, 0)
            i = r.read
            o = r.wrote
        }
    }
    if n - i >= 16 && dst.Len() - o >= 16 {
        r := B64EncBase(dst, data, url, i, o)
        i = r.read
        o = r.wrote
    }
    return (read: i, wrote: o)
}

/// Encodes all of data into dst (which must have length >= total) and returns
/// dst[0..total] directly as a valid ASCII str without re-scanning UTF-8.
export Base64EncodeStrKernel(
    dst: mut []u8,
    data: []u8,
    url: bool,
    pad: bool,
    total: int,
): str from dst {
    if total < 0 || dst.Len() < total {
        raw.Fail(2, "Base64EncodeStrKernel: dst too short")
    }
    enc := if url { &B64UrlEnc } else { &B64StdEnc }
    n := data.Len()
    var i := 0
    var o := 0
    if n >= 16 {
        r := Base64EncodeKernel(dst, data, url)
        i = r.read
        o = r.wrote
    }
    unsafe "every written byte is from the ASCII base64 alphabet or '=', and o <= total <= dst.Len()" {
        dp := raw.Data(data)
        op := raw.DataMut(dst)
        for n -% i >= 3 {
            b0 := u32(raw.Read(raw.Offset(dp, i)))
            b1 := u32(raw.Read(raw.Offset(dp, i +% 1)))
            b2 := u32(raw.Read(raw.Offset(dp, i +% 2)))
            x := (b0 << 16) | (b1 << 8) | b2
            raw.Write(raw.Offset(op, o), enc[int(x >> 18)])
            raw.Write(raw.Offset(op, o +% 1), enc[int((x >> 12) & 63)])
            raw.Write(raw.Offset(op, o +% 2), enc[int((x >> 6) & 63)])
            raw.Write(raw.Offset(op, o +% 3), enc[int(x & 63)])
            i = i +% 3
            o = o +% 4
        }
        rest := n -% i
        if rest > 0 {
            var x := u32(raw.Read(raw.Offset(dp, i))) << 16
            if rest == 2 {
                x = x | (u32(raw.Read(raw.Offset(dp, i +% 1))) << 8)
            }
            raw.Write(raw.Offset(op, o), enc[int(x >> 18)])
            raw.Write(raw.Offset(op, o +% 1), enc[int((x >> 12) & 63)])
            o = o +% 2
            if rest == 2 {
                raw.Write(raw.Offset(op, o), enc[int((x >> 6) & 63)])
                o = o +% 1
            }
            if pad {
                for o < total {
                    raw.Write(raw.Offset(op, o), b'=')
                    o = o +% 1
                }
            }
        }
        return raw.Str(op, o)
    }
}

B64DecAvx512(dst: mut []u8, b: []u8, url: bool): (read: int, wrote: int) cpu "avx512bw" {
    lo_table := simd.Vec[u8, 16].FromArray(if url { B64UrlLo } else { B64StdLo })
    hi_table := simd.Vec[u8, 16].FromArray(if url { B64UrlHi } else { B64StdHi })
    roll := simd.Vec[u8, 16].FromArray(if url { B64UrlRoll } else { B64StdRoll })
    special := simd.Vec[u8, 64].Splat(if url { b'_' } else { b'/' })
    adjust := simd.Vec[u8, 64].Splat(if url { 0xFC } else { 0xFF })
    nibble := simd.Vec[u8, 64].Splat(15)
    zero := simd.Vec[u8, 64].Zero()
    low_byte := simd.Vec[u16, 32].Splat(0xFF)
    low_half := simd.Vec[u32, 16].Splat(0xFFFF)
    n := b.Len()
    m := dst.Len()
    var i := 0
    var o := 0
    unsafe "loop guard ensures i + 64 <= n and o + 64 <= m" {
        sp := raw.Data(b)
        op := raw.DataMut(dst)
        for n -% i >= 64 && m -% o >= 64 {
            v := raw.Read(raw.PtrCast[u8, simd.Vec[u8, 64]](raw.Offset(sp, i)))
            hi := v >> 4
            bad := simd.Lookup16[64](v & nibble, lo_table) & simd.Lookup16[64](hi, hi_table)
            if bad.ReduceOr() != 0 {
                break
            }
            slot := hi +% (v == special).Select(adjust, zero)
            values := v +% simd.Lookup16[64](slot, roll)
            w := values.Reinterpret[u16, 32]()
            twelve := ((w & low_byte) << 6) | (w >> 8)
            x := twelve.Reinterpret[u32, 16]()
            packed := ((x & low_half) << 12) | (x >> 16)
            out := packed.Reinterpret[u8, 64]().Shuffle(zero, [
                2, 1, 0, 6, 5, 4, 10, 9, 8, 14, 13, 12,
                18, 17, 16, 22, 21, 20, 26, 25, 24, 30, 29, 28,
                34, 33, 32, 38, 37, 36, 42, 41, 40, 46, 45, 44,
                50, 49, 48, 54, 53, 52, 58, 57, 56, 62, 61, 60,
                3, 7, 11, 15, 19, 23, 27, 31, 35, 39, 43, 47, 51, 55, 59, 63,
            ])
            raw.Write(raw.PtrCast[u8, simd.Vec[u8, 64]](raw.Offset(op, o)), out)
            i = i +% 64
            o = o +% 48
        }
    }
    return (read: i, wrote: o)
}

B64DecAvx2(
    dst: mut []u8,
    b: []u8,
    url: bool,
    i0: int,
    o0: int,
): (read: int, wrote: int) cpu "avx2" {
    lo_table := simd.Vec[u8, 16].FromArray(if url { B64UrlLo } else { B64StdLo })
    hi_table := simd.Vec[u8, 16].FromArray(if url { B64UrlHi } else { B64StdHi })
    roll := simd.Vec[u8, 16].FromArray(if url { B64UrlRoll } else { B64StdRoll })
    special := simd.Vec[u8, 32].Splat(if url { b'_' } else { b'/' })
    adjust := simd.Vec[u8, 32].Splat(if url { 0xFC } else { 0xFF })
    nibble := simd.Vec[u8, 32].Splat(15)
    zero := simd.Vec[u8, 32].Zero()
    low_byte := simd.Vec[u16, 16].Splat(0xFF)
    low_half := simd.Vec[u32, 8].Splat(0xFFFF)
    n := b.Len()
    m := dst.Len()
    var i := i0
    var o := o0
    unsafe "loop guard ensures i + 32 <= n and o + 32 <= m" {
        sp := raw.Data(b)
        op := raw.DataMut(dst)
        for n -% i >= 32 && m -% o >= 32 {
            v := raw.Read(raw.PtrCast[u8, simd.Vec[u8, 32]](raw.Offset(sp, i)))
            hi := v >> 4
            bad := simd.Lookup16[32](v & nibble, lo_table) & simd.Lookup16[32](hi, hi_table)
            if bad.ReduceOr() != 0 {
                break
            }
            slot := hi +% (v == special).Select(adjust, zero)
            values := v +% simd.Lookup16[32](slot, roll)
            w := values.Reinterpret[u16, 16]()
            twelve := ((w & low_byte) << 6) | (w >> 8)
            x := twelve.Reinterpret[u32, 8]()
            packed := ((x & low_half) << 12) | (x >> 16)
            out := packed.Reinterpret[u8, 32]().Shuffle(zero, [
                2, 1, 0, 6, 5, 4, 10, 9, 8, 14, 13, 12,
                18, 17, 16, 22, 21, 20, 26, 25, 24, 30, 29, 28,
                3, 7, 11, 15, 19, 23, 27, 31,
            ])
            raw.Write(raw.PtrCast[u8, simd.Vec[u8, 32]](raw.Offset(op, o)), out)
            i = i +% 32
            o = o +% 24
        }
    }
    return (read: i, wrote: o)
}

B64DecBase(dst: mut []u8, b: []u8, url: bool, i0: int, o0: int): (read: int, wrote: int) {
    lo_table := simd.Vec[u8, 16].FromArray(if url { B64UrlLo } else { B64StdLo })
    hi_table := simd.Vec[u8, 16].FromArray(if url { B64UrlHi } else { B64StdHi })
    roll := simd.Vec[u8, 16].FromArray(if url { B64UrlRoll } else { B64StdRoll })
    special := simd.Vec[u8, 16].Splat(if url { b'_' } else { b'/' })
    adjust := simd.Vec[u8, 16].Splat(if url { 0xFC } else { 0xFF })
    nibble := simd.Vec[u8, 16].Splat(15)
    zero := simd.Vec[u8, 16].Zero()
    low_byte := simd.Vec[u16, 8].Splat(0xFF)
    low_half := simd.Vec[u32, 4].Splat(0xFFFF)
    n := b.Len()
    m := dst.Len()
    var i := i0
    var o := o0
    unsafe "loop guard ensures i + 16 <= n and o + 16 <= m" {
        sp := raw.Data(b)
        op := raw.DataMut(dst)
        for n -% i >= 16 && m -% o >= 16 {
            v := raw.Read(raw.PtrCast[u8, simd.Vec[u8, 16]](raw.Offset(sp, i)))
            hi := v >> 4
            bad := simd.Lookup16[16](v & nibble, lo_table) & simd.Lookup16[16](hi, hi_table)
            if bad.ReduceOr() != 0 {
                break
            }
            slot := hi +% (v == special).Select(adjust, zero)
            values := v +% simd.Lookup16[16](slot, roll)
            w := values.Reinterpret[u16, 8]()
            twelve := ((w & low_byte) << 6) | (w >> 8)
            x := twelve.Reinterpret[u32, 4]()
            packed := ((x & low_half) << 12) | (x >> 16)
            out := packed.Reinterpret[u8, 16]().Shuffle(zero, [
                2, 1, 0, 6, 5, 4, 10, 9, 8, 14, 13, 12, 3, 7, 11, 15,
            ])
            raw.Write(raw.PtrCast[u8, simd.Vec[u8, 16]](raw.Offset(op, o)), out)
            i = i +% 16
            o = o +% 12
        }
    }
    return (read: i, wrote: o)
}

/// Decodes valid SIMD blocks of b into dst using AVX-512BW, AVX2, or baseline
/// 128-bit shuffles, stopping before any invalid character so the scalar caller
/// reports the exact first offending offset.
export Base64DecodeKernel(dst: mut []u8, b: []u8, url: bool): (read: int, wrote: int) {
    if Target.os == Os.Freestanding {
        return (read: 0, wrote: 0)
    }
    var i := 0
    var o := 0
    n := b.Len()
    m := dst.Len()
    if n >= 64 && m >= 64 {
        if simd.Cpu().Has("avx512bw") {
            unsafe "Cpu() reports avx512bw, which B64DecAvx512 requires" {
                r := B64DecAvx512(dst, b, url)
                i = r.read
                o = r.wrote
            }
        } else if simd.Cpu().Has("avx2") {
            unsafe "Cpu() reports avx2, which B64DecAvx2 requires" {
                r := B64DecAvx2(dst, b, url, 0, 0)
                i = r.read
                o = r.wrote
            }
        }
    } else if n >= 32 && m >= 32 && simd.Cpu().Has("avx2") {
        unsafe "Cpu() reports avx2, which B64DecAvx2 requires" {
            r := B64DecAvx2(dst, b, url, 0, 0)
            i = r.read
            o = r.wrote
        }
    }
    if n - i >= 16 && m - o >= 16 {
        r := B64DecBase(dst, b, url, i, o)
        i = r.read
        o = r.wrote
    }
    return (read: i, wrote: o)
}
