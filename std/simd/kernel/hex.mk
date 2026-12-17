// Why: hex encoding and decoding of hashes, buffers and dumps scales linearly
// with vector width (64B AVX-512BW and 32B AVX2 Lookup16 shuffles), and
// encoding directly into a trusted ASCII str skips UTF-8 re-validation.
//
// What: HexEncodeKernel, HexEncodeStrKernel, and HexDecodeKernel with
// AVX-512BW (64->128), AVX2 (32->64), and baseline 128-bit (16->32) loops.
//
// How: encoding maps high and low nibbles through Lookup16 and interleaves
// them; decoding validates and maps digits/letters branchlessly and packs
// pairs via DeinterleaveEven.

import std.raw
import std.simd

const HexDigitArr: [16]u8 = [
    0x30,
    0x31,
    0x32,
    0x33,
    0x34,
    0x35,
    0x36,
    0x37,
    0x38,
    0x39,
    0x61,
    0x62,
    0x63,
    0x64,
    0x65,
    0x66,
]

HexEncAvx512(dst: mut []u8, data: []u8): int cpu "avx512bw" {
    digits := simd.Vec[u8, 16].FromArray(HexDigitArr)
    nibble := simd.Vec[u8, 64].Splat(15)
    n := data.Len()
    var i := 0
    unsafe "caller guarantees dst.Len() >= 2 * data.Len()" {
        dp := raw.Data(data)
        op := raw.DataMut(dst)
        for n -% i >= 64 {
            v := raw.Read(raw.PtrCast[u8, simd.Vec[u8, 64]](raw.Offset(dp, i)))
            hi := simd.Lookup16[64](v >> 4, digits)
            lo := simd.Lookup16[64](v & nibble, digits)
            raw.Write(
                raw.PtrCast[u8, simd.Vec[u8, 64]](raw.Offset(op, 2 *% i)),
                hi.InterleaveLo(lo),
            )
            raw.Write(
                raw.PtrCast[u8, simd.Vec[u8, 64]](raw.Offset(op, 2 *% i +% 64)),
                hi.InterleaveHi(lo),
            )
            i = i +% 64
        }
    }
    return i
}

HexEncAvx2(dst: mut []u8, data: []u8, i0: int): int cpu "avx2" {
    digits := simd.Vec[u8, 16].FromArray(HexDigitArr)
    nibble := simd.Vec[u8, 32].Splat(15)
    n := data.Len()
    var i := i0
    unsafe "caller guarantees dst.Len() >= 2 * data.Len()" {
        dp := raw.Data(data)
        op := raw.DataMut(dst)
        for n -% i >= 32 {
            v := raw.Read(raw.PtrCast[u8, simd.Vec[u8, 32]](raw.Offset(dp, i)))
            hi := simd.Lookup16[32](v >> 4, digits)
            lo := simd.Lookup16[32](v & nibble, digits)
            raw.Write(
                raw.PtrCast[u8, simd.Vec[u8, 32]](raw.Offset(op, 2 *% i)),
                hi.InterleaveLo(lo),
            )
            raw.Write(
                raw.PtrCast[u8, simd.Vec[u8, 32]](raw.Offset(op, 2 *% i +% 32)),
                hi.InterleaveHi(lo),
            )
            i = i +% 32
        }
    }
    return i
}

HexEncBase(dst: mut []u8, data: []u8, i0: int): int {
    digits := simd.Vec[u8, 16].FromArray(HexDigitArr)
    nibble := simd.Vec[u8, 16].Splat(15)
    n := data.Len()
    var i := i0
    unsafe "caller guarantees dst.Len() >= 2 * data.Len()" {
        dp := raw.Data(data)
        op := raw.DataMut(dst)
        for n -% i >= 16 {
            v := raw.Read(raw.PtrCast[u8, simd.Vec[u8, 16]](raw.Offset(dp, i)))
            hi := simd.Lookup16[16](v >> 4, digits)
            lo := simd.Lookup16[16](v & nibble, digits)
            raw.Write(
                raw.PtrCast[u8, simd.Vec[u8, 16]](raw.Offset(op, 2 *% i)),
                hi.InterleaveLo(lo),
            )
            raw.Write(
                raw.PtrCast[u8, simd.Vec[u8, 16]](raw.Offset(op, 2 *% i +% 16)),
                hi.InterleaveHi(lo),
            )
            i = i +% 16
        }
    }
    return i
}

