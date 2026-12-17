// Why: DEFLATE decompression spends almost all its time in the inner Huffman
// decode and LZ77 match-copy loop; keeping that loop bounds-check-free with
// native GPR word refills and 16-byte wildcopies closes the gap to libdeflate.
//
// What: HuffFastKernel (unchecked fast-path DEFLATE Huffman + match decoder)
// and MoveDownBytes (overlapping front-to-back window slide via raw.Move).
//
// How: HuffFastKernel validates slice bounds once on entry, keeps bb, nb, ip
// and op in registers, refills 64 bits with raw.ReadUnaligned[u64] (avoiding
// XMM-to-GPR moves), indexes a 16-entry mask table by reference instead of
// variable shifts, unrolls 4 literals per refill, and wildcopies matches 16
// bytes at a time (or splatted 1/2/4-byte patterns).

import std.raw
import std.simd

const HuffSOk = 0
const HuffSBad = 4
const HuffSEnd = 5

const HuffKLit: u32 = 0
const HuffKLen: u32 = 1
const HuffKEnd: u32 = 2
const HuffKSub: u32 = 3

const HuffMasks: [16]u64 = [
    0, 1, 3, 7, 15, 31, 63, 127,
    255, 511, 1023, 2047, 4095, 8191, 16383, 32767,
]

