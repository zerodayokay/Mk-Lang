// Why: shaders and host code need the standard GLSL.std.450 / HLSL math,
// bit-reinterpretation, packing, and precise floating-point primitives with
// matching CPU and GPU semantics.
//
// What: scalar f32 math, integer/bit intrinsics, half/snorm/unorm packing,
// IEEE finite/NaN/Inf tests, and per-operation NoContraction precise math.
//
// How: on CPU each function runs portable std.math or bit-exact Mk code; on
// GPU the compiler recognizes these std.gpu intrinsics and lowers them to
// native SPIR-V GLSL.std.450 / OpBitcast / NoContraction and HLSL ops.

import std.math

export const PiF32: f32 = 3.14159274
export const TwoPiF32: f32 = 6.28318548
export const HalfPiF32: f32 = 1.57079637

// --- Scalar f32 math ---

export gpu Abs(x: f32): f32 {
    return f32.FromBits(x.Bits() & 0x7FFFFFFF)
}

export gpu Min(a: f32, b: f32): f32 {
    return if a < b { a } else { b }
}

export gpu Max(a: f32, b: f32): f32 {
    return if a > b { a } else { b }
}

export gpu Clamp(x: f32, lo: f32, hi: f32): f32 {
    return Min(Max(x, lo), hi)
}

export gpu Saturate(x: f32): f32 {
    return Clamp(x, 0.0, 1.0)
}

export gpu Mix(a: f32, b: f32, t: f32): f32 {
    return a + (b - a) * t
}

export gpu Lerp(a: f32, b: f32, t: f32): f32 {
    return a + (b - a) * t
}

export gpu Step(edge: f32, x: f32): f32 {
    return if x < edge { 0.0 } else { 1.0 }
}

export gpu SmoothStep(edge0: f32, edge1: f32, x: f32): f32 {
    t := Saturate((x - edge0) / (edge1 - edge0))
    return t * t * (3.0 - 2.0 * t)
}

export gpu Sign(x: f32): f32 {
    if x > 0.0 {
        return 1.0
    }
    if x < 0.0 {
        return -1.0
    }
    return 0.0
}

export gpu Floor(x: f32): f32 {
    return math.FloorF32(x)
}

export gpu Ceil(x: f32): f32 {
    return math.CeilF32(x)
}

export gpu TruncF32(x: f32): f32 {
    return math.RoundToZeroF32(x)
}

/// Nearest integer with halfway cases rounded away from zero.
export gpu Round(x: f32): f32 {
    // Device round instructions may choose the even neighbour. Only exact
    // ties need adjustment. Adding half before truncating also moves values
    // immediately below a tie, so compare the discarded fraction instead.
    whole := TruncF32(x)
    if Abs(PreciseSub(x, whole)) >= 0.5 {
        return whole + Sign(x)
    }
    return whole
}

export gpu RoundEven(x: f32): f32 {
    return math.RoundEvenF32(x)
}

export gpu Fract(x: f32): f32 {
    return x - Floor(x)
}

export gpu Sqrt(x: f32): f32 {
    return Cast[f32](math.Sqrt(f64(x)))
}

export gpu InvSqrt(x: f32): f32 {
    return 1.0 / Sqrt(x)
}

export gpu Fma(a: f32, b: f32, c: f32): f32 {
    return math.FmaF32(a, b, c)
}

export gpu Pow(x: f32, y: f32): f32 {
    return math.PowF32(x, y)
}

export gpu Exp(x: f32): f32 {
    return math.ExpF32(x)
}

export gpu Exp2(x: f32): f32 {
    return math.Exp2F32(x)
}

export gpu Log(x: f32): f32 {
    return math.LogF32(x)
}

export gpu Log2(x: f32): f32 {
    return math.Log2F32(x)
}

export gpu Sin(x: f32): f32 {
    return math.SinF32(x)
}

export gpu Cos(x: f32): f32 {
    return math.CosF32(x)
}

export gpu Tan(x: f32): f32 {
    return math.TanF32(x)
}

export gpu Asin(x: f32): f32 {
    return math.AsinF32(x)
}

export gpu Acos(x: f32): f32 {
    return math.AcosF32(x)
}

export gpu Atan(x: f32): f32 {
    return math.AtanF32(x)
}

export gpu Atan2(y: f32, x: f32): f32 {
    return math.Atan2F32(y, x)
}

export gpu Sinh(x: f32): f32 {
    return math.SinhF32(x)
}

export gpu Cosh(x: f32): f32 {
    return math.CoshF32(x)
}

