// Why: zlib streams (RFC 1950) check Adler-32 on every input and output byte,
// and 16-byte SIMD lags behind AVX2 and AVX-512BW on wide x86_64 CPUs.
//
// What: Adler32Update, the runtime-dispatched Adler-32 kernel with 64-byte
// AVX-512BW, 64-byte AVX2 (2x32B) and 32-byte SSE2/NEON loops plus an 8-byte
// SWAR tail.
//
// How: each vector block accumulates byte sums (vs), prefix sums of vs (vp)
// and linearly weighted byte sums (vw) using widening multiplies, reducing
// modulo 65521 only every 1024 blocks so no u16 or u32 lane ever wraps.
// Safe callers (std.compress) call Adler32Update without holding unsafe code.

import std.raw
import std.simd

const AdlerMod: u64 = 65521
const AdlerBlocks64 = 1024
const AdlerBlocks32 = 1024

const AdlerW64: [64]u8 = [
    64, 63, 62, 61, 60, 59, 58, 57, 56, 55, 54, 53, 52, 51, 50, 49,
    48, 47, 46, 45, 44, 43, 42, 41, 40, 39, 38, 37, 36, 35, 34, 33,
    32, 31, 30, 29, 28, 27, 26, 25, 24, 23, 22, 21, 20, 19, 18, 17,
    16, 15, 14, 13, 12, 11, 10, 9, 8, 7, 6, 5, 4, 3, 2, 1,
]
const AdlerW32Lo: [32]u8 = [
    64, 63, 62, 61, 60, 59, 58, 57, 56, 55, 54, 53, 52, 51, 50, 49,
    48, 47, 46, 45, 44, 43, 42, 41, 40, 39, 38, 37, 36, 35, 34, 33,
]
const AdlerW32Hi: [32]u8 = [
    32, 31, 30, 29, 28, 27, 26, 25, 24, 23, 22, 21, 20, 19, 18, 17,
    16, 15, 14, 13, 12, 11, 10, 9, 8, 7, 6, 5, 4, 3, 2, 1,
]
const AdlerW16Lo: [16]u8 = [32, 31, 30, 29, 28, 27, 26, 25, 24, 23, 22, 21, 20, 19, 18, 17]
const AdlerW16Hi: [16]u8 = [16, 15, 14, 13, 12, 11, 10, 9, 8, 7, 6, 5, 4, 3, 2, 1]

const AdlerLaneMask: u64 = 0x00FF00FF00FF00FF
const AdlerLaneSum: u64 = 0x0001000100010001
const AdlerLaneEven: u64 = 0x0008000600040002
const AdlerLaneOdd: u64 = 0x0007000500030001

// AdlerAvx512 runs 64-byte blocks with 512-bit AVX-512BW registers.
// Per block each u16 lane of sums <= 510, ws <= 255*(64+32) = 24,480;
// each u32 lane of vs gains <= 1,020, vp after 1024 blocks <= 5.35e8 < 2^32.
AdlerAvx512(
    s1_in: u64,
    s2_in: u64,
    data: []u8,
    start: int,
    total_blocks: int,
): (s1: u64, s2: u64) cpu "avx512bw" {
    w64 := simd.Vec[u8, 64].FromArray(AdlerW64)
    var s1 := s1_in
    var s2 := s2_in
    var p := start
    var rem := total_blocks
    unsafe "caller guarantees start >= 0 and start + total_blocks * 64 <= data.Len()" {
        dp := raw.Data(data)
        for rem > 0 {
            nb := if rem > AdlerBlocks64 { AdlerBlocks64 } else { rem }
            var vs := simd.Vec[u32, 16].Zero()
            var vp := simd.Vec[u32, 16].Zero()
            var vw := simd.Vec[u32, 16].Zero()
            for _ in 0..nb {
                a := raw.Read(raw.PtrCast[u8, simd.Vec[u8, 64]](raw.Offset(dp, p)))
                vp = vp +% vs
                sums := a.WidenLo[u16, 32]() +% a.WidenHi[u16, 32]()
                ws := a.MulWidenLo[u16, 32](w64) +% a.MulWidenHi[u16, 32](w64)
                vs = vs +% sums.WidenLo[u32, 16]() +% sums.WidenHi[u32, 16]()
                vw = vw +% ws.WidenLo[u32, 16]() +% ws.WidenHi[u32, 16]()
                p = p +% 64
            }
            t1 := s1 + Cast[u64](vs.ReduceSumWide())
            t2 := s2 + 64 * Cast[u64](nb) * s1 + 64 * Cast[u64](vp.ReduceSumWide()) + Cast[u64](vw.ReduceSumWide())
            s1 = t1 % AdlerMod
            s2 = t2 % AdlerMod
            rem -= nb
        }
    }
    return (s1, s2)
}

