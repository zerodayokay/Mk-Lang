// Why: BLAKE3 hashes independent 1024-byte chunks in parallel, so widening
// from 4-lane SSE to 8-lane AVX2 and 16-lane AVX-512F multiplies throughput
// by up to 4x on modern x86_64 CPUs.
//
// What: Blake3Chunks16 (AVX-512F 16-chunk kernel, with 2x8 AVX2 fallback)
// and Blake3Chunks8 (AVX2 8-chunk kernel), bit-identical to scalar BLAKE3.
//
// How: each chunk sits in one lane of sixteen Vec[u32, W] state vectors
// (W = 16 for AVX-512F, W = 8 for AVX2). Each 64-byte block across W chunks
// is loaded as whole vectors and transposed in-register using log2(W) stages
// of InterleaveLo/InterleaveHi (zero scatter/gather), then compressed through
// 7 rounds with native vector rotates (vprord on AVX-512F).

import std.raw
import std.simd

const B3IV: [8]u32 = [
    0x6a09e667,
    0xbb67ae85,
    0x3c6ef372,
    0xa54ff53a,
    0x510e527f,
    0x9b05688c,
    0x1f83d9ab,
    0x5be0cd19,
]
const B3ChunkStart: u32 = 1
const B3ChunkEnd: u32 = 2

B3RotR[const W: int](x: simd.Vec[u32, W], const n: int): simd.Vec[u32, W]
    requires W == 8 || W == 16 {
    return (x >> n) | (x << (32 - n))
}

B3G[const W: int](
    s: mut [16]simd.Vec[u32, W],
    a: int,
    b: int,
    c: int,
    d: int,
    x: simd.Vec[u32, W],
    y: simd.Vec[u32, W],
)
    requires W == 8 || W == 16 {
    s[a] = s[a] +% s[b] +% x
    s[d] = B3RotR[W](s[d] ^ s[a], 16)
    s[c] = s[c] +% s[d]
    s[b] = B3RotR[W](s[b] ^ s[c], 12)
    s[a] = s[a] +% s[b] +% y
    s[d] = B3RotR[W](s[d] ^ s[a], 8)
    s[c] = s[c] +% s[d]
    s[b] = B3RotR[W](s[b] ^ s[c], 7)
}

B3Round[const W: int](s: mut [16]simd.Vec[
    u32,
    W,
], x0: simd.Vec[u32, W], x1: simd.Vec[u32, W], x2: simd.Vec[u32, W], x3: simd.Vec[u32, W],
    x4: simd.Vec[
        u32,
        W,
    ], x5: simd.Vec[
        u32,
        W,
    ], x6: simd.Vec[u32, W], x7: simd.Vec[u32, W], x8: simd.Vec[u32, W], x9: simd.Vec[u32, W],
    x10: simd.Vec[
        u32,
        W,
    ], x11: simd.Vec[
        u32,
        W,
    ], x12: simd.Vec[u32, W], x13: simd.Vec[u32, W], x14: simd.Vec[u32, W], x15: simd.Vec[u32, W])
    requires W == 8 || W == 16 {
    B3G[W](s, 0, 4, 8, 12, x0, x1)
    B3G[W](s, 1, 5, 9, 13, x2, x3)
    B3G[W](s, 2, 6, 10, 14, x4, x5)
    B3G[W](s, 3, 7, 11, 15, x6, x7)
    B3G[W](s, 0, 5, 10, 15, x8, x9)
    B3G[W](s, 1, 6, 11, 12, x10, x11)
    B3G[W](s, 2, 7, 8, 13, x12, x13)
    B3G[W](s, 3, 4, 9, 14, x14, x15)
}