/// Runs the unchecked DEFLATE Huffman fast loop while at least 16 input bytes
/// and 280 output bytes remain. Returns 0 (SOk) near buffer edges, 5 (SEnd) on
/// end-of-block, or 4 (SBad) with *eoff set on corrupt data. O(symbols);
/// allocates nothing.
export HuffFastKernel(
    lit: &[2342]u32,
    dist: &[402]u32,
    bb_ref: mut u64,
    nb_ref: mut u64,
    ip_ref: mut int,
    op_ref: mut int,
    wbase: int,
    eoff_ref: mut int,
    src: []u8,
    out: mut []u8,
): int {
    n := src.Len()
    m := out.Len()
    var ip := *ip_ref
    var op := *op_ref
    var bb := *bb_ref
    var nb := *nb_ref
    if ip < 0 || op < 0 || wbase < 0 || wbase > op || nb >= 64 {
        return HuffSOk
    }
    nlim := n - 16
    mlim := m - 280
    if ip > nlim || op > mlim {
        return HuffSOk
    }
    masks := &HuffMasks
    unsafe "entry checks ensure 0 <= ip <= n-16, 0 <= wbase <= op <= m-280, and every load/store stays in bounds" {
        srcp := raw.Data(src)
        outp := raw.DataMut(out)
        litp := raw.Data(lit)
        distp := raw.Data(dist)
        for ip <= nlim && op <= mlim {
            // Refill to at least 56 bits with a single unaligned GPR load.
            bb = bb | (raw.ReadUnaligned(raw.PtrCast[u8, u64](raw.Offset(srcp, ip))) << (nb & 63))
            ip = ip +% Trunc[int]((63 -% (nb & 63)) >> 3)
            nb = nb | 56

            var e := raw.Read(raw.Offset(litp, Trunc[int](bb & 0x7FF)))
            if (e & 0x700) == 0 {
                l1 := u64(e & 15)
                bb = bb >> l1
                nb = nb -% l1
                raw.Write(raw.Offset(outp, op), Trunc[u8](e >> 16))
                op = op +% 1

                e = raw.Read(raw.Offset(litp, Trunc[int](bb & 0x7FF)))
                if (e & 0x700) == 0 {
                    l2 := u64(e & 15)
                    bb = bb >> l2
                    nb = nb -% l2
                    raw.Write(raw.Offset(outp, op), Trunc[u8](e >> 16))
                    op = op +% 1

                    e = raw.Read(raw.Offset(litp, Trunc[int](bb & 0x7FF)))
                    if (e & 0x700) == 0 {
                        l3 := u64(e & 15)
                        bb = bb >> l3
                        nb = nb -% l3
                        raw.Write(raw.Offset(outp, op), Trunc[u8](e >> 16))
                        op = op +% 1

                        e = raw.Read(raw.Offset(litp, Trunc[int](bb & 0x7FF)))
                        if (e & 0x700) == 0 {
                            l4 := u64(e & 15)
                            bb = bb >> l4
                            nb = nb -% l4
                            raw.Write(raw.Offset(outp, op), Trunc[u8](e >> 16))
                            op = op +% 1
                            continue
                        }
                    }
                }
                if nb < 48 {
                    bb = bb | (raw.ReadUnaligned(raw.PtrCast[
                        u8,
                        u64,
                    ](raw.Offset(srcp, ip))) << (nb & 63))
                    ip = ip +% Trunc[int]((63 -% (nb & 63)) >> 3)
                    nb = nb | 56
                }
            }
            if ((e >> 8) & 7) == HuffKSub {
                sub := Trunc[int](e >> 16) +% Trunc[int]((bb >> 11) & masks[Trunc[int]((e >> 4) & 15)])
                if sub >= 2342 {
                    *bb_ref = bb
                    *nb_ref = nb
                    *ip_ref = ip
                    *op_ref = op
                    *eoff_ref = (ip * 8 - Trunc[int](nb)) >> 3
                    return HuffSBad
                }
                e = raw.Read(raw.Offset(litp, sub))
            }
            kind := (e >> 8) & 7
            l := u64(e & 15)
            if kind == HuffKLit {
                bb = bb >> l
                nb = nb -% l
                raw.Write(raw.Offset(outp, op), Trunc[u8](e >> 16))
                op = op +% 1
                continue
            }
            if kind != HuffKLen {
                if kind == HuffKEnd {
                    bb = bb >> l
                    nb = nb -% l
                    *bb_ref = bb
                    *nb_ref = nb
                    *ip_ref = ip
                    *op_ref = op
                    return HuffSEnd
                }
                *bb_ref = bb
                *nb_ref = nb
                *ip_ref = ip
                *op_ref = op
                *eoff_ref = (ip * 8 - Trunc[int](nb)) >> 3
                return HuffSBad
            }
            x := u64((e >> 4) & 15)
            length := Trunc[int](e >> 16) +% Trunc[int]((bb >> l) & masks[Trunc[int](x)])
            lx := (l +% x) & 63
            bb = bb >> lx
            nb = nb -% lx

            var de := raw.Read(raw.Offset(distp, Trunc[int](bb & 0xFF)))
            if ((de >> 8) & 7) == HuffKSub {
                dsub := Trunc[int](de >> 16) +% Trunc[int]((bb >> 8) & masks[Trunc[int]((de >> 4) & 15)])
                if dsub >= 402 {
                    *bb_ref = bb
                    *nb_ref = nb
                    *ip_ref = ip
                    *op_ref = op
                    *eoff_ref = (ip * 8 - Trunc[int](nb)) >> 3
                    return HuffSBad
                }
                de = raw.Read(raw.Offset(distp, dsub))
            }
            if ((de >> 8) & 7) != HuffKLen {
                *bb_ref = bb
                *nb_ref = nb
                *ip_ref = ip
                *op_ref = op
                *eoff_ref = (ip * 8 - Trunc[int](nb)) >> 3
                return HuffSBad
            }
            ld := u64(de & 15)
            xd := u64((de >> 4) & 15)
            dst := Trunc[int](de >> 16) +% Trunc[int]((bb >> ld) & masks[Trunc[int](xd)])
            if dst <= 0 || dst > op -% wbase {
                *bb_ref = bb
                *nb_ref = nb
                *ip_ref = ip
                *op_ref = op
                *eoff_ref = (ip * 8 - Trunc[int](nb)) >> 3
                return HuffSBad
            }
            ldx := (ld +% xd) & 63
            bb = bb >> ldx
            nb = nb -% ldx

            end := op +% length
            if end > m -% 16 {
                *bb_ref = bb
                *nb_ref = nb
                *ip_ref = ip
                *op_ref = op
                *eoff_ref = (ip * 8 - Trunc[int](nb)) >> 3
                return HuffSBad
            }
            var s := op -% dst
            var t := op
            if dst >= 16 {
                v0 := raw.Read(raw.PtrCast[u8, simd.Vec[u8, 16]](raw.Offset(outp, s)))
                raw.Write(raw.PtrCast[u8, simd.Vec[u8, 16]](raw.Offset(outp, t)), v0)
                t = t +% 16
                if t < end {
                    s = s +% 16
                    for t < end {
                        v := raw.Read(raw.PtrCast[u8, simd.Vec[u8, 16]](raw.Offset(outp, s)))
                        raw.Write(raw.PtrCast[u8, simd.Vec[u8, 16]](raw.Offset(outp, t)), v)
                        s = s +% 16
                        t = t +% 16
                    }
                }
            } else if dst >= 8 {
                w0 := raw.ReadUnaligned(raw.PtrCast[u8, u64](raw.Offset(outp, s)))
                raw.WriteUnaligned(raw.PtrCast[u8, u64](raw.Offset(outp, t)), w0)
                t = t +% 8
                if t < end {
                    s = s +% 8
                    for t < end {
                        w := raw.ReadUnaligned(raw.PtrCast[u8, u64](raw.Offset(outp, s)))
                        raw.WriteUnaligned(raw.PtrCast[u8, u64](raw.Offset(outp, t)), w)
                        s = s +% 8
                        t = t +% 8
                    }
                }
            } else if dst == 1 {
                v := simd.Vec[u8, 16].Splat(raw.Read(raw.Offset(outp, s)))
                for t < end {
                    raw.Write(raw.PtrCast[u8, simd.Vec[u8, 16]](raw.Offset(outp, t)), v)
                    t = t +% 16
                }
            } else if dst == 2 {
                w16 := raw.ReadUnaligned(raw.PtrCast[u8, u16](raw.Offset(outp, s)))
                v := simd.Vec[u16, 8].Splat(w16).Reinterpret[u8, 16]()
                for t < end {
                    raw.Write(raw.PtrCast[u8, simd.Vec[u8, 16]](raw.Offset(outp, t)), v)
                    t = t +% 16
                }
            } else if dst == 4 {
                w32 := raw.ReadUnaligned(raw.PtrCast[u8, u32](raw.Offset(outp, s)))
                v := simd.Vec[u32, 4].Splat(w32).Reinterpret[u8, 16]()
                for t < end {
                    raw.Write(raw.PtrCast[u8, simd.Vec[u8, 16]](raw.Offset(outp, t)), v)
                    t = t +% 16
                }
            } else {
                for t < end {
                    raw.Write(raw.Offset(outp, t), raw.Read(raw.Offset(outp, s)))
                    s = s +% 1
                    t = t +% 1
                }
            }
            op = end
        }
    }
    *bb_ref = bb
    *nb_ref = nb
    *ip_ref = ip
    *op_ref = op
    return HuffSOk
}

/// Copies b[from..from + n] down to b[0..n] using raw.Move (vectorized memmove).
/// Panics (code 2) if from < 0, n < 0, or from + n > b.Len(). O(n); allocates nothing.
export MoveDownBytes(b: mut []u8, from: int, n: int) {
    if n <= 0 || from == 0 {
        return
    }
    if from < 0 || n > b.Len() - from {
        raw.Fail(2, "MoveDownBytes: range out of bounds")
    }
    unsafe "0 <= from and from + n <= b.Len()" {
        p := raw.DataMut(b)
        raw.Move(p, raw.Offset(p, from), n)
    }
}