export gpu Tanh(x: f32): f32 {
    return math.TanhF32(x)
}

export gpu Degrees(rad: f32): f32 {
    return rad * (180.0 / PiF32)
}

export gpu Radians(deg: f32): f32 {
    return deg * (PiF32 / 180.0)
}

export gpu SelectF32(cond: bool, a: f32, b: f32): f32 {
    return if cond { a } else { b }
}

export gpu SelectU32(cond: bool, a: u32, b: u32): u32 {
    return if cond { a } else { b }
}

export gpu SelectI32(cond: bool, a: i32, b: i32): i32 {
    return if cond { a } else { b }
}

export gpu SelectVec2f(cond: Vec2b, a: Vec2f, b: Vec2f): Vec2f {
    return Vec2f(x: SelectF32(cond.x, a.x, b.x), y: SelectF32(cond.y, a.y, b.y))
}

export gpu SelectVec3f(cond: Vec3b, a: Vec3f, b: Vec3f): Vec3f {
    return Vec3f(
        x: SelectF32(cond.x, a.x, b.x),
        y: SelectF32(cond.y, a.y, b.y),
        z: SelectF32(cond.z, a.z, b.z),
    )
}

export gpu SelectVec4f(cond: Vec4b, a: Vec4f, b: Vec4f): Vec4f {
    return Vec4f(
        x: SelectF32(cond.x, a.x, b.x),
        y: SelectF32(cond.y, a.y, b.y),
        z: SelectF32(cond.z, a.z, b.z),
        w: SelectF32(cond.w, a.w, b.w),
    )
}

export gpu SelectVec2u(cond: Vec2b, a: Vec2u, b: Vec2u): Vec2u {
    return Vec2u(x: SelectU32(cond.x, a.x, b.x), y: SelectU32(cond.y, a.y, b.y))
}

export gpu SelectVec3u(cond: Vec3b, a: Vec3u, b: Vec3u): Vec3u {
    return Vec3u(
        x: SelectU32(cond.x, a.x, b.x),
        y: SelectU32(cond.y, a.y, b.y),
        z: SelectU32(cond.z, a.z, b.z),
    )
}

export gpu SelectVec4u(cond: Vec4b, a: Vec4u, b: Vec4u): Vec4u {
    return Vec4u(
        x: SelectU32(cond.x, a.x, b.x),
        y: SelectU32(cond.y, a.y, b.y),
        z: SelectU32(cond.z, a.z, b.z),
        w: SelectU32(cond.w, a.w, b.w),
    )
}

export gpu SelectVec2i(cond: Vec2b, a: Vec2i, b: Vec2i): Vec2i {
    return Vec2i(x: SelectI32(cond.x, a.x, b.x), y: SelectI32(cond.y, a.y, b.y))
}

export gpu SelectVec3i(cond: Vec3b, a: Vec3i, b: Vec3i): Vec3i {
    return Vec3i(
        x: SelectI32(cond.x, a.x, b.x),
        y: SelectI32(cond.y, a.y, b.y),
        z: SelectI32(cond.z, a.z, b.z),
    )
}

export gpu SelectVec4i(cond: Vec4b, a: Vec4i, b: Vec4i): Vec4i {
    return Vec4i(
        x: SelectI32(cond.x, a.x, b.x),
        y: SelectI32(cond.y, a.y, b.y),
        z: SelectI32(cond.z, a.z, b.z),
        w: SelectI32(cond.w, a.w, b.w),
    )
}

// --- Float-to-integer truncation ---

export gpu TruncF32ToI32(x: f32): i32 {
    return math.CastSatF32[i32](x)
}

export gpu TruncF32ToU32(x: f32): u32 {
    return math.CastSatF32[u32](x)
}

// --- IEEE classification ---

export gpu IsFinite(x: f32): bool {
    return (x.Bits() << 1) < (0x7F800000 << 1)
}

export gpu IsNan(x: f32): bool {
    return (x.Bits() << 1) > (0x7F800000 << 1)
}

export gpu IsInf(x: f32): bool {
    return (x.Bits() << 1) == (0x7F800000 << 1)
}

// --- Integer & bit operations ---

export gpu MinI32(a: i32, b: i32): i32 {
    return if a < b { a } else { b }
}

export gpu MaxI32(a: i32, b: i32): i32 {
    return if a > b { a } else { b }
}

export gpu ClampI32(x: i32, lo: i32, hi: i32): i32 {
    return MinI32(MaxI32(x, lo), hi)
}

export gpu AbsI32(x: i32): i32 {
    return if x < 0 { 0 -% x } else { x }
}