// B3Transpose16 loads block b of 16 consecutive 1024-byte chunks and
// transposes the 16x16 u32 matrix in 4 radix-2 interleave stages.
B3Transpose16(dp: *u8, b: int, m: mut [16]simd.Vec[u32, 16]) cpu "avx512f" {
    var r: [16]simd.Vec[u32, 16] = [simd.Vec[u32, 16].Zero(); 16]
    off := 64 *% b
    unsafe "caller guarantees data has at least 16384 bytes and 0 <= b < 16" {
        for j in 0..16 {
            r[j] = raw.Read(raw.PtrCast[
                u8,
                simd.Vec[u8, 64],
            ](raw.Offset(dp, 1024 *% j +% off))).Reinterpret[
                u32,
                16,
            ]()
        }
    }
    var t1: [16]simd.Vec[u32, 16] = [simd.Vec[u32, 16].Zero(); 16]
    for j in 0..8 {
        t1[2 * j] = r[j].InterleaveLo(r[j + 8])
        t1[2 * j + 1] = r[j].InterleaveHi(r[j + 8])
    }
    var t2: [16]simd.Vec[u32, 16] = [simd.Vec[u32, 16].Zero(); 16]
    for j in 0..8 {
        t2[2 * j] = t1[j].InterleaveLo(t1[j + 8])
        t2[2 * j + 1] = t1[j].InterleaveHi(t1[j + 8])
    }
    var t3: [16]simd.Vec[u32, 16] = [simd.Vec[u32, 16].Zero(); 16]
    for j in 0..8 {
        t3[2 * j] = t2[j].InterleaveLo(t2[j + 8])
        t3[2 * j + 1] = t2[j].InterleaveHi(t2[j + 8])
    }
    for j in 0..8 {
        m[2 * j] = t3[j].InterleaveLo(t3[j + 8])
        m[2 * j + 1] = t3[j].InterleaveHi(t3[j + 8])
    }
}

B3Chunks16Avx512(data: []u8, chunk: u64, out: mut [16][8]u32) cpu "avx512f" {
    iv := &B3IV
    var lo_arr: [16]u32 = [0; 16]
    var hi_arr: [16]u32 = [0; 16]
    for j in 0..16 {
        cj := chunk +% Cast[u64](j)
        lo_arr[j] = Trunc[u32](cj)
        hi_arr[j] = Trunc[u32](cj >> 32)
    }
    lo := simd.Vec[u32, 16].FromArray(lo_arr)
    hi := simd.Vec[u32, 16].FromArray(hi_arr)
    iv0 := simd.Vec[u32, 16].Splat(iv[0])
    iv1 := simd.Vec[u32, 16].Splat(iv[1])
    iv2 := simd.Vec[u32, 16].Splat(iv[2])
    iv3 := simd.Vec[u32, 16].Splat(iv[3])
    v64 := simd.Vec[u32, 16].Splat(64)
    var h: [8]simd.Vec[u32, 16] = [iv0, iv1, iv2, iv3,
        simd.Vec[u32, 16].Splat(iv[4]), simd.Vec[u32, 16].Splat(iv[5]),
        simd.Vec[u32, 16].Splat(iv[6]), simd.Vec[u32, 16].Splat(iv[7])]
    var m: [16]simd.Vec[u32, 16] = [simd.Vec[u32, 16].Zero(); 16]
    unsafe "caller verified data.Len() >= 16384" {
        dp := raw.Data(data)
        for b in 0..16 {
            B3Transpose16(dp, b, mut m)
            var flags: u32 = 0
            if b == 0 {
                flags = B3ChunkStart
            }
            if b == 15 {
                flags = B3ChunkEnd
            }
            var s: [16]simd.Vec[u32, 16] = [h[0], h[1], h[2], h[3], h[4], h[5], h[6], h[7],
                iv0, iv1, iv2, iv3, lo, hi, v64, simd.Vec[u32, 16].Splat(flags)]
            B3Round[16](
                mut s,
                m[0],
                m[1],
                m[2],
                m[3],
                m[4],
                m[5],
                m[6],
                m[7],
                m[8],
                m[9],
                m[10],
                m[11],
                m[12],
                m[13],
                m[14],
                m[15],
            )
            B3Round[16](
                mut s,
                m[2],
                m[6],
                m[3],
                m[10],
                m[7],
                m[0],
                m[4],
                m[13],
                m[1],
                m[11],
                m[12],
                m[5],
                m[9],
                m[14],
                m[15],
                m[8],
            )
            B3Round[16](
                mut s,
                m[3],
                m[4],
                m[10],
                m[12],
                m[13],
                m[2],
                m[7],
                m[14],
                m[6],
                m[5],
                m[9],
                m[0],
                m[11],
                m[15],
                m[8],
                m[1],
            )
            B3Round[16](
                mut s,
                m[10],
                m[7],
                m[12],
                m[9],
                m[14],
                m[3],
                m[13],
                m[15],
                m[4],
                m[0],
                m[11],
                m[2],
                m[5],
                m[8],
                m[1],
                m[6],
            )
            B3Round[16](
                mut s,
                m[12],
                m[13],
                m[9],
                m[11],
                m[15],
                m[10],
                m[14],
                m[8],
                m[7],
                m[2],
                m[5],
                m[3],
                m[0],
                m[1],
                m[6],
                m[4],
            )
            B3Round[16](
                mut s,
                m[9],
                m[14],
                m[11],
                m[5],
                m[8],
                m[12],
                m[15],
                m[1],
                m[13],
                m[3],
                m[0],
                m[10],
                m[2],
                m[6],
                m[4],
                m[7],
            )
            B3Round[16](
                mut s,
                m[11],
                m[15],
                m[5],
                m[0],
                m[1],
                m[9],
                m[8],
                m[6],
                m[14],
                m[10],
                m[2],
                m[12],
                m[3],
                m[4],
                m[7],
                m[13],
            )
            for k in 0..8 {
                h[k] = s[k] ^ s[k + 8]
            }
        }
    }
    for k in 0..8 {
        a := h[k].ToArray()
        for j in 0..16 {
            out[j][k] = a[j]
        }
    }
}

