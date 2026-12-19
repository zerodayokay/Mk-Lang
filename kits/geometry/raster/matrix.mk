// Why: camera and model transforms must match the values seen by shaders.
// What: single precision vectors and row-major matrices for column vectors.
// How: keep the layout explicit and transform directions with w = 0.

import std.math

/// Three f32 components for a point or a direction.
export struct Vec3 {
    export x: f32
    export y: f32
    export z: f32
}

/// Four f32 components for a homogeneous coordinate or a uniform.
export struct Vec4 {
    export x: f32
    export y: f32
    export z: f32
    export w: f32
}

/// A 4x4 row-major matrix of f32 values.
export struct Mat4 {
    export m: [16]f32
}

/// Constructs a Vec3. O(1), no allocation.
export nosuspend noalloc V3(x: f32, y: f32, z: f32): Vec3 {
    return Vec3(x, y, z)
}

/// Constructs a Vec4. O(1), no allocation.
export nosuspend noalloc V4(x: f32, y: f32, z: f32, w: f32): Vec4 {
    return Vec4(x, y, z, w)
}

/// Adds two Vec3 values. O(1), no allocation.
export nosuspend noalloc Vec3.Add(self, b: Vec3): Vec3 {
    return Vec3(x: self.x + b.x, y: self.y + b.y, z: self.z + b.z)
}

/// Subtracts b. O(1), no allocation.
export nosuspend noalloc Vec3.Sub(self, b: Vec3): Vec3 {
    return Vec3(x: self.x - b.x, y: self.y - b.y, z: self.z - b.z)
}

/// Scales each component by s. O(1), no allocation.
export nosuspend noalloc Vec3.Scale(self, s: f32): Vec3 {
    return Vec3(x: self.x * s, y: self.y * s, z: self.z * s)
}

/// Dot product with b. O(1), no allocation.
export nosuspend noalloc Vec3.Dot(self, b: Vec3): f32 {
    return self.x * b.x + self.y * b.y + self.z * b.z
}

/// Cross product of two Vec3 values. O(1), no allocation.
export nosuspend noalloc Vec3.Cross(self, b: Vec3): Vec3 {
    return Vec3(
        x: self.y * b.z - self.z * b.y,
        y: self.z * b.x - self.x * b.z,
        z: self.x * b.y - self.y * b.x,
    )
}

/// Whether x, y and z are finite. O(1), no allocation.
export nosuspend noalloc Vec3.IsFinite(self): bool {
    return math.IsFiniteF32(self.x) && math.IsFiniteF32(self.y) && math.IsFiniteF32(self.z)
}

/// A finite vector scaled to length one. Zero stays zero. O(1), no allocation.
export nosuspend noalloc Vec3.Unit(self): Vec3 {
    sq := self.Dot(self)
    if sq >= f32.FromBits(0x00800000) && math.IsFiniteF32(sq) {
        return self.Scale(1.0 / math.SqrtF32(sq))
    }
    // Even the square of the smallest or largest finite f32 fits in f64.
    x := f64(self.x)
    y := f64(self.y)
    z := f64(self.z)
    n := math.Sqrt(x * x + y * y + z * z)
    if n == 0.0 {
        return self
    }
    return V3(Cast[f32](x / n), Cast[f32](y / n), Cast[f32](z / n))
}

/// The 4x4 identity matrix. O(1), no allocation.
export nosuspend noalloc Identity(): Mat4 {
    return Mat4(m: [
        1.0, 0.0, 0.0, 0.0,
        0.0, 1.0, 0.0, 0.0,
        0.0, 0.0, 1.0, 0.0,
        0.0, 0.0, 0.0, 1.0,
    ])
}

/// Composes self * b. The right matrix acts first. O(1), no allocation.
export nosuspend noalloc Mat4.Mul(&self, b: Mat4): Mat4 {
    var out: [16]f32 = [0.0; 16]
    for r in 0..4 {
        for c in 0..4 {
            var acc: f32 = 0.0
            for k in 0..4 {
                acc += self.m[r * 4 + k] * b.m[k * 4 + c]
            }
            out[r * 4 + c] = acc
        }
    }
    return Mat4(m: out)
}

/// Translation matrix by (tx, ty, tz) for column-vector multiplication mul(M, v). O(1), no allocation.
export nosuspend noalloc Translate(tx: f32, ty: f32, tz: f32): Mat4 {
    return Mat4(m: [
        1.0, 0.0, 0.0, tx,
        0.0, 1.0, 0.0, ty,
        0.0, 0.0, 1.0, tz,
        0.0, 0.0, 0.0, 1.0,
    ])
}