export gpu MinU32(a: u32, b: u32): u32 {
    return if a < b { a } else { b }
}

export gpu MaxU32(a: u32, b: u32): u32 {
    return if a > b { a } else { b }
}

export gpu ClampU32(x: u32, lo: u32, hi: u32): u32 {
    return MinU32(MaxU32(x, lo), hi)
}

export gpu CountOnes(x: u32): u32 {
    return Trunc[u32](math.OnesCount32(x))
}

export gpu LeadingZeros(x: u32): u32 {
    return Trunc[u32](math.LeadingZeros32(x))
}

export gpu TrailingZeros(x: u32): u32 {
    return Trunc[u32](math.TrailingZeros32(x))
}

export gpu ReverseBits(x: u32): u32 {
    var v := x
    v = ((v & 0x55555555) << 1) | ((v >> 1) & 0x55555555)
    v = ((v & 0x33333333) << 2) | ((v >> 2) & 0x33333333)
    v = ((v & 0x0F0F0F0F) << 4) | ((v >> 4) & 0x0F0F0F0F)
    v = ((v & 0x00FF00FF) << 8) | ((v >> 8) & 0x00FF00FF)
    return (v << 16) | (v >> 16)
}

export gpu FirstBitHigh(x: u32): u32 {
    if x == 0 {
        return 0xFFFFFFFF
    }
    return 31 - LeadingZeros(x)
}

export gpu FirstBitLow(x: u32): u32 {
    if x == 0 {
        return 0xFFFFFFFF
    }
    return TrailingZeros(x)
}

// --- Bit reinterpretation & packing ---

export gpu F32ToBits(x: f32): u32 {
    return x.Bits()
}

export gpu BitsToF32(b: u32): f32 {
    return f32.FromBits(b)
}

export gpu I32ToBits(x: i32): u32 {
    return Trunc[u32](x)
}

export gpu BitsToI32(b: u32): i32 {
    return Trunc[i32](b)
}

export gpu F16ToBits(x: F16): u16 {
    return x.bits
}

export gpu BitsToF16(b: u16): F16 {
    return F16(bits: b)
}

/// Converts f32 to IEEE 754 binary16 bits in the low 16 bits of a u32 without
/// requiring native ShaderF16 hardware capability.
export gpu F32ToF16Bits(x: f32): u32 {
    return u32(F16.FromF32(x).bits)
}

/// Converts IEEE 754 binary16 bits in the low 16 bits of a u32 to f32 without
/// requiring native ShaderF16 hardware capability.
export gpu F16BitsToF32(bits: u32): f32 {
    return F16(bits: Trunc[u16](bits & 0xFFFF)).ToF32()
}

export gpu PackHalf2x16(v: Vec2f): u32 {
    lo := u32(F16.FromF32(v.x).bits)
    hi := u32(F16.FromF32(v.y).bits)
    return lo | (hi << 16)
}

export gpu UnpackHalf2x16(p: u32): Vec2f {
    lo := F16(bits: Trunc[u16](p & 0xFFFF)).ToF32()
    hi := F16(bits: Trunc[u16]((p >> 16) & 0xFFFF)).ToF32()
    return Vec2f(x: lo, y: hi)
}

export gpu PackUnorm2x16(v: Vec2f): u32 {
    lo := TruncF32ToU32(Round(Saturate(v.x) * 65535.0)) & 0xFFFF
    hi := TruncF32ToU32(Round(Saturate(v.y) * 65535.0)) & 0xFFFF
    return lo | (hi << 16)
}

export gpu UnpackUnorm2x16(p: u32): Vec2f {
    lo := Cast[f32](p & 0xFFFF) / 65535.0
    hi := Cast[f32]((p >> 16) & 0xFFFF) / 65535.0
    return Vec2f(x: lo, y: hi)
}

export gpu PackSnorm2x16(v: Vec2f): u32 {
    lo := I32ToBits(TruncF32ToI32(Round(Clamp(v.x, -1.0, 1.0) * 32767.0))) & 0xFFFF
    hi := I32ToBits(TruncF32ToI32(Round(Clamp(v.y, -1.0, 1.0) * 32767.0))) & 0xFFFF
    return lo | (hi << 16)
}

export gpu UnpackSnorm2x16(p: u32): Vec2f {
    lo_i := BitsToI32(p << 16) >> 16
    hi_i := BitsToI32(p) >> 16
    return Vec2f(
        x: Clamp(Cast[f32](lo_i) / 32767.0, -1.0, 1.0),
        y: Clamp(Cast[f32](hi_i) / 32767.0, -1.0, 1.0),
    )
}