// B3Transpose8Half loads words 8*half..8*half+7 of block b across 8 chunks and
// transposes the 8x8 u32 matrix in 3 radix-2 interleave stages.
B3Transpose8Half(dp: *u8, b: int, half: int, m: mut [16]simd.Vec[u32, 8]) cpu "avx2" {
    var r: [8]simd.Vec[u32, 8] = [simd.Vec[u32, 8].Zero(); 8]
    off := 64 *% b +% 32 *% half
    unsafe "caller guarantees data has at least 8192 bytes and 0 <= b < 16" {
        for j in 0..8 {
            r[j] = raw.Read(raw.PtrCast[
                u8,
                simd.Vec[u8, 32],
            ](raw.Offset(dp, 1024 *% j +% off))).Reinterpret[
                u32,
                8,
            ]()
        }
    }
    var t1: [8]simd.Vec[u32, 8] = [simd.Vec[u32, 8].Zero(); 8]
    for j in 0..4 {
        t1[2 * j] = r[j].InterleaveLo(r[j + 4])
        t1[2 * j + 1] = r[j].InterleaveHi(r[j + 4])
    }
    var t2: [8]simd.Vec[u32, 8] = [simd.Vec[u32, 8].Zero(); 8]
    for j in 0..4 {
        t2[2 * j] = t1[j].InterleaveLo(t1[j + 4])
        t2[2 * j + 1] = t1[j].InterleaveHi(t1[j + 4])
    }
    base := 8 * half
    for j in 0..4 {
        m[base + 2 * j] = t2[j].InterleaveLo(t2[j + 4])
        m[base + 2 * j + 1] = t2[j].InterleaveHi(t2[j + 4])
    }
}

B3Chunks8Avx2(data: []u8, chunk: u64, out: mut [8][8]u32) cpu "avx2" {
    iv := &B3IV
    var lo_arr: [8]u32 = [0; 8]
    var hi_arr: [8]u32 = [0; 8]
    for j in 0..8 {
        cj := chunk +% Cast[u64](j)
        lo_arr[j] = Trunc[u32](cj)
        hi_arr[j] = Trunc[u32](cj >> 32)
    }
    lo := simd.Vec[u32, 8].FromArray(lo_arr)
    hi := simd.Vec[u32, 8].FromArray(hi_arr)
    iv0 := simd.Vec[u32, 8].Splat(iv[0])
    iv1 := simd.Vec[u32, 8].Splat(iv[1])
    iv2 := simd.Vec[u32, 8].Splat(iv[2])
    iv3 := simd.Vec[u32, 8].Splat(iv[3])
    v64 := simd.Vec[u32, 8].Splat(64)
    var h: [8]simd.Vec[u32, 8] = [iv0, iv1, iv2, iv3,
        simd.Vec[u32, 8].Splat(iv[4]), simd.Vec[u32, 8].Splat(iv[5]),
        simd.Vec[u32, 8].Splat(iv[6]), simd.Vec[u32, 8].Splat(iv[7])]
    var m: [16]simd.Vec[u32, 8] = [simd.Vec[u32, 8].Zero(); 16]
    unsafe "caller verified data.Len() >= 8192" {
        dp := raw.Data(data)
        for b in 0..16 {
            B3Transpose8Half(dp, b, 0, mut m)
            B3Transpose8Half(dp, b, 1, mut m)
            var flags: u32 = 0
            if b == 0 {
                flags = B3ChunkStart
            }
            if b == 15 {
                flags = B3ChunkEnd
            }
            var s: [16]simd.Vec[u32, 8] = [h[0], h[1], h[2], h[3], h[4], h[5], h[6], h[7],
                iv0, iv1, iv2, iv3, lo, hi, v64, simd.Vec[u32, 8].Splat(flags)]
            B3Round[8](
                mut s,
                m[0],
                m[1],
                m[2],
                m[3],
                m[4],
                m[5],
                m[6],
                m[7],
                m[8],
                m[9],
                m[10],
                m[11],
                m[12],
                m[13],
                m[14],
                m[15],
            )
            B3Round[8](
                mut s,
                m[2],
                m[6],
                m[3],
                m[10],
                m[7],
                m[0],
                m[4],
                m[13],
                m[1],
                m[11],
                m[12],
                m[5],
                m[9],
                m[14],
                m[15],
                m[8],
            )
            B3Round[8](
                mut s,
                m[3],
                m[4],
                m[10],
                m[12],
                m[13],
                m[2],
                m[7],
                m[14],
                m[6],
                m[5],
                m[9],
                m[0],
                m[11],
                m[15],
                m[8],
                m[1],
            )
            B3Round[8](
                mut s,
                m[10],
                m[7],
                m[12],
                m[9],
                m[14],
                m[3],
                m[13],
                m[15],
                m[4],
                m[0],
                m[11],
                m[2],
                m[5],
                m[8],
                m[1],
                m[6],
            )
            B3Round[8](
                mut s,
                m[12],
                m[13],
                m[9],
                m[11],
                m[15],
                m[10],
                m[14],
                m[8],
                m[7],
                m[2],
                m[5],
                m[3],
                m[0],
                m[1],
                m[6],
                m[4],
            )
            B3Round[8](
                mut s,
                m[9],
                m[14],
                m[11],
                m[5],
                m[8],
                m[12],
                m[15],
                m[1],
                m[13],
                m[3],
                m[0],
                m[10],
                m[2],
                m[6],
                m[4],
                m[7],
            )
            B3Round[8](
                mut s,
                m[11],
                m[15],
                m[5],
                m[0],
                m[1],
                m[9],
                m[8],
                m[6],
                m[14],
                m[10],
                m[2],
                m[12],
                m[3],
                m[4],
                m[7],
                m[13],
            )
            for k in 0..8 {
                h[k] = s[k] ^ s[k + 8]
            }
        }
    }
    for k in 0..8 {
        a := h[k].ToArray()
        for j in 0..8 {
            out[j][k] = a[j]
        }
    }
}

