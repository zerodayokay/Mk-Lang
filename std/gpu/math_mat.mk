// Why: 3D transforms, cameras, and ray-tracing instance matrices must have
// one row-major memory layout and math convention across CPU, SPIR-V, and HLSL.
//
// What: Mat2f, Mat3f, Mat3x4f, and Mat4f with portable CPU+GPU arithmetic,
// multiplication, transpose, determinant, inverse, and right-handed/left-handed
// zero-to-one projection and view builders.
//
// How: rows r0..r3 store the matrix in row-major order. On GPU, Mat4f maps to
// OpTypeMatrix(v4f32, 4) with ColMajor+MatrixStride 16 (zero hardware transpose,
// algebraic transpose in MulVec/VecMul/Mul) and HLSL float4x4 under -Zpr.

export struct Mat2f {
    export r0: Vec2f
    export r1: Vec2f
}

export struct Mat3f {
    export r0: Vec3f
    export r1: Vec3f
    export r2: Vec3f
}

/// 3x4 affine row-major matrix, matching hardware ray-tracing instance
/// transforms (ObjectToWorld3x4 / WorldToObject3x4).
export struct Mat3x4f {
    export r0: Vec4f
    export r1: Vec4f
    export r2: Vec4f
}

export struct Mat4f {
    export r0: Vec4f
    export r1: Vec4f
    export r2: Vec4f
    export r3: Vec4f
}

// --- Mat2f ---

export gpu Mat2f.Identity(): Mat2f {
    return Mat2f(r0: V2(1.0, 0.0), r1: V2(0.0, 1.0))
}

export gpu Mat2f.Transpose(self): Mat2f {
    return Mat2f(
        r0: V2(self.r0.x, self.r1.x),
        r1: V2(self.r0.y, self.r1.y),
    )
}

export gpu Mat2f.MulVec(self, v: Vec2f): Vec2f {
    return V2(self.r0.Dot(v), self.r1.Dot(v))
}

export gpu Mat2f.VecMul(v: Vec2f, m: Mat2f): Vec2f {
    return V2(v.x * m.r0.x + v.y * m.r1.x, v.x * m.r0.y + v.y * m.r1.y)
}

export gpu Mat2f.Mul(self, o: Mat2f): Mat2f {
    t := o.Transpose()
    return Mat2f(
        r0: V2(self.r0.Dot(t.r0), self.r0.Dot(t.r1)),
        r1: V2(self.r1.Dot(t.r0), self.r1.Dot(t.r1)),
    )
}

export gpu Mat2f.Determinant(self): f32 {
    return self.r0.x * self.r1.y - self.r0.y * self.r1.x
}

export gpu Mat2f.Inverse(self): Mat2f {
    det := self.Determinant()
    inv := 1.0 / det
    return Mat2f(
        r0: V2(self.r1.y * inv, -self.r0.y * inv),
        r1: V2(-self.r1.x * inv, self.r0.x * inv),
    )
}

export gpu Mat2f.Abs(self): Mat2f {
    return Mat2f(r0: self.r0.Abs(), r1: self.r1.Abs())
}

export gpu Mat2f.MulElem(self, o: Mat2f): Mat2f {
    return Mat2f(r0: self.r0.Mul(o.r0), r1: self.r1.Mul(o.r1))
}

// --- Mat3f ---

export gpu Mat3f.Identity(): Mat3f {
    return Mat3f(
        r0: V3(1.0, 0.0, 0.0),
        r1: V3(0.0, 1.0, 0.0),
        r2: V3(0.0, 0.0, 1.0),
    )
}

export gpu Mat3f.Transpose(self): Mat3f {
    return Mat3f(
        r0: V3(self.r0.x, self.r1.x, self.r2.x),
        r1: V3(self.r0.y, self.r1.y, self.r2.y),
        r2: V3(self.r0.z, self.r1.z, self.r2.z),
    )
}

export gpu Mat3f.MulVec(self, v: Vec3f): Vec3f {
    return V3(self.r0.Dot(v), self.r1.Dot(v), self.r2.Dot(v))
}

export gpu Mat3f.VecMul(v: Vec3f, m: Mat3f): Vec3f {
    return V3(
        v.x * m.r0.x + v.y * m.r1.x + v.z * m.r2.x,
        v.x * m.r0.y + v.y * m.r1.y + v.z * m.r2.y,
        v.x * m.r0.z + v.y * m.r1.z + v.z * m.r2.z,
    )
}