/// Encodes whole SIMD blocks of data as lowercase hex into dst (must hold >= 2 * data.Len() bytes),
/// returning the number of input bytes encoded.
export HexEncodeKernel(dst: mut []u8, data: []u8): int {
    n := data.Len()
    if dst.Len() < 2 * n {
        raw.Fail(2, "HexEncodeKernel: dst too short")
    }
    if Target.os == Os.Freestanding {
        return 0
    }
    var i := 0
    if n >= 64 {
        if simd.Cpu().Has("avx512bw") {
            unsafe "Cpu() reports avx512bw, which HexEncAvx512 requires" {
                i = HexEncAvx512(dst, data)
            }
        } else if simd.Cpu().Has("avx2") {
            unsafe "Cpu() reports avx2, which HexEncAvx2 requires" {
                i = HexEncAvx2(dst, data, 0)
            }
        }
    } else if n >= 32 && simd.Cpu().Has("avx2") {
        unsafe "Cpu() reports avx2, which HexEncAvx2 requires" {
            i = HexEncAvx2(dst, data, 0)
        }
    }
    if n - i >= 16 {
        i = HexEncBase(dst, data, i)
    }
    return i
}

/// Encodes all of data as lowercase hex into dst (must hold >= 2 * data.Len() bytes)
/// and returns dst[0..2*n] as a valid ASCII str without re-scanning UTF-8.
export HexEncodeStrKernel(dst: mut []u8, data: []u8): str from dst {
    n := data.Len()
    total := 2 * n
    if dst.Len() < total {
        raw.Fail(2, "HexEncodeStrKernel: dst too short")
    }
    var i := 0
    if n >= 16 {
        i = HexEncodeKernel(dst, data)
    }
    dig := &HexDigitArr
    unsafe "all written bytes are ASCII hex digits and 0 <= 2*i < total <= dst.Len()" {
        dp := raw.Data(data)
        op := raw.DataMut(dst)
        for i < n {
            x := raw.Read(raw.Offset(dp, i))
            raw.Write(raw.Offset(op, 2 *% i), dig[int(x >> 4)])
            raw.Write(raw.Offset(op, 2 *% i +% 1), dig[int(x & 15)])
            i = i +% 1
        }
        return raw.Str(op, total)
    }
}

HexDecAvx512(dst: mut []u8, b: []u8): int cpu "avx512bw" {
    s30 := simd.Vec[u8, 64].Splat(0x30)
    s20 := simd.Vec[u8, 64].Splat(0x20)
    s61 := simd.Vec[u8, 64].Splat(0x61)
    s10 := simd.Vec[u8, 64].Splat(10)
    s6 := simd.Vec[u8, 64].Splat(6)
    low_byte := simd.Vec[u16, 32].Splat(0xFF)
    n := b.Len()
    m := dst.Len()
    var o := 0
    unsafe "loop guard ensures 2*o + 128 <= n and o + 64 <= m" {
        sp := raw.Data(b)
        op := raw.DataMut(dst)
        for n -% 2 *% o >= 128 && m -% o >= 64 {
            c0 := raw.Read(raw.PtrCast[u8, simd.Vec[u8, 64]](raw.Offset(sp, 2 *% o)))
            c1 := raw.Read(raw.PtrCast[u8, simd.Vec[u8, 64]](raw.Offset(sp, 2 *% o +% 64)))
            d0 := c0 -% s30
            l0 := (c0 | s20) -% s61
            id0 := d0 < s10
            il0 := l0 < s6
            d1 := c1 -% s30
            l1 := (c1 | s20) -% s61
            id1 := d1 < s10
            il1 := l1 < s6
            if !((id0 | il0) & (id1 | il1)).All() {
                break
            }
            w0 := id0.Select(d0, l0 +% s10).Reinterpret[u16, 32]()
            w1 := id1.Select(d1, l1 +% s10).Reinterpret[u16, 32]()
            p0 := (((w0 & low_byte) << 4) | (w0 >> 8)).Reinterpret[u8, 64]()
            p1 := (((w1 & low_byte) << 4) | (w1 >> 8)).Reinterpret[u8, 64]()
            raw.Write(raw.PtrCast[u8, simd.Vec[u8, 64]](raw.Offset(op, o)), p0.DeinterleaveEven(p1))
            o = o +% 64
        }
    }
    return o
}