// AdlerAvx2 runs 64-byte blocks with 2x32-byte AVX2 loads.
// Per block each u16 lane of sums <= 1,020, ws <= 255*(64+48+32+16) = 40,800;
// each u32 lane of vs gains <= 2,040, vp after 1024 blocks <= 1.07e9 < 2^32.
AdlerAvx2(
    s1_in: u64,
    s2_in: u64,
    data: []u8,
    start: int,
    total_blocks: int,
): (s1: u64, s2: u64) cpu "avx2" {
    w0 := simd.Vec[u8, 32].FromArray(AdlerW32Lo)
    w1 := simd.Vec[u8, 32].FromArray(AdlerW32Hi)
    var s1 := s1_in
    var s2 := s2_in
    var p := start
    var rem := total_blocks
    unsafe "caller guarantees start >= 0 and start + total_blocks * 64 <= data.Len()" {
        dp := raw.Data(data)
        for rem > 0 {
            nb := if rem > AdlerBlocks64 { AdlerBlocks64 } else { rem }
            var vs := simd.Vec[u32, 8].Zero()
            var vp := simd.Vec[u32, 8].Zero()
            var vw := simd.Vec[u32, 8].Zero()
            for _ in 0..nb {
                a := raw.Read(raw.PtrCast[u8, simd.Vec[u8, 32]](raw.Offset(dp, p)))
                b := raw.Read(raw.PtrCast[u8, simd.Vec[u8, 32]](raw.Offset(dp, p +% 32)))
                vp = vp +% vs
                sums := a.WidenLo[
                    u16,
                    16,
                ]() +% a.WidenHi[u16, 16]() +% b.WidenLo[u16, 16]() +% b.WidenHi[u16, 16]()
                ws := a.MulWidenLo[
                    u16,
                    16,
                ](w0) +% a.MulWidenHi[
                    u16,
                    16,
                ](w0) +% b.MulWidenLo[u16, 16](w1) +% b.MulWidenHi[u16, 16](w1)
                vs = vs +% sums.WidenLo[u32, 8]() +% sums.WidenHi[u32, 8]()
                vw = vw +% ws.WidenLo[u32, 8]() +% ws.WidenHi[u32, 8]()
                p = p +% 64
            }
            t1 := s1 + Cast[u64](vs.ReduceSumWide())
            t2 := s2 + 64 * Cast[u64](nb) * s1 + 64 * Cast[u64](vp.ReduceSumWide()) + Cast[u64](vw.ReduceSumWide())
            s1 = t1 % AdlerMod
            s2 = t2 % AdlerMod
            rem -= nb
        }
    }
    return (s1, s2)
}