export gpu Mat3f.Mul(self, o: Mat3f): Mat3f {
    t := o.Transpose()
    return Mat3f(
        r0: V3(self.r0.Dot(t.r0), self.r0.Dot(t.r1), self.r0.Dot(t.r2)),
        r1: V3(self.r1.Dot(t.r0), self.r1.Dot(t.r1), self.r1.Dot(t.r2)),
        r2: V3(self.r2.Dot(t.r0), self.r2.Dot(t.r1), self.r2.Dot(t.r2)),
    )
}

export gpu Mat3f.Determinant(self): f32 {
    return self.r0.Dot(self.r1.Cross(self.r2))
}

export gpu Mat3f.Inverse(self): Mat3f {
    c0 := self.r1.Cross(self.r2)
    c1 := self.r2.Cross(self.r0)
    c2 := self.r0.Cross(self.r1)
    inv := 1.0 / self.r0.Dot(c0)
    return Mat3f(
        r0: V3(c0.x * inv, c1.x * inv, c2.x * inv),
        r1: V3(c0.y * inv, c1.y * inv, c2.y * inv),
        r2: V3(c0.z * inv, c1.z * inv, c2.z * inv),
    )
}

export gpu Mat3f.Abs(self): Mat3f {
    return Mat3f(r0: self.r0.Abs(), r1: self.r1.Abs(), r2: self.r2.Abs())
}

export gpu Mat3f.MulElem(self, o: Mat3f): Mat3f {
    return Mat3f(r0: self.r0.Mul(o.r0), r1: self.r1.Mul(o.r1), r2: self.r2.Mul(o.r2))
}

// --- Mat3x4f ---

export gpu Mat3x4f.Identity(): Mat3x4f {
    return Mat3x4f(
        r0: V4(1.0, 0.0, 0.0, 0.0),
        r1: V4(0.0, 1.0, 0.0, 0.0),
        r2: V4(0.0, 0.0, 1.0, 0.0),
    )
}

export gpu Mat3x4f.Upper3(self): Mat3f {
    return Mat3f(r0: self.r0.Xyz(), r1: self.r1.Xyz(), r2: self.r2.Xyz())
}

export gpu Mat3x4f.Translation(self): Vec3f {
    return V3(self.r0.w, self.r1.w, self.r2.w)
}

export gpu Mat3x4f.MulPoint(self, p: Vec3f): Vec3f {
    v := V4(p.x, p.y, p.z, 1.0)
    return V3(self.r0.Dot(v), self.r1.Dot(v), self.r2.Dot(v))
}

export gpu Mat3x4f.MulDir(self, d: Vec3f): Vec3f {
    return V3(self.r0.Xyz().Dot(d), self.r1.Xyz().Dot(d), self.r2.Xyz().Dot(d))
}

export gpu Mat3x4f.MulVec4(self, v: Vec4f): Vec3f {
    return V3(self.r0.Dot(v), self.r1.Dot(v), self.r2.Dot(v))
}

export gpu Mat3x4f.Abs(self): Mat3x4f {
    return Mat3x4f(r0: self.r0.Abs(), r1: self.r1.Abs(), r2: self.r2.Abs())
}

export gpu Mat3x4f.MulElem(self, o: Mat3x4f): Mat3x4f {
    return Mat3x4f(r0: self.r0.Mul(o.r0), r1: self.r1.Mul(o.r1), r2: self.r2.Mul(o.r2))
}

// --- Mat4f ---

export gpu Mat4f.Identity(): Mat4f {
    return Mat4f(
        r0: V4(1.0, 0.0, 0.0, 0.0),
        r1: V4(0.0, 1.0, 0.0, 0.0),
        r2: V4(0.0, 0.0, 1.0, 0.0),
        r3: V4(0.0, 0.0, 0.0, 1.0),
    )
}

export gpu Mat4f.Transpose(self): Mat4f {
    return Mat4f(
        r0: V4(self.r0.x, self.r1.x, self.r2.x, self.r3.x),
        r1: V4(self.r0.y, self.r1.y, self.r2.y, self.r3.y),
        r2: V4(self.r0.z, self.r1.z, self.r2.z, self.r3.z),
        r3: V4(self.r0.w, self.r1.w, self.r2.w, self.r3.w),
    )
}

export gpu Mat4f.MulVec(self, v: Vec4f): Vec4f {
    return V4(self.r0.Dot(v), self.r1.Dot(v), self.r2.Dot(v), self.r3.Dot(v))
}

export gpu Mat4f.VecMul(v: Vec4f, m: Mat4f): Vec4f {
    return V4(
        v.x * m.r0.x + v.y * m.r1.x + v.z * m.r2.x + v.w * m.r3.x,
        v.x * m.r0.y + v.y * m.r1.y + v.z * m.r2.y + v.w * m.r3.y,
        v.x * m.r0.z + v.y * m.r1.z + v.z * m.r2.z + v.w * m.r3.z,
        v.x * m.r0.w + v.y * m.r1.w + v.z * m.r2.w + v.w * m.r3.w,
    )
}