/// Scale matrix by (sx, sy, sz). O(1), no allocation.
export nosuspend noalloc Scale(sx: f32, sy: f32, sz: f32): Mat4 {
    return Mat4(m: [
        sx, 0.0, 0.0, 0.0,
        0.0, sy, 0.0, 0.0,
        0.0, 0.0, sz, 0.0,
        0.0, 0.0, 0.0, 1.0,
    ])
}

/// Rotation matrix around +Y by angle_deg degrees. O(1), no allocation.
export nosuspend noalloc RotateY(angle_deg: f32): Mat4 {
    rad := angle_deg * (3.14159265 / 180.0)
    c := math.CosF32(rad)
    s := math.SinF32(rad)
    return Mat4(m: [
        c, 0.0, s, 0.0,
        0.0, 1.0, 0.0, 0.0,
        -s, 0.0, c, 0.0,
        0.0, 0.0, 0.0, 1.0,
    ])
}

/// Rotation matrix around +X by angle_deg degrees. O(1), no allocation.
export nosuspend noalloc RotateX(angle_deg: f32): Mat4 {
    rad := angle_deg * (3.14159265 / 180.0)
    c := math.CosF32(rad)
    s := math.SinF32(rad)
    return Mat4(m: [
        1.0, 0.0, 0.0, 0.0,
        0.0, c, -s, 0.0,
        0.0, s, c, 0.0,
        0.0, 0.0, 0.0, 1.0,
    ])
}

/// Rotation about +Z by angle_deg degrees. O(1), no allocation.
export nosuspend noalloc RotateZ(angle_deg: f32): Mat4 {
    rad := angle_deg * (3.14159265 / 180.0)
    c := math.CosF32(rad)
    s := math.SinF32(rad)
    return Mat4(m: [
        c, -s, 0.0, 0.0,
        s, c, 0.0, 0.0,
        0.0, 0.0, 1.0, 0.0,
        0.0, 0.0, 0.0, 1.0,
    ])
}

/// Multiplies a homogeneous column by this matrix. O(1), no allocation.
export nosuspend noalloc Mat4.Apply(&self, v: Vec4): Vec4 {
    return V4(
        self.m[0] * v.x + self.m[1] * v.y + self.m[2] * v.z + self.m[3] * v.w,
        self.m[4] * v.x + self.m[5] * v.y + self.m[6] * v.z + self.m[7] * v.w,
        self.m[8] * v.x + self.m[9] * v.y + self.m[10] * v.z + self.m[11] * v.w,
        self.m[12] * v.x + self.m[13] * v.y + self.m[14] * v.z + self.m[15] * v.w,
    )
}

/// Applies an affine transform to a direction, ignoring translation.
/// O(1), no allocation.
export nosuspend noalloc Mat4.Direction(&self, v: Vec3): Vec3 {
    d := self.Apply(V4(v.x, v.y, v.z, 0.0))
    return V3(d.x, d.y, d.z)
}

/// Applies the transform to a point and divides by w. Returns none at
/// infinity or for non-finite results. Does not clip. O(1), no allocation.
export nosuspend noalloc Mat4.Point(&self, v: Vec3): ?Vec3 {
    p := self.Apply(V4(v.x, v.y, v.z, 1.0))
    if p.w == 0.0 || !math.IsFiniteF32(p.w) {
        return none
    }
    q := V3(p.x / p.w, p.y / p.w, p.z / p.w)
    return if q.IsFinite() { some(q) } else { none }
}

/// Rounds a finite coordinate to f32, or returns none if the result would
/// be non-finite. Subnormals can round to zero. O(1), no allocation.
export noalloc nosuspend Narrow(x: f64): ?f32 {
    // Halfway from the largest f32 to 2^128. At the tie, even rounds up.
    if !(math.Abs(x) < f64.FromBits(0x47EFFFFFF0000000)) {
        return none
    }
    return some(Cast[f32](x))
}

test "Geometry narrowing keeps the last finite rounding interval" {
    top := f64.FromBits(0x47EFFFFFF0000000)
    last := f64.FromBits(top.Bits() - 1)
    Assert(Narrow(last).Must().Bits() == 0x7F7FFFFF)
    Assert(Narrow(-last).Must().Bits() == 0xFF7FFFFF)
    Assert(Narrow(top).IsNone() && Narrow(-top).IsNone())
    Assert(Narrow(math.Inf).IsNone() && Narrow(math.Nan).IsNone())
    Assert(Narrow(-0.0).Must().Bits() == 0x80000000)
    Assert(Narrow(f64.FromBits(1)).Must().Bits() == 0)
}