// AdlerVec32 runs 32-byte blocks on the baseline 128-bit vector ISA.
AdlerVec32(s1_in: u64, s2_in: u64, data: []u8, start: int, total_blocks: int): (s1: u64, s2: u64) {
    w0 := simd.Vec[u8, 16].FromArray(AdlerW16Lo)
    w1 := simd.Vec[u8, 16].FromArray(AdlerW16Hi)
    var s1 := s1_in
    var s2 := s2_in
    var p := start
    var rem := total_blocks
    unsafe "caller guarantees start >= 0 and start + total_blocks * 32 <= data.Len()" {
        dp := raw.Data(data)
        for rem > 0 {
            nb := if rem > AdlerBlocks32 { AdlerBlocks32 } else { rem }
            var vs := simd.Vec[u32, 4].Zero()
            var vp := simd.Vec[u32, 4].Zero()
            var vw := simd.Vec[u32, 4].Zero()
            for _ in 0..nb {
                a := raw.Read(raw.PtrCast[u8, simd.Vec[u8, 16]](raw.Offset(dp, p)))
                b := raw.Read(raw.PtrCast[u8, simd.Vec[u8, 16]](raw.Offset(dp, p +% 16)))
                vp = vp +% vs
                sums := a.WidenLo[
                    u16,
                    8,
                ]() +% a.WidenHi[u16, 8]() +% b.WidenLo[u16, 8]() +% b.WidenHi[u16, 8]()
                ws := a.MulWidenLo[
                    u16,
                    8,
                ](w0) +% a.MulWidenHi[
                    u16,
                    8,
                ](w0) +% b.MulWidenLo[u16, 8](w1) +% b.MulWidenHi[u16, 8](w1)
                vs = vs +% sums.WidenLo[u32, 4]() +% sums.WidenHi[u32, 4]()
                vw = vw +% ws.WidenLo[u32, 4]() +% ws.WidenHi[u32, 4]()
                p = p +% 32
            }
            t1 := s1 + Cast[u64](vs.ReduceSumWide())
            t2 := s2 + 32 * Cast[u64](nb) * s1 + 32 * Cast[u64](vp.ReduceSumWide()) + Cast[u64](vw.ReduceSumWide())
            s1 = t1 % AdlerMod
            s2 = t2 % AdlerMod
            rem -= nb
        }
    }
    return (s1, s2)
}

/// Updates the Adler-32 state s (s2 << 16 | s1) over data using AVX-512BW,
/// AVX2, or baseline 128-bit SIMD. O(data.Len()); allocates nothing.
export Adler32Update(s: u32, data: []u8): u32 {
    var s1 := u64(s & 0xFFFF)
    var s2 := u64(s >> 16)
    n := data.Len()
    var i := 0
    if Target.os != Os.Freestanding {
        if n >= 64 {
            nb64 := n >> 6
            if simd.Cpu().Has("avx512bw") {
                unsafe "Cpu() reports avx512bw, which AdlerAvx512 requires" {
                    r := AdlerAvx512(s1, s2, data, 0, nb64)
                    s1 = r.s1
                    s2 = r.s2
                }
                i = nb64 << 6
            } else if simd.Cpu().Has("avx2") {
                unsafe "Cpu() reports avx2, which AdlerAvx2 requires" {
                    r := AdlerAvx2(s1, s2, data, 0, nb64)
                    s1 = r.s1
                    s2 = r.s2
                }
                i = nb64 << 6
            }
        }
        if n - i >= 32 {
            nb32 := (n - i) >> 5
            r := AdlerVec32(s1, s2, data, i, nb32)
            s1 = r.s1
            s2 = r.s2
            i += nb32 << 5
        }
    }
    unsafe "i <= n and all loads stay within data[0..n]" {
        dp := raw.Data(data)
        for i +% 8 <= n {
            w := raw.ReadUnaligned(raw.PtrCast[u8, u64](raw.Offset(dp, i)))
            ev := w & AdlerLaneMask
            od := (w >> 8) & AdlerLaneMask
            sum := ((ev +% od) *% AdlerLaneSum) >> 48
            wsum := ((ev *% AdlerLaneEven) >> 48) +% ((od *% AdlerLaneOdd) >> 48)
            s2 = s2 +% (s1 << 3) +% wsum
            s1 = s1 +% sum
            i = i +% 8
            if s1 >= 0x40000000 {
                s1 = s1 % AdlerMod
                s2 = s2 % AdlerMod
            }
        }
        for i < n {
            s1 = s1 +% u64(raw.Read(raw.Offset(dp, i)))
            s2 = s2 +% s1
            i = i +% 1
        }
    }
    return Trunc[u32](((s2 % AdlerMod) << 16) | (s1 % AdlerMod))
}