HexDecAvx2(dst: mut []u8, b: []u8, o0: int): int cpu "avx2" {
    s30 := simd.Vec[u8, 32].Splat(0x30)
    s20 := simd.Vec[u8, 32].Splat(0x20)
    s61 := simd.Vec[u8, 32].Splat(0x61)
    s10 := simd.Vec[u8, 32].Splat(10)
    s6 := simd.Vec[u8, 32].Splat(6)
    low_byte := simd.Vec[u16, 16].Splat(0xFF)
    n := b.Len()
    m := dst.Len()
    var o := o0
    unsafe "loop guard ensures 2*o + 64 <= n and o + 32 <= m" {
        sp := raw.Data(b)
        op := raw.DataMut(dst)
        for n -% 2 *% o >= 64 && m -% o >= 32 {
            c0 := raw.Read(raw.PtrCast[u8, simd.Vec[u8, 32]](raw.Offset(sp, 2 *% o)))
            c1 := raw.Read(raw.PtrCast[u8, simd.Vec[u8, 32]](raw.Offset(sp, 2 *% o +% 32)))
            d0 := c0 -% s30
            l0 := (c0 | s20) -% s61
            id0 := d0 < s10
            il0 := l0 < s6
            d1 := c1 -% s30
            l1 := (c1 | s20) -% s61
            id1 := d1 < s10
            il1 := l1 < s6
            if !((id0 | il0) & (id1 | il1)).All() {
                break
            }
            w0 := id0.Select(d0, l0 +% s10).Reinterpret[u16, 16]()
            w1 := id1.Select(d1, l1 +% s10).Reinterpret[u16, 16]()
            p0 := (((w0 & low_byte) << 4) | (w0 >> 8)).Reinterpret[u8, 32]()
            p1 := (((w1 & low_byte) << 4) | (w1 >> 8)).Reinterpret[u8, 32]()
            raw.Write(raw.PtrCast[u8, simd.Vec[u8, 32]](raw.Offset(op, o)), p0.DeinterleaveEven(p1))
            o = o +% 32
        }
    }
    return o
}

HexDecBase(dst: mut []u8, b: []u8, o0: int): int {
    s30 := simd.Vec[u8, 16].Splat(0x30)
    s20 := simd.Vec[u8, 16].Splat(0x20)
    s61 := simd.Vec[u8, 16].Splat(0x61)
    s10 := simd.Vec[u8, 16].Splat(10)
    s6 := simd.Vec[u8, 16].Splat(6)
    low_byte := simd.Vec[u16, 8].Splat(0xFF)
    n := b.Len()
    m := dst.Len()
    var o := o0
    unsafe "loop guard ensures 2*o + 32 <= n and o + 16 <= m" {
        sp := raw.Data(b)
        op := raw.DataMut(dst)
        for n -% 2 *% o >= 32 && m -% o >= 16 {
            c0 := raw.Read(raw.PtrCast[u8, simd.Vec[u8, 16]](raw.Offset(sp, 2 *% o)))
            c1 := raw.Read(raw.PtrCast[u8, simd.Vec[u8, 16]](raw.Offset(sp, 2 *% o +% 16)))
            d0 := c0 -% s30
            l0 := (c0 | s20) -% s61
            id0 := d0 < s10
            il0 := l0 < s6
            d1 := c1 -% s30
            l1 := (c1 | s20) -% s61
            id1 := d1 < s10
            il1 := l1 < s6
            if !((id0 | il0) & (id1 | il1)).All() {
                break
            }
            w0 := id0.Select(d0, l0 +% s10).Reinterpret[u16, 8]()
            w1 := id1.Select(d1, l1 +% s10).Reinterpret[u16, 8]()
            p0 := (((w0 & low_byte) << 4) | (w0 >> 8)).Reinterpret[u8, 16]()
            p1 := (((w1 & low_byte) << 4) | (w1 >> 8)).Reinterpret[u8, 16]()
            raw.Write(raw.PtrCast[u8, simd.Vec[u8, 16]](raw.Offset(op, o)), p0.DeinterleaveEven(p1))
            o = o +% 16
        }
    }
    return o
}

/// Decodes valid SIMD hex blocks of b into dst using AVX-512BW, AVX2, or
/// baseline 128-bit SIMD, returning the number of bytes written.
export HexDecodeKernel(dst: mut []u8, b: []u8): int {
    if Target.os == Os.Freestanding {
        return 0
    }
    var o := 0
    n := b.Len()
    m := dst.Len()
    if n >= 128 && m >= 64 {
        if simd.Cpu().Has("avx512bw") {
            unsafe "Cpu() reports avx512bw, which HexDecAvx512 requires" {
                o = HexDecAvx512(dst, b)
            }
        } else if simd.Cpu().Has("avx2") {
            unsafe "Cpu() reports avx2, which HexDecAvx2 requires" {
                o = HexDecAvx2(dst, b, 0)
            }
        }
    } else if n >= 64 && m >= 32 && simd.Cpu().Has("avx2") {
        unsafe "Cpu() reports avx2, which HexDecAvx2 requires" {
            o = HexDecAvx2(dst, b, 0)
        }
    }
    if n - 2 * o >= 32 && m - o >= 16 {
        o = HexDecBase(dst, b, o)
    }
    return o
}
