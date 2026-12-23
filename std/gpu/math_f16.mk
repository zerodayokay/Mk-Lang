// Why: half-precision IEEE-754 binary16 values cut GPU memory bandwidth in
// half and unlock native 16-bit ALU throughput on GPUs with ShaderF16, while
// staying bit-exact and portable on CPU.
//
// What: F16 (2-byte IEEE-754 binary16) with CPU+GPU conversions, bit
// reinterpretation, and arithmetic methods.
//
// How: F16 stores its IEEE-754 binary16 bit pattern in a u16 field. On CPU,
// FromF32/ToF32 implement exact round-to-nearest-even IEEE-754 conversion and
// arithmetic evaluates through f32. On GPU, the compiler lowers F16 directly
// to OpTypeFloat 16 (SPIR-V) / float16_t (HLSL SM 6.2) and tracks F16 ALU,
// storage, and uniform capabilities independently.

/// IEEE-754 binary16 (half-precision) floating-point scalar.
export struct F16 {
    export bits: u16
}

/// Construct an F16 directly from its IEEE-754 binary16 bit pattern.
export gpu F16.FromBits(bits: u16): F16 {
    return F16(bits)
}

/// Return the raw IEEE-754 binary16 bit pattern.
export gpu F16.ToBits(self): u16 {
    return self.bits
}

/// Convert an f32 to IEEE-754 binary16 with round-to-nearest-even.
export gpu F16.FromF32(x: f32): F16 {
    b := x.Bits()
    sign := (b >> 16) & 0x8000
    exp := Cast[i32]((b >> 23) & 0xFF) - 127
    mant := b & 0x007FFFFF
    if exp == 128 {
        if mant != 0 {
            // Preserve quiet NaN payload.
            nan_mant := (mant >> 13) | 0x0200
            return F16(bits: Trunc[u16](sign | 0x7C00 | nan_mant))
        }
        return F16(bits: Trunc[u16](sign | 0x7C00))
    }
    if exp > 15 {
        return F16(bits: Trunc[u16](sign | 0x7C00))
    }
    if exp < -14 {
        if exp < -25 {
            return F16(bits: Trunc[u16](sign))
        }
        // Subnormal binary16 with round-to-nearest-even.
        full := mant | 0x00800000
        shift := Cast[u32](-14 - exp) + 13
        half := u32(1) << (shift - 1)
        mask := (u32(1) << shift) - 1
        rem := full & mask
        var sub := full >> shift
        if rem > half || (rem == half && (sub & 1) != 0) {
            sub += 1
        }
        return F16(bits: Trunc[u16](sign | sub))
    }
    // Normal binary16 with round-to-nearest-even.
    h_exp := Cast[u32](exp + 15) << 10
    rem := mant & 0x1FFF
    var h_mant := mant >> 13
    if rem > 0x1000 || (rem == 0x1000 && (h_mant & 1) != 0) {
        h_mant += 1
    }
    return F16(bits: Trunc[u16](sign | (h_exp + h_mant)))
}

/// Convert an IEEE-754 binary16 value losslessly to f32.
export gpu F16.ToF32(self): f32 {
    h := u32(self.bits)
    sign := (h & 0x8000) << 16
    exp := (h >> 10) & 0x1F
    mant := h & 0x03FF
    if exp == 0 {
        if mant == 0 {
            return f32.FromBits(sign)
        }
        // Normalize subnormal binary16.
        var m := mant
        var e: u32 = 127 - 14
        for (m & 0x0400) == 0 {
            m <<= 1
            e -= 1
        }
        m &= 0x03FF
        return f32.FromBits(sign | (e << 23) | (m << 13))
    }
    if exp == 31 {
        if mant != 0 {
            return f32.FromBits(sign | 0x7FC00000 | (mant << 13))
        }
        return f32.FromBits(sign | 0x7F800000)
    }
    e := exp + (127 - 15)
    return f32.FromBits(sign | (e << 23) | (mant << 13))
}

export gpu F16.Add(self, o: F16): F16 {
    return F16.FromF32(self.ToF32() + o.ToF32())
}

export gpu F16.Sub(self, o: F16): F16 {
    return F16.FromF32(self.ToF32() - o.ToF32())
}

export gpu F16.Mul(self, o: F16): F16 {
    return F16.FromF32(self.ToF32() * o.ToF32())
}

export gpu F16.Div(self, o: F16): F16 {
    return F16.FromF32(self.ToF32() / o.ToF32())
}

export gpu F16.Neg(self): F16 {
    return F16(bits: self.bits ^ 0x8000)
}

export gpu F16.Abs(self): F16 {
    return F16(bits: self.bits & 0x7FFF)
}

export gpu F16.Min(self, o: F16): F16 {
    a := self.ToF32()
    b := o.ToF32()
    return if a < b { self } else { o }
}

export gpu F16.Max(self, o: F16): F16 {
    a := self.ToF32()
    b := o.ToF32()
    return if a > b { self } else { o }
}

export gpu F16.Clamp(self, lo: F16, hi: F16): F16 {
    return self.Max(lo).Min(hi)
}

export gpu F16.Fma(self, b: F16, c: F16): F16 {
    // Exact single-rounding IEEE-754 F16 FMA via Boldo-Melquiond round-to-odd:
    // self*b has <= 22 significand bits (exact in f32); Knuth TwoSum captures
    // the exact remainder of p + c so nudging an even f32 LSB toward err
    // eliminates double rounding before f32 -> F16 conversion.
    p := self.ToF32() * b.ToF32()
    cf := c.ToF32()
    s := p + cf
    if !IsFinite(s) || s == 0.0 {
        return F16.FromF32(s)
    }
    v := s - p
    err := (p - (s - v)) + (cf - v)
    if err == 0.0 {
        return F16.FromF32(s)
    }
    var sb := F32ToBits(s)
    if (sb & 1) == 0 {
        if (s > 0.0 && err > 0.0) || (s < 0.0 && err < 0.0) {
            sb += 1
        } else {
            sb -= 1
        }
    }
    return F16.FromF32(BitsToF32(sb))
}

export gpu F16.Eq(self, o: F16): bool {
    return self.ToF32() == o.ToF32()
}

export gpu F16.Ne(self, o: F16): bool {
    return self.ToF32() != o.ToF32()
}

export gpu F16.Lt(self, o: F16): bool {
    return self.ToF32() < o.ToF32()
}

export gpu F16.Le(self, o: F16): bool {
    return self.ToF32() <= o.ToF32()
}

export gpu F16.Gt(self, o: F16): bool {
    return self.ToF32() > o.ToF32()
}

export gpu F16.Ge(self, o: F16): bool {
    return self.ToF32() >= o.ToF32()
}