/// Computes the chaining values of 16 consecutive 1024-byte BLAKE3 chunks
/// (data.Len() >= 16384) using AVX-512F when available. Returns false without
/// writing if AVX-512F is unavailable or data is too short.
export Blake3Chunks16(data: []u8, chunk: u64, out: mut [16][8]u32): bool {
    if Target.os == Os.Freestanding || data.Len() < 16384 {
        return false
    }
    if simd.Cpu().Has("avx512f") {
        unsafe "Cpu() reports avx512f, which B3Chunks16Avx512 requires" {
            B3Chunks16Avx512(data, chunk, out)
        }
        return true
    }
    if simd.Cpu().Has("avx2") {
        var lo: [8][8]u32 = [[0; 8]; 8]
        var hi: [8][8]u32 = [[0; 8]; 8]
        unsafe "Cpu() reports avx2, which B3Chunks8Avx2 requires" {
            B3Chunks8Avx2(data[0..8192], chunk, mut lo)
            B3Chunks8Avx2(data[8192..16384], chunk +% 8, mut hi)
        }
        for j in 0..8 {
            out[j] = lo[j]
            out[j + 8] = hi[j]
        }
        return true
    }
    return false
}

B3RotR32(x: u32, const n: int): u32 {
    return (x >> n) | (x << (32 - n))
}

B3GScalar(s: mut [16]u32, a: int, b: int, c: int, d: int, x: u32, y: u32) {
    s[a] = s[a] +% s[b] +% x
    s[d] = B3RotR32(s[d] ^ s[a], 16)
    s[c] = s[c] +% s[d]
    s[b] = B3RotR32(s[b] ^ s[c], 12)
    s[a] = s[a] +% s[b] +% y
    s[d] = B3RotR32(s[d] ^ s[a], 8)
    s[c] = s[c] +% s[d]
    s[b] = B3RotR32(s[b] ^ s[c], 7)
}

B3RoundScalar(s: mut [16]u32, x0: u32, x1: u32, x2: u32, x3: u32, x4: u32, x5: u32, x6: u32, x7: u32,
    x8: u32, x9: u32, x10: u32, x11: u32, x12: u32, x13: u32, x14: u32, x15: u32) {
    B3GScalar(s, 0, 4, 8, 12, x0, x1)
    B3GScalar(s, 1, 5, 9, 13, x2, x3)
    B3GScalar(s, 2, 6, 10, 14, x4, x5)
    B3GScalar(s, 3, 7, 11, 15, x6, x7)
    B3GScalar(s, 0, 5, 10, 15, x8, x9)
    B3GScalar(s, 1, 6, 11, 12, x10, x11)
    B3GScalar(s, 2, 7, 8, 13, x12, x13)
    B3GScalar(s, 3, 4, 9, 14, x14, x15)
}

