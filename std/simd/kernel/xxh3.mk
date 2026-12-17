// Why: XXH3-64 over long inputs (> 240 bytes) is designed to run all 8
// 64-bit accumulators in parallel with SIMD; a scalar loop leaves 8x-12x of
// throughput on the table on AVX2 and AVX-512 CPUs.
//
// What: XxLongKernel, the runtime-dispatched XXH3-64 long-input kernel with
// AVX-512F (8-lane u64), AVX2 (2x4-lane u64) and baseline 128-bit (4x2-lane
// u64) accumulate and scramble loops.
//
// How: each 64-byte stripe loads data and secret as vectors, swaps adjacent
// 64-bit lanes for the linear term, multiplies low and high 32-bit halves of
// (data ^ secret) via vpmuludq ((x & 0xFFFFFFFF) *% (x >> 32)), and scrambles
// every 1024-byte block in vector registers. Safe callers (std.hash) call
// XxLongKernel without holding unsafe code.

import std.raw
import std.simd

const XxP32A: u64 = 0x9E3779B1
const XxP32B: u64 = 0x85EBCA77
const XxP32C: u64 = 0xC2B2AE3D
const XxP1: u64 = 0x9E3779B185EBCA87
const XxP2: u64 = 0xC2B2AE3D27D4EB4F
const XxP3: u64 = 0x165667B19E3779F9
const XxP4: u64 = 0x85EBCA77C2B2AE63
const XxP5: u64 = 0x27D4EB2F165667C5

const XxDefSecret: [192]u8 = [
    0xb8, 0xfe, 0x6c, 0x39, 0x23, 0xa4, 0x4b, 0xbe, 0x7c, 0x01, 0x81, 0x2c, 0xf7, 0x21, 0xad, 0x1c,
    0xde, 0xd4, 0x6d, 0xe9, 0x83, 0x90, 0x97, 0xdb, 0x72, 0x40, 0xa4, 0xa4, 0xb7, 0xb3, 0x67, 0x1f,
    0xcb, 0x79, 0xe6, 0x4e, 0xcc, 0xc0, 0xe5, 0x78, 0x82, 0x5a, 0xd0, 0x7d, 0xcc, 0xff, 0x72, 0x21,
    0xb8, 0x08, 0x46, 0x74, 0xf7, 0x43, 0x24, 0x8e, 0xe0, 0x35, 0x90, 0xe6, 0x81, 0x3a, 0x26, 0x4c,
    0x3c, 0x28, 0x52, 0xbb, 0x91, 0xc3, 0x00, 0xcb, 0x88, 0xd0, 0x65, 0x8b, 0x1b, 0x53, 0x2e, 0xa3,
    0x71, 0x64, 0x48, 0x97, 0xa2, 0x0d, 0xf9, 0x4e, 0x38, 0x19, 0xef, 0x46, 0xa9, 0xde, 0xac, 0xd8,
    0xa8, 0xfa, 0x76, 0x3f, 0xe3, 0x9c, 0x34, 0x3f, 0xf9, 0xdc, 0xbb, 0xc7, 0xc7, 0x0b, 0x4f, 0x1d,
    0x8a, 0x51, 0xe0, 0x4b, 0xcd, 0xb4, 0x59, 0x31, 0xc8, 0x9f, 0x7e, 0xc9, 0xd9, 0x78, 0x73, 0x64,
    0xea, 0xc5, 0xac, 0x83, 0x34, 0xd3, 0xeb, 0xc3, 0xc5, 0x81, 0xa0, 0xff, 0xfa, 0x13, 0x63, 0xeb,
    0x17, 0x0d, 0xdd, 0x51, 0xb7, 0xf0, 0xda, 0x49, 0xd3, 0x16, 0x55, 0x26, 0x29, 0xd4, 0x68, 0x9e,
    0x2b, 0x16, 0xbe, 0x58, 0x7d, 0x47, 0xa1, 0xfc, 0x8f, 0xf8, 0xb8, 0xd1, 0x7a, 0xd0, 0x31, 0xce,
    0x45, 0xcb, 0x3a, 0x8f, 0x95, 0x16, 0x04, 0x28, 0xaf, 0xd7, 0xfb, 0xca, 0xbb, 0x4b, 0x40, 0x7e,
]