export gpu PackUnorm4x8(v: Vec4f): u32 {
    c0 := TruncF32ToU32(Round(Saturate(v.x) * 255.0)) & 0xFF
    c1 := TruncF32ToU32(Round(Saturate(v.y) * 255.0)) & 0xFF
    c2 := TruncF32ToU32(Round(Saturate(v.z) * 255.0)) & 0xFF
    c3 := TruncF32ToU32(Round(Saturate(v.w) * 255.0)) & 0xFF
    return c0 | (c1 << 8) | (c2 << 16) | (c3 << 24)
}

export gpu UnpackUnorm4x8(p: u32): Vec4f {
    return Vec4f(
        x: Cast[f32](p & 0xFF) / 255.0,
        y: Cast[f32]((p >> 8) & 0xFF) / 255.0,
        z: Cast[f32]((p >> 16) & 0xFF) / 255.0,
        w: Cast[f32]((p >> 24) & 0xFF) / 255.0,
    )
}

export gpu PackSnorm4x8(v: Vec4f): u32 {
    c0 := I32ToBits(TruncF32ToI32(Round(Clamp(v.x, -1.0, 1.0) * 127.0))) & 0xFF
    c1 := I32ToBits(TruncF32ToI32(Round(Clamp(v.y, -1.0, 1.0) * 127.0))) & 0xFF
    c2 := I32ToBits(TruncF32ToI32(Round(Clamp(v.z, -1.0, 1.0) * 127.0))) & 0xFF
    c3 := I32ToBits(TruncF32ToI32(Round(Clamp(v.w, -1.0, 1.0) * 127.0))) & 0xFF
    return c0 | (c1 << 8) | (c2 << 16) | (c3 << 24)
}

export gpu UnpackSnorm4x8(p: u32): Vec4f {
    i0 := BitsToI32(p << 24) >> 24
    i1 := BitsToI32(p << 16) >> 24
    i2 := BitsToI32(p << 8) >> 24
    i3 := BitsToI32(p) >> 24
    return Vec4f(
        x: Clamp(Cast[f32](i0) / 127.0, -1.0, 1.0),
        y: Clamp(Cast[f32](i1) / 127.0, -1.0, 1.0),
        z: Clamp(Cast[f32](i2) / 127.0, -1.0, 1.0),
        w: Clamp(Cast[f32](i3) / 127.0, -1.0, 1.0),
    )
}

// --- Per-operation precise floating-point (SPIR-V NoContraction / HLSL precise) ---
// These disable FMA contraction and algebraic reassociation on the exact
// operation without imposing global conservative arithmetic on the shader.

export gpu PreciseAdd(a: f32, b: f32): f32 {
    return a + b
}

export gpu PreciseSub(a: f32, b: f32): f32 {
    return a - b
}

export gpu PreciseMul(a: f32, b: f32): f32 {
    return a * b
}

export gpu PreciseDiv(a: f32, b: f32): f32 {
    return a / b
}

export gpu PreciseFma(a: f32, b: f32, c: f32): f32 {
    return math.FmaF32(a, b, c)
}

export gpu PreciseAdd3(a: Vec3f, b: Vec3f): Vec3f {
    return Vec3f(x: PreciseAdd(a.x, b.x), y: PreciseAdd(a.y, b.y), z: PreciseAdd(a.z, b.z))
}

export gpu PreciseSub3(a: Vec3f, b: Vec3f): Vec3f {
    return Vec3f(x: PreciseSub(a.x, b.x), y: PreciseSub(a.y, b.y), z: PreciseSub(a.z, b.z))
}

export gpu PreciseMul3(a: Vec3f, b: Vec3f): Vec3f {
    return Vec3f(x: PreciseMul(a.x, b.x), y: PreciseMul(a.y, b.y), z: PreciseMul(a.z, b.z))
}

export gpu PreciseDot3(a: Vec3f, b: Vec3f): f32 {
    p0 := PreciseMul(a.x, b.x)
    p1 := PreciseMul(a.y, b.y)
    p2 := PreciseMul(a.z, b.z)
    return PreciseAdd(PreciseAdd(p0, p1), p2)
}

export gpu PreciseDot4(a: Vec4f, b: Vec4f): f32 {
    p0 := PreciseMul(a.x, b.x)
    p1 := PreciseMul(a.y, b.y)
    p2 := PreciseMul(a.z, b.z)
    p3 := PreciseMul(a.w, b.w)
    return PreciseAdd(PreciseAdd(p0, p1), PreciseAdd(p2, p3))
}