export gpu Mat4f.Mul(self, o: Mat4f): Mat4f {
    t := o.Transpose()
    return Mat4f(
        r0: V4(self.r0.Dot(t.r0), self.r0.Dot(t.r1), self.r0.Dot(t.r2), self.r0.Dot(t.r3)),
        r1: V4(self.r1.Dot(t.r0), self.r1.Dot(t.r1), self.r1.Dot(t.r2), self.r1.Dot(t.r3)),
        r2: V4(self.r2.Dot(t.r0), self.r2.Dot(t.r1), self.r2.Dot(t.r2), self.r2.Dot(t.r3)),
        r3: V4(self.r3.Dot(t.r0), self.r3.Dot(t.r1), self.r3.Dot(t.r2), self.r3.Dot(t.r3)),
    )
}

export gpu Mat4f.Upper3(self): Mat3f {
    return Mat3f(r0: self.r0.Xyz(), r1: self.r1.Xyz(), r2: self.r2.Xyz())
}

export gpu Mat4f.Abs(self): Mat4f {
    return Mat4f(r0: self.r0.Abs(), r1: self.r1.Abs(), r2: self.r2.Abs(), r3: self.r3.Abs())
}

export gpu Mat4f.MulElem(self, o: Mat4f): Mat4f {
    return Mat4f(
        r0: self.r0.Mul(o.r0),
        r1: self.r1.Mul(o.r1),
        r2: self.r2.Mul(o.r2),
        r3: self.r3.Mul(o.r3),
    )
}

export gpu Mat4f.Translate(t: Vec3f): Mat4f {
    return Mat4f(
        r0: V4(1.0, 0.0, 0.0, t.x),
        r1: V4(0.0, 1.0, 0.0, t.y),
        r2: V4(0.0, 0.0, 1.0, t.z),
        r3: V4(0.0, 0.0, 0.0, 1.0),
    )
}

export gpu Mat4f.Scale(s: Vec3f): Mat4f {
    return Mat4f(
        r0: V4(s.x, 0.0, 0.0, 0.0),
        r1: V4(0.0, s.y, 0.0, 0.0),
        r2: V4(0.0, 0.0, s.z, 0.0),
        r3: V4(0.0, 0.0, 0.0, 1.0),
    )
}

export gpu Mat4f.RotateX(rad: f32): Mat4f {
    c := Cos(rad)
    s := Sin(rad)
    return Mat4f(
        r0: V4(1.0, 0.0, 0.0, 0.0),
        r1: V4(0.0, c, -s, 0.0),
        r2: V4(0.0, s, c, 0.0),
        r3: V4(0.0, 0.0, 0.0, 1.0),
    )
}

export gpu Mat4f.RotateY(rad: f32): Mat4f {
    c := Cos(rad)
    s := Sin(rad)
    return Mat4f(
        r0: V4(c, 0.0, s, 0.0),
        r1: V4(0.0, 1.0, 0.0, 0.0),
        r2: V4(-s, 0.0, c, 0.0),
        r3: V4(0.0, 0.0, 0.0, 1.0),
    )
}

export gpu Mat4f.RotateZ(rad: f32): Mat4f {
    c := Cos(rad)
    s := Sin(rad)
    return Mat4f(
        r0: V4(c, -s, 0.0, 0.0),
        r1: V4(s, c, 0.0, 0.0),
        r2: V4(0.0, 0.0, 1.0, 0.0),
        r3: V4(0.0, 0.0, 0.0, 1.0),
    )
}

/// Right-handed perspective projection mapping [near, far] to clip depth [0, 1].
export gpu Mat4f.PerspectiveRhZo(fov_y: f32, aspect: f32, near: f32, far: f32): Mat4f {
    f := 1.0 / Tan(fov_y * 0.5)
    inv := 1.0 / (near - far)
    return Mat4f(
        r0: V4(f / aspect, 0.0, 0.0, 0.0),
        r1: V4(0.0, f, 0.0, 0.0),
        r2: V4(0.0, 0.0, far * inv, near * far * inv),
        r3: V4(0.0, 0.0, -1.0, 0.0),
    )
}

/// Left-handed perspective projection mapping [near, far] to clip depth [0, 1].
export gpu Mat4f.PerspectiveLhZo(fov_y: f32, aspect: f32, near: f32, far: f32): Mat4f {
    f := 1.0 / Tan(fov_y * 0.5)
    inv := 1.0 / (far - near)
    return Mat4f(
        r0: V4(f / aspect, 0.0, 0.0, 0.0),
        r1: V4(0.0, f, 0.0, 0.0),
        r2: V4(0.0, 0.0, far * inv, -near * far * inv),
        r3: V4(0.0, 0.0, 1.0, 0.0),
    )
}