XxFold(a: u64, b: u64): u64 {
    p := raw.Mul128(a, b)
    return p.lo ^ p.hi
}

XxFin(acc: &[8]u64, n: int): u64 {
    sec := &XxDefSecret
    unsafe "sec has 192 bytes; reads at 11..75 are strictly in bounds" {
        sp := raw.Data(sec)
        var r := Trunc[u64](n) *% XxP1
        for x in 0..4 {
            k0 := raw.ReadUnaligned(raw.PtrCast[u8, u64](raw.Offset(sp, 11 +% 16 *% x)))
            k1 := raw.ReadUnaligned(raw.PtrCast[u8, u64](raw.Offset(sp, 19 +% 16 *% x)))
            r = r +% XxFold(acc[2 *% x] ^ k0, acc[2 *% x +% 1] ^ k1)
        }
        h := (r ^ (r >> 37)) *% 0x165667919E3779F9
        return h ^ (h >> 32)
    }
}

XxLongAvx512(data: []u8): u64 cpu "avx512f" {
    n := data.Len()
    sec := &XxDefSecret
    var acc := simd.Vec[u64, 8].FromArray([XxP32C, XxP1, XxP2, XxP3, XxP4, XxP32B, XxP5, XxP32A])
    mask32 := simd.Vec[u64, 8].Splat(0xFFFFFFFF)
    p32a := simd.Vec[u64, 8].Splat(XxP32A)
    blocks := (n - 1) / 1024
    unsafe "n > 240 so all 64-byte stripe reads and 192-byte secret reads are strictly in bounds" {
        dp := raw.Data(data)
        sp := raw.Data(sec)
        k_scr := raw.Read(raw.PtrCast[u8, simd.Vec[u8, 64]](raw.Offset(sp, 128))).Reinterpret[
            u64,
            8,
        ]()
        var pos := 0
        for _ in 0..blocks {
            for j in 0..16 {
                v := raw.Read(raw.PtrCast[u8, simd.Vec[u8, 64]](raw.Offset(dp, pos))).Reinterpret[
                    u64,
                    8,
                ]()
                k := raw.Read(raw.PtrCast[
                    u8,
                    simd.Vec[u8, 64],
                ](raw.Offset(sp, 8 *% j))).Reinterpret[
                    u64,
                    8,
                ]()
                x := v ^ k
                sw := v.Shuffle(v, [1, 0, 3, 2, 5, 4, 7, 6])
                acc = acc +% sw +% ((x & mask32) *% (x >> 32))
                pos = pos +% 64
            }
            acc = acc ^ (acc >> 47) ^ k_scr
            // 64x32-bit multiply via two vpmuludq: lo * p32a + ((hi * p32a) << 32).
            acc = ((acc & mask32) *% p32a) +% (((acc >> 32) *% p32a) << 32)
        }
        stripes := (n - 1 - 1024 * blocks) / 64
        for j in 0..stripes {
            v := raw.Read(raw.PtrCast[u8, simd.Vec[u8, 64]](raw.Offset(dp, pos))).Reinterpret[
                u64,
                8,
            ]()
            k := raw.Read(raw.PtrCast[u8, simd.Vec[u8, 64]](raw.Offset(sp, 8 *% j))).Reinterpret[
                u64,
                8,
            ]()
            x := v ^ k
            sw := v.Shuffle(v, [1, 0, 3, 2, 5, 4, 7, 6])
            acc = acc +% sw +% ((x & mask32) *% (x >> 32))
            pos = pos +% 64
        }
        vlast := raw.Read(raw.PtrCast[u8, simd.Vec[u8, 64]](raw.Offset(dp, n -% 64))).Reinterpret[
            u64,
            8,
        ]()
        klast := raw.Read(raw.PtrCast[u8, simd.Vec[u8, 64]](raw.Offset(sp, 121))).Reinterpret[
            u64,
            8,
        ]()
        xlast := vlast ^ klast
        swlast := vlast.Shuffle(vlast, [1, 0, 3, 2, 5, 4, 7, 6])
        acc = acc +% swlast +% ((xlast & mask32) *% (xlast >> 32))
    }
    arr := acc.ToArray()
    return XxFin(&arr, n)
}