/// Fast one-shot BLAKE3 hash for inputs of at most 64 bytes with unchecked
/// unaligned word loads/stores and no dead second-half XORs.
export Blake3Short64(data: []u8): [32]u8 {
    n := data.Len()
    iv := &B3IV
    var m: [16]u32 = [0; 16]
    if n == 64 {
        unsafe "n == 64 so 16 u32 unaligned reads are strictly in bounds" {
            dp := raw.Data(data)
            for i in 0..16 {
                m[i] = raw.ReadUnaligned(raw.PtrCast[u8, u32](raw.Offset(dp, 4 *% i)))
            }
        }
    } else {
        var buf: [64]u8 = [0; 64]
        if n > 0 {
            (mut buf[0..n]).CopyFrom(data)
        }
        unsafe "buf has 64 bytes" {
            bp := raw.Data(&buf)
            for i in 0..16 {
                m[i] = raw.ReadUnaligned(raw.PtrCast[u8, u32](raw.Offset(bp, 4 *% i)))
            }
        }
    }
    var s: [16]u32 = [iv[0], iv[1], iv[2], iv[3], iv[4], iv[5], iv[6], iv[7],
        iv[0], iv[1], iv[2], iv[3], 0, 0, Trunc[u32](n), 11]
    B3RoundScalar(
        mut s,
        m[0],
        m[1],
        m[2],
        m[3],
        m[4],
        m[5],
        m[6],
        m[7],
        m[8],
        m[9],
        m[10],
        m[11],
        m[12],
        m[13],
        m[14],
        m[15],
    )
    B3RoundScalar(
        mut s,
        m[2],
        m[6],
        m[3],
        m[10],
        m[7],
        m[0],
        m[4],
        m[13],
        m[1],
        m[11],
        m[12],
        m[5],
        m[9],
        m[14],
        m[15],
        m[8],
    )
    B3RoundScalar(
        mut s,
        m[3],
        m[4],
        m[10],
        m[12],
        m[13],
        m[2],
        m[7],
        m[14],
        m[6],
        m[5],
        m[9],
        m[0],
        m[11],
        m[15],
        m[8],
        m[1],
    )
    B3RoundScalar(
        mut s,
        m[10],
        m[7],
        m[12],
        m[9],
        m[14],
        m[3],
        m[13],
        m[15],
        m[4],
        m[0],
        m[11],
        m[2],
        m[5],
        m[8],
        m[1],
        m[6],
    )
    B3RoundScalar(
        mut s,
        m[12],
        m[13],
        m[9],
        m[11],
        m[15],
        m[10],
        m[14],
        m[8],
        m[7],
        m[2],
        m[5],
        m[3],
        m[0],
        m[1],
        m[6],
        m[4],
    )
    B3RoundScalar(
        mut s,
        m[9],
        m[14],
        m[11],
        m[5],
        m[8],
        m[12],
        m[15],
        m[1],
        m[13],
        m[3],
        m[0],
        m[10],
        m[2],
        m[6],
        m[4],
        m[7],
    )
    B3RoundScalar(
        mut s,
        m[11],
        m[15],
        m[5],
        m[0],
        m[1],
        m[9],
        m[8],
        m[6],
        m[14],
        m[10],
        m[2],
        m[12],
        m[3],
        m[4],
        m[7],
        m[13],
    )
    var out: [32]u8 = [0; 32]
    unsafe "out has 32 bytes" {
        op := raw.DataMut(mut out)
        for i in 0..8 {
            raw.WriteUnaligned(raw.PtrCast[u8, u32](raw.Offset(op, 4 *% i)), s[i] ^ s[i +% 8])
        }
    }
    return out
}

/// Computes the chaining values of 8 consecutive 1024-byte BLAKE3 chunks
/// (data.Len() >= 8192) using AVX2 when available. Returns false without
/// writing if AVX2 is unavailable or data is too short.
export Blake3Chunks8(data: []u8, chunk: u64, out: mut [8][8]u32): bool {
    if Target.os == Os.Freestanding || data.Len() < 8192 {
        return false
    }
    if !simd.Cpu().Has("avx2") {
        return false
    }
    unsafe "Cpu() reports avx2, which B3Chunks8Avx2 requires" {
        B3Chunks8Avx2(data, chunk, out)
    }
    return true
}