/// Right-handed orthographic projection mapping [near, far] to clip depth [0, 1].
export gpu Mat4f.OrthoRhZo(
    left: f32,
    right: f32,
    bottom: f32,
    top: f32,
    near: f32,
    far: f32,
): Mat4f {
    rl := 1.0 / (right - left)
    tb := 1.0 / (top - bottom)
    nf := 1.0 / (near - far)
    return Mat4f(
        r0: V4(2.0 * rl, 0.0, 0.0, -(right + left) * rl),
        r1: V4(0.0, 2.0 * tb, 0.0, -(top + bottom) * tb),
        r2: V4(0.0, 0.0, nf, near * nf),
        r3: V4(0.0, 0.0, 0.0, 1.0),
    )
}

/// Right-handed look-at view matrix.
export gpu Mat4f.LookAtRh(eye: Vec3f, target: Vec3f, up: Vec3f): Mat4f {
    f := target.Sub(eye).Normalize()
    s := f.Cross(up).Normalize()
    u := s.Cross(f)
    return Mat4f(
        r0: V4(s.x, s.y, s.z, -s.Dot(eye)),
        r1: V4(u.x, u.y, u.z, -u.Dot(eye)),
        r2: V4(-f.x, -f.y, -f.z, f.Dot(eye)),
        r3: V4(0.0, 0.0, 0.0, 1.0),
    )
}

export gpu Mat4f.Determinant(self): f32 {
    a := self.r0
    b := self.r1
    c := self.r2
    d := self.r3
    s0 := a.x * b.y - b.x * a.y
    s1 := a.x * b.z - b.x * a.z
    s2 := a.x * b.w - b.x * a.w
    s3 := a.y * b.z - b.y * a.z
    s4 := a.y * b.w - b.y * a.w
    s5 := a.z * b.w - b.z * a.w
    c5 := c.z * d.w - d.z * c.w
    c4 := c.y * d.w - d.y * c.w
    c3 := c.y * d.z - d.y * c.z
    c2 := c.x * d.w - d.x * c.w
    c1 := c.x * d.z - d.x * c.z
    c0 := c.x * d.y - d.x * c.y
    return s0 * c5 - s1 * c4 + s2 * c3 + s3 * c2 - s4 * c1 + s5 * c0
}

export gpu Mat4f.Inverse(self): Mat4f {
    a := self.r0
    b := self.r1
    c := self.r2
    d := self.r3
    s0 := a.x * b.y - b.x * a.y
    s1 := a.x * b.z - b.x * a.z
    s2 := a.x * b.w - b.x * a.w
    s3 := a.y * b.z - b.y * a.z
    s4 := a.y * b.w - b.y * a.w
    s5 := a.z * b.w - b.z * a.w
    c5 := c.z * d.w - d.z * c.w
    c4 := c.y * d.w - d.y * c.w
    c3 := c.y * d.z - d.y * c.z
    c2 := c.x * d.w - d.x * c.w
    c1 := c.x * d.z - d.x * c.z
    c0 := c.x * d.y - d.x * c.y
    inv := 1.0 / (s0 * c5 - s1 * c4 + s2 * c3 + s3 * c2 - s4 * c1 + s5 * c0)
    return Mat4f(
        r0: V4(
            (b.y * c5 - b.z * c4 + b.w * c3) * inv,
            (-a.y * c5 + a.z * c4 - a.w * c3) * inv,
            (d.y * s5 - d.z * s4 + d.w * s3) * inv,
            (-c.y * s5 + c.z * s4 - c.w * s3) * inv,
        ),
        r1: V4(
            (-b.x * c5 + b.z * c2 - b.w * c1) * inv,
            (a.x * c5 - a.z * c2 + a.w * c1) * inv,
            (-d.x * s5 + d.z * s2 - d.w * s1) * inv,
            (c.x * s5 - c.z * s2 + c.w * s1) * inv,
        ),
        r2: V4(
            (b.x * c4 - b.y * c2 + b.w * c0) * inv,
            (-a.x * c4 + a.y * c2 - a.w * c0) * inv,
            (d.x * s4 - d.y * s2 + d.w * s0) * inv,
            (-c.x * s4 + c.y * s2 - c.w * s0) * inv,
        ),
        r3: V4(
            (-b.x * c3 + b.y * c1 - b.z * c0) * inv,
            (a.x * c3 - a.y * c1 + a.z * c0) * inv,
            (-d.x * s3 + d.y * s1 - d.z * s0) * inv,
            (c.x * s3 - c.y * s1 + c.z * s0) * inv,
        ),
    )
}