XxLongAvx2(data: []u8): u64 cpu "avx2" {
    n := data.Len()
    sec := &XxDefSecret
    var a0 := simd.Vec[u64, 4].FromArray([XxP32C, XxP1, XxP2, XxP3])
    var a1 := simd.Vec[u64, 4].FromArray([XxP4, XxP32B, XxP5, XxP32A])
    mask32 := simd.Vec[u64, 4].Splat(0xFFFFFFFF)
    p32a := simd.Vec[u64, 4].Splat(XxP32A)
    blocks := (n - 1) / 1024
    unsafe "n > 240 so all 32-byte stripe reads and 192-byte secret reads are strictly in bounds" {
        dp := raw.Data(data)
        sp := raw.Data(sec)
        ks0 := raw.Read(raw.PtrCast[u8, simd.Vec[u8, 32]](raw.Offset(sp, 128))).Reinterpret[
            u64,
            4,
        ]()
        ks1 := raw.Read(raw.PtrCast[u8, simd.Vec[u8, 32]](raw.Offset(sp, 160))).Reinterpret[
            u64,
            4,
        ]()
        var pos := 0
        for _ in 0..blocks {
            for j in 0..16 {
                v0 := raw.Read(raw.PtrCast[u8, simd.Vec[u8, 32]](raw.Offset(dp, pos))).Reinterpret[
                    u64,
                    4,
                ]()
                v1 := raw.Read(raw.PtrCast[
                    u8,
                    simd.Vec[u8, 32],
                ](raw.Offset(dp, pos +% 32))).Reinterpret[
                    u64,
                    4,
                ]()
                k0 := raw.Read(raw.PtrCast[
                    u8,
                    simd.Vec[u8, 32],
                ](raw.Offset(sp, 8 *% j))).Reinterpret[
                    u64,
                    4,
                ]()
                k1 := raw.Read(raw.PtrCast[
                    u8,
                    simd.Vec[u8, 32],
                ](raw.Offset(sp, 8 *% j +% 32))).Reinterpret[
                    u64,
                    4,
                ]()
                x0 := v0 ^ k0
                x1 := v1 ^ k1
                a0 = a0 +% v0.Shuffle(v0, [1, 0, 3, 2]) +% ((x0 & mask32) *% (x0 >> 32))
                a1 = a1 +% v1.Shuffle(v1, [1, 0, 3, 2]) +% ((x1 & mask32) *% (x1 >> 32))
                pos = pos +% 64
            }
            a0 = a0 ^ (a0 >> 47) ^ ks0
            a1 = a1 ^ (a1 >> 47) ^ ks1
            a0 = ((a0 & mask32) *% p32a) +% (((a0 >> 32) *% p32a) << 32)
            a1 = ((a1 & mask32) *% p32a) +% (((a1 >> 32) *% p32a) << 32)
        }
        stripes := (n - 1 - 1024 * blocks) / 64
        for j in 0..stripes {
            v0 := raw.Read(raw.PtrCast[u8, simd.Vec[u8, 32]](raw.Offset(dp, pos))).Reinterpret[
                u64,
                4,
            ]()
            v1 := raw.Read(raw.PtrCast[
                u8,
                simd.Vec[u8, 32],
            ](raw.Offset(dp, pos +% 32))).Reinterpret[
                u64,
                4,
            ]()
            k0 := raw.Read(raw.PtrCast[u8, simd.Vec[u8, 32]](raw.Offset(sp, 8 *% j))).Reinterpret[
                u64,
                4,
            ]()
            k1 := raw.Read(raw.PtrCast[
                u8,
                simd.Vec[u8, 32],
            ](raw.Offset(sp, 8 *% j +% 32))).Reinterpret[
                u64,
                4,
            ]()
            x0 := v0 ^ k0
            x1 := v1 ^ k1
            a0 = a0 +% v0.Shuffle(v0, [1, 0, 3, 2]) +% ((x0 & mask32) *% (x0 >> 32))
            a1 = a1 +% v1.Shuffle(v1, [1, 0, 3, 2]) +% ((x1 & mask32) *% (x1 >> 32))
            pos = pos +% 64
        }
        vl0 := raw.Read(raw.PtrCast[u8, simd.Vec[u8, 32]](raw.Offset(dp, n -% 64))).Reinterpret[
            u64,
            4,
        ]()
        vl1 := raw.Read(raw.PtrCast[u8, simd.Vec[u8, 32]](raw.Offset(dp, n -% 32))).Reinterpret[
            u64,
            4,
        ]()
        kl0 := raw.Read(raw.PtrCast[u8, simd.Vec[u8, 32]](raw.Offset(sp, 121))).Reinterpret[
            u64,
            4,
        ]()
        kl1 := raw.Read(raw.PtrCast[u8, simd.Vec[u8, 32]](raw.Offset(sp, 153))).Reinterpret[
            u64,
            4,
        ]()
        xl0 := vl0 ^ kl0
        xl1 := vl1 ^ kl1
        a0 = a0 +% vl0.Shuffle(vl0, [1, 0, 3, 2]) +% ((xl0 & mask32) *% (xl0 >> 32))
        a1 = a1 +% vl1.Shuffle(vl1, [1, 0, 3, 2]) +% ((xl1 & mask32) *% (xl1 >> 32))
    }
    r0 := a0.ToArray()
    r1 := a1.ToArray()
    arr: [8]u64 = [r0[0], r0[1], r0[2], r0[3], r1[0], r1[1], r1[2], r1[3]]
    return XxFin(&arr, n)
}

XxLongBase(data: []u8): u64 {
    n := data.Len()
    sec := &XxDefSecret
    var a0 := simd.Vec[u64, 2].FromArray([XxP32C, XxP1])
    var a1 := simd.Vec[u64, 2].FromArray([XxP2, XxP3])
    var a2 := simd.Vec[u64, 2].FromArray([XxP4, XxP32B])
    var a3 := simd.Vec[u64, 2].FromArray([XxP5, XxP32A])
    mask32 := simd.Vec[u64, 2].Splat(0xFFFFFFFF)
    p32a := simd.Vec[u64, 2].Splat(XxP32A)
    blocks := (n - 1) / 1024
    unsafe "n > 240 so all 16-byte stripe reads and 192-byte secret reads are strictly in bounds" {
        dp := raw.Data(data)
        sp := raw.Data(sec)
        ks0 := raw.Read(raw.PtrCast[u8, simd.Vec[u8, 16]](raw.Offset(sp, 128))).Reinterpret[
            u64,
            2,
        ]()
        ks1 := raw.Read(raw.PtrCast[u8, simd.Vec[u8, 16]](raw.Offset(sp, 144))).Reinterpret[
            u64,
            2,
        ]()
        ks2 := raw.Read(raw.PtrCast[u8, simd.Vec[u8, 16]](raw.Offset(sp, 160))).Reinterpret[
            u64,
            2,
        ]()
        ks3 := raw.Read(raw.PtrCast[u8, simd.Vec[u8, 16]](raw.Offset(sp, 176))).Reinterpret[
            u64,
            2,
        ]()
        var pos := 0
        for _ in 0..blocks {
            for j in 0..16 {
                v0 := raw.Read(raw.PtrCast[u8, simd.Vec[u8, 16]](raw.Offset(dp, pos))).Reinterpret[
                    u64,
                    2,
                ]()
                v1 := raw.Read(raw.PtrCast[
                    u8,
                    simd.Vec[u8, 16],
                ](raw.Offset(dp, pos +% 16))).Reinterpret[
                    u64,
                    2,
                ]()
                v2 := raw.Read(raw.PtrCast[
                    u8,
                    simd.Vec[u8, 16],
                ](raw.Offset(dp, pos +% 32))).Reinterpret[
                    u64,
                    2,
                ]()
                v3 := raw.Read(raw.PtrCast[
                    u8,
                    simd.Vec[u8, 16],
                ](raw.Offset(dp, pos +% 48))).Reinterpret[
                    u64,
                    2,
                ]()
                k0 := raw.Read(raw.PtrCast[
                    u8,
                    simd.Vec[u8, 16],
                ](raw.Offset(sp, 8 *% j))).Reinterpret[
                    u64,
                    2,
                ]()
                k1 := raw.Read(raw.PtrCast[
                    u8,
                    simd.Vec[u8, 16],
                ](raw.Offset(sp, 8 *% j +% 16))).Reinterpret[
                    u64,
                    2,
                ]()
                k2 := raw.Read(raw.PtrCast[
                    u8,
                    simd.Vec[u8, 16],
                ](raw.Offset(sp, 8 *% j +% 32))).Reinterpret[
                    u64,
                    2,
                ]()
                k3 := raw.Read(raw.PtrCast[
                    u8,
                    simd.Vec[u8, 16],
                ](raw.Offset(sp, 8 *% j +% 48))).Reinterpret[
                    u64,
                    2,
                ]()
                x0 := v0 ^ k0
                x1 := v1 ^ k1
                x2 := v2 ^ k2
                x3 := v3 ^ k3
                a0 = a0 +% v0.Shuffle(v0, [1, 0]) +% ((x0 & mask32) *% (x0 >> 32))
                a1 = a1 +% v1.Shuffle(v1, [1, 0]) +% ((x1 & mask32) *% (x1 >> 32))
                a2 = a2 +% v2.Shuffle(v2, [1, 0]) +% ((x2 & mask32) *% (x2 >> 32))
                a3 = a3 +% v3.Shuffle(v3, [1, 0]) +% ((x3 & mask32) *% (x3 >> 32))
                pos = pos +% 64
            }
            a0 = a0 ^ (a0 >> 47) ^ ks0
            a1 = a1 ^ (a1 >> 47) ^ ks1
            a2 = a2 ^ (a2 >> 47) ^ ks2
            a3 = a3 ^ (a3 >> 47) ^ ks3
            a0 = ((a0 & mask32) *% p32a) +% (((a0 >> 32) *% p32a) << 32)
            a1 = ((a1 & mask32) *% p32a) +% (((a1 >> 32) *% p32a) << 32)
            a2 = ((a2 & mask32) *% p32a) +% (((a2 >> 32) *% p32a) << 32)
            a3 = ((a3 & mask32) *% p32a) +% (((a3 >> 32) *% p32a) << 32)
        }
        stripes := (n - 1 - 1024 * blocks) / 64
        for j in 0..stripes {
            v0 := raw.Read(raw.PtrCast[u8, simd.Vec[u8, 16]](raw.Offset(dp, pos))).Reinterpret[
                u64,
                2,
            ]()
            v1 := raw.Read(raw.PtrCast[
                u8,
                simd.Vec[u8, 16],
            ](raw.Offset(dp, pos +% 16))).Reinterpret[
                u64,
                2,
            ]()
            v2 := raw.Read(raw.PtrCast[
                u8,
                simd.Vec[u8, 16],
            ](raw.Offset(dp, pos +% 32))).Reinterpret[
                u64,
                2,
            ]()
            v3 := raw.Read(raw.PtrCast[
                u8,
                simd.Vec[u8, 16],
            ](raw.Offset(dp, pos +% 48))).Reinterpret[
                u64,
                2,
            ]()
            k0 := raw.Read(raw.PtrCast[u8, simd.Vec[u8, 16]](raw.Offset(sp, 8 *% j))).Reinterpret[
                u64,
                2,
            ]()
            k1 := raw.Read(raw.PtrCast[
                u8,
                simd.Vec[u8, 16],
            ](raw.Offset(sp, 8 *% j +% 16))).Reinterpret[
                u64,
                2,
            ]()
            k2 := raw.Read(raw.PtrCast[
                u8,
                simd.Vec[u8, 16],
            ](raw.Offset(sp, 8 *% j +% 32))).Reinterpret[
                u64,
                2,
            ]()
            k3 := raw.Read(raw.PtrCast[
                u8,
                simd.Vec[u8, 16],
            ](raw.Offset(sp, 8 *% j +% 48))).Reinterpret[
                u64,
                2,
            ]()
            x0 := v0 ^ k0
            x1 := v1 ^ k1
            x2 := v2 ^ k2
            x3 := v3 ^ k3
            a0 = a0 +% v0.Shuffle(v0, [1, 0]) +% ((x0 & mask32) *% (x0 >> 32))
            a1 = a1 +% v1.Shuffle(v1, [1, 0]) +% ((x1 & mask32) *% (x1 >> 32))
            a2 = a2 +% v2.Shuffle(v2, [1, 0]) +% ((x2 & mask32) *% (x2 >> 32))
            a3 = a3 +% v3.Shuffle(v3, [1, 0]) +% ((x3 & mask32) *% (x3 >> 32))
            pos = pos +% 64
        }
        vl0 := raw.Read(raw.PtrCast[u8, simd.Vec[u8, 16]](raw.Offset(dp, n -% 64))).Reinterpret[
            u64,
            2,
        ]()
        vl1 := raw.Read(raw.PtrCast[u8, simd.Vec[u8, 16]](raw.Offset(dp, n -% 48))).Reinterpret[
            u64,
            2,
        ]()
        vl2 := raw.Read(raw.PtrCast[u8, simd.Vec[u8, 16]](raw.Offset(dp, n -% 32))).Reinterpret[
            u64,
            2,
        ]()
        vl3 := raw.Read(raw.PtrCast[u8, simd.Vec[u8, 16]](raw.Offset(dp, n -% 16))).Reinterpret[
            u64,
            2,
        ]()
        kl0 := raw.Read(raw.PtrCast[u8, simd.Vec[u8, 16]](raw.Offset(sp, 121))).Reinterpret[
            u64,
            2,
        ]()
        kl1 := raw.Read(raw.PtrCast[u8, simd.Vec[u8, 16]](raw.Offset(sp, 137))).Reinterpret[
            u64,
            2,
        ]()
        kl2 := raw.Read(raw.PtrCast[u8, simd.Vec[u8, 16]](raw.Offset(sp, 153))).Reinterpret[
            u64,
            2,
        ]()
        kl3 := raw.Read(raw.PtrCast[u8, simd.Vec[u8, 16]](raw.Offset(sp, 169))).Reinterpret[
            u64,
            2,
        ]()
        xl0 := vl0 ^ kl0
        xl1 := vl1 ^ kl1
        xl2 := vl2 ^ kl2
        xl3 := vl3 ^ kl3
        a0 = a0 +% vl0.Shuffle(vl0, [1, 0]) +% ((xl0 & mask32) *% (xl0 >> 32))
        a1 = a1 +% vl1.Shuffle(vl1, [1, 0]) +% ((xl1 & mask32) *% (xl1 >> 32))
        a2 = a2 +% vl2.Shuffle(vl2, [1, 0]) +% ((xl2 & mask32) *% (xl2 >> 32))
        a3 = a3 +% vl3.Shuffle(vl3, [1, 0]) +% ((xl3 & mask32) *% (xl3 >> 32))
    }
    r0 := a0.ToArray()
    r1 := a1.ToArray()
    r2 := a2.ToArray()
    r3 := a3.ToArray()
    arr: [8]u64 = [r0[0], r0[1], r1[0], r1[1], r2[0], r2[1], r3[0], r3[1]]
    return XxFin(&arr, n)
}

/// Computes XXH3-64 for data with data.Len() > 240 using AVX-512F, AVX2, or
/// baseline 128-bit SIMD. Returns 0 if data.Len() <= 240. O(data.Len());
/// allocates nothing.
export XxLongKernel(data: []u8): u64 {
    if data.Len() <= 240 {
        return 0
    }
    if Target.os != Os.Freestanding {
        if simd.Cpu().Has("avx512f") {
            unsafe "Cpu() reports avx512f, which XxLongAvx512 requires" {
                return XxLongAvx512(data)
            }
        }
        if simd.Cpu().Has("avx2") {
            unsafe "Cpu() reports avx2, which XxLongAvx2 requires" {
                return XxLongAvx2(data)
            }
        }
        return XxLongBase(data)
    }
    return 0
}
