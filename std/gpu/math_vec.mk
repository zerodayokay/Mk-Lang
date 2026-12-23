// Why: shaders and host code share the exact same small vector types for
// positions, normals, colors, texture coordinates, and invocation IDs.
//
// What: Vec2f/Vec3f/Vec4f, Vec2i/Vec3i/Vec4i, Vec2u/Vec3u/Vec4u,
// Vec2b/Vec3b/Vec4b, Vec2h/Vec3h/Vec4h, constructors, swizzles, operators,
// and portable CPU+GPU vector math methods.
//
// How: each vector type is a plain struct whose fields match its natural
// component order (x, y, z, w). Operator expressions (`+`, `-`, `*`, `/`,
// scalar broadcast, comparisons) resolve to these methods on CPU and lower
// directly to native SPIR-V/HLSL vector instructions on GPU.

export struct Vec2f {
    export x: f32
    export y: f32
}

export struct Vec3f {
    export x: f32
    export y: f32
    export z: f32
}

export struct Vec4f {
    export x: f32
    export y: f32
    export z: f32
    export w: f32
}

export struct Vec2i {
    export x: i32
    export y: i32
}

export struct Vec3i {
    export x: i32
    export y: i32
    export z: i32
}

export struct Vec4i {
    export x: i32
    export y: i32
    export z: i32
    export w: i32
}

export struct Vec2u {
    export x: u32
    export y: u32
}

export struct Vec3u {
    export x: u32
    export y: u32
    export z: u32
}

export struct Vec4u {
    export x: u32
    export y: u32
    export z: u32
    export w: u32
}

export struct Vec2b {
    export x: bool
    export y: bool
}

export struct Vec3b {
    export x: bool
    export y: bool
    export z: bool
}

export struct Vec4b {
    export x: bool
    export y: bool
    export z: bool
    export w: bool
}

export struct Vec2h {
    export x: F16
    export y: F16
}

export struct Vec3h {
    export x: F16
    export y: F16
    export z: F16
}

export struct Vec4h {
    export x: F16
    export y: F16
    export z: F16
    export w: F16
}

// --- Constructors ---

export gpu V2(x: f32, y: f32): Vec2f {
    return Vec2f(x, y)
}

export gpu V3(x: f32, y: f32, z: f32): Vec3f {
    return Vec3f(x, y, z)
}

export gpu V4(x: f32, y: f32, z: f32, w: f32): Vec4f {
    return Vec4f(x, y, z, w)
}

export gpu V2i(x: i32, y: i32): Vec2i {
    return Vec2i(x, y)
}

export gpu V3i(x: i32, y: i32, z: i32): Vec3i {
    return Vec3i(x, y, z)
}

export gpu V4i(x: i32, y: i32, z: i32, w: i32): Vec4i {
    return Vec4i(x, y, z, w)
}

export gpu V2u(x: u32, y: u32): Vec2u {
    return Vec2u(x, y)
}

export gpu V3u(x: u32, y: u32, z: u32): Vec3u {
    return Vec3u(x, y, z)
}

export gpu V4u(x: u32, y: u32, z: u32, w: u32): Vec4u {
    return Vec4u(x, y, z, w)
}

export gpu V2h(x: F16, y: F16): Vec2h {
    return Vec2h(x, y)
}

export gpu V3h(x: F16, y: F16, z: F16): Vec3h {
    return Vec3h(x, y, z)
}

export gpu V4h(x: F16, y: F16, z: F16, w: F16): Vec4h {
    return Vec4h(x, y, z, w)
}

export gpu Vec2f.Splat(v: f32): Vec2f {
    return Vec2f(x: v, y: v)
}

export gpu Vec3f.Splat(v: f32): Vec3f {
    return Vec3f(x: v, y: v, z: v)
}

export gpu Vec4f.Splat(v: f32): Vec4f {
    return Vec4f(x: v, y: v, z: v, w: v)
}

export gpu Vec2i.Splat(v: i32): Vec2i {
    return Vec2i(x: v, y: v)
}

export gpu Vec3i.Splat(v: i32): Vec3i {
    return Vec3i(x: v, y: v, z: v)
}

export gpu Vec4i.Splat(v: i32): Vec4i {
    return Vec4i(x: v, y: v, z: v, w: v)
}

export gpu Vec2u.Splat(v: u32): Vec2u {
    return Vec2u(x: v, y: v)
}

export gpu Vec3u.Splat(v: u32): Vec3u {
    return Vec3u(x: v, y: v, z: v)
}

export gpu Vec4u.Splat(v: u32): Vec4u {
    return Vec4u(x: v, y: v, z: v, w: v)
}

export gpu Vec2h.Splat(v: F16): Vec2h {
    return Vec2h(x: v, y: v)
}

export gpu Vec3h.Splat(v: F16): Vec3h {
    return Vec3h(x: v, y: v, z: v)
}

export gpu Vec4h.Splat(v: F16): Vec4h {
    return Vec4h(x: v, y: v, z: v, w: v)
}

export gpu Vec3f.FromV2(xy: Vec2f, z: f32): Vec3f {
    return Vec3f(x: xy.x, y: xy.y, z)
}

export gpu Vec4f.FromV3(xyz: Vec3f, w: f32): Vec4f {
    return Vec4f(x: xyz.x, y: xyz.y, z: xyz.z, w)
}

export gpu Vec4f.FromV2(xy: Vec2f, zw: Vec2f): Vec4f {
    return Vec4f(x: xy.x, y: xy.y, z: zw.x, w: zw.y)
}

// --- Vec2f methods ---

export gpu Vec2f.Add(self, o: Vec2f): Vec2f {
    return Vec2f(x: self.x + o.x, y: self.y + o.y)
}

export gpu Vec2f.Sub(self, o: Vec2f): Vec2f {
    return Vec2f(x: self.x - o.x, y: self.y - o.y)
}

export gpu Vec2f.Mul(self, o: Vec2f): Vec2f {
    return Vec2f(x: self.x * o.x, y: self.y * o.y)
}

export gpu Vec2f.Div(self, o: Vec2f): Vec2f {
    return Vec2f(x: self.x / o.x, y: self.y / o.y)
}

export gpu Vec2f.Neg(self): Vec2f {
    return Vec2f(x: -self.x, y: -self.y)
}

export gpu Vec2f.AddScalar(self, s: f32): Vec2f {
    return Vec2f(x: self.x + s, y: self.y + s)
}

export gpu Vec2f.SubScalar(self, s: f32): Vec2f {
    return Vec2f(x: self.x - s, y: self.y - s)
}

export gpu Vec2f.MulScalar(self, s: f32): Vec2f {
    return Vec2f(x: self.x * s, y: self.y * s)
}

export gpu Vec2f.DivScalar(self, s: f32): Vec2f {
    return Vec2f(x: self.x / s, y: self.y / s)
}

export gpu ScalarAddVec2f(s: f32, v: Vec2f): Vec2f {
    return Vec2f(x: s + v.x, y: s + v.y)
}

export gpu ScalarSubVec2f(s: f32, v: Vec2f): Vec2f {
    return Vec2f(x: s - v.x, y: s - v.y)
}

export gpu ScalarMulVec2f(s: f32, v: Vec2f): Vec2f {
    return Vec2f(x: s * v.x, y: s * v.y)
}

export gpu ScalarDivVec2f(s: f32, v: Vec2f): Vec2f {
    return Vec2f(x: s / v.x, y: s / v.y)
}

export gpu Vec2f.Eq(self, o: Vec2f): bool {
    return self.x == o.x && self.y == o.y
}

export gpu Vec2f.Ne(self, o: Vec2f): bool {
    return self.x != o.x || self.y != o.y
}

export gpu Vec2f.Dot(self, o: Vec2f): f32 {
    return self.x * o.x + self.y * o.y
}

export gpu Vec2f.LengthSq(self): f32 {
    return self.Dot(self)
}

export gpu Vec2f.Length(self): f32 {
    return Sqrt(self.LengthSq())
}

export gpu Vec2f.Normalize(self): Vec2f {
    return self.MulScalar(InvSqrt(self.LengthSq()))
}

export gpu Vec2f.NormalizeOr(self, fallback: Vec2f): Vec2f {
    sq := self.LengthSq()
    if sq > 0.0 {
        return self.MulScalar(InvSqrt(sq))
    }
    return fallback
}

export gpu Vec2f.Min(self, o: Vec2f): Vec2f {
    return Vec2f(x: Min(self.x, o.x), y: Min(self.y, o.y))
}

export gpu Vec2f.Max(self, o: Vec2f): Vec2f {
    return Vec2f(x: Max(self.x, o.x), y: Max(self.y, o.y))
}

export gpu Vec2f.Abs(self): Vec2f {
    return Vec2f(x: Abs(self.x), y: Abs(self.y))
}

export gpu Vec2f.Clamp(self, lo: Vec2f, hi: Vec2f): Vec2f {
    return self.Max(lo).Min(hi)
}

export gpu Vec2f.Lerp(self, o: Vec2f, t: f32): Vec2f {
    return Vec2f(x: Lerp(self.x, o.x, t), y: Lerp(self.y, o.y, t))
}

export gpu Vec2f.Floor(self): Vec2f {
    return Vec2f(x: Floor(self.x), y: Floor(self.y))
}

export gpu Vec2f.Ceil(self): Vec2f {
    return Vec2f(x: Ceil(self.x), y: Ceil(self.y))
}

export gpu Vec2f.Fract(self): Vec2f {
    return Vec2f(x: Fract(self.x), y: Fract(self.y))
}

export gpu Vec2f.Saturate(self): Vec2f {
    return Vec2f(x: Saturate(self.x), y: Saturate(self.y))
}

export gpu Vec2f.ToF16(self): Vec2h {
    return Vec2h(x: F16.FromF32(self.x), y: F16.FromF32(self.y))
}

export gpu Vec2f.ToI32(self): Vec2i {
    return Vec2i(x: TruncF32ToI32(self.x), y: TruncF32ToI32(self.y))
}

export gpu Vec2f.ToU32(self): Vec2u {
    return Vec2u(x: TruncF32ToU32(self.x), y: TruncF32ToU32(self.y))
}

export gpu Vec2f.Get(self, i: u32): f32 {
    if i == 0 {
        return self.x
    }
    return self.y
}

export gpu Vec2f.Set(mut self, i: u32, v: f32) {
    if i == 0 {
        self.x = v
    } else {
        self.y = v
    }
}

export gpu Vec2f.Lt(self, o: Vec2f): Vec2b {
    return Vec2b(x: self.x < o.x, y: self.y < o.y)
}

export gpu Vec2f.Le(self, o: Vec2f): Vec2b {
    return Vec2b(x: self.x <= o.x, y: self.y <= o.y)
}

export gpu Vec2f.Gt(self, o: Vec2f): Vec2b {
    return Vec2b(x: self.x > o.x, y: self.y > o.y)
}

export gpu Vec2f.Ge(self, o: Vec2f): Vec2b {
    return Vec2b(x: self.x >= o.x, y: self.y >= o.y)
}

// --- Vec3f methods ---

export gpu Vec3f.Xy(self): Vec2f {
    return Vec2f(x: self.x, y: self.y)
}

export gpu Vec3f.Xz(self): Vec2f {
    return Vec2f(x: self.x, y: self.z)
}

export gpu Vec3f.Yz(self): Vec2f {
    return Vec2f(x: self.y, y: self.z)
}

export gpu Vec3f.Add(self, o: Vec3f): Vec3f {
    return Vec3f(x: self.x + o.x, y: self.y + o.y, z: self.z + o.z)
}

export gpu Vec3f.Sub(self, o: Vec3f): Vec3f {
    return Vec3f(x: self.x - o.x, y: self.y - o.y, z: self.z - o.z)
}

export gpu Vec3f.Mul(self, o: Vec3f): Vec3f {
    return Vec3f(x: self.x * o.x, y: self.y * o.y, z: self.z * o.z)
}

export gpu Vec3f.Div(self, o: Vec3f): Vec3f {
    return Vec3f(x: self.x / o.x, y: self.y / o.y, z: self.z / o.z)
}

export gpu Vec3f.Neg(self): Vec3f {
    return Vec3f(x: -self.x, y: -self.y, z: -self.z)
}

export gpu Vec3f.AddScalar(self, s: f32): Vec3f {
    return Vec3f(x: self.x + s, y: self.y + s, z: self.z + s)
}

export gpu Vec3f.SubScalar(self, s: f32): Vec3f {
    return Vec3f(x: self.x - s, y: self.y - s, z: self.z - s)
}

export gpu Vec3f.MulScalar(self, s: f32): Vec3f {
    return Vec3f(x: self.x * s, y: self.y * s, z: self.z * s)
}

export gpu Vec3f.DivScalar(self, s: f32): Vec3f {
    return Vec3f(x: self.x / s, y: self.y / s, z: self.z / s)
}

export gpu ScalarAddVec3f(s: f32, v: Vec3f): Vec3f {
    return Vec3f(x: s + v.x, y: s + v.y, z: s + v.z)
}

export gpu ScalarSubVec3f(s: f32, v: Vec3f): Vec3f {
    return Vec3f(x: s - v.x, y: s - v.y, z: s - v.z)
}

export gpu ScalarMulVec3f(s: f32, v: Vec3f): Vec3f {
    return Vec3f(x: s * v.x, y: s * v.y, z: s * v.z)
}

export gpu ScalarDivVec3f(s: f32, v: Vec3f): Vec3f {
    return Vec3f(x: s / v.x, y: s / v.y, z: s / v.z)
}

export gpu Vec3f.Eq(self, o: Vec3f): bool {
    return self.x == o.x && self.y == o.y && self.z == o.z
}

export gpu Vec3f.Ne(self, o: Vec3f): bool {
    return self.x != o.x || self.y != o.y || self.z != o.z
}

export gpu Vec3f.Dot(self, o: Vec3f): f32 {
    return self.x * o.x + self.y * o.y + self.z * o.z
}

export gpu Vec3f.Cross(self, o: Vec3f): Vec3f {
    return Vec3f(
        x: self.y * o.z - self.z * o.y,
        y: self.z * o.x - self.x * o.z,
        z: self.x * o.y - self.y * o.x,
    )
}

export gpu Vec3f.LengthSq(self): f32 {
    return self.Dot(self)
}

export gpu Vec3f.Length(self): f32 {
    return Sqrt(self.LengthSq())
}

export gpu Vec3f.Normalize(self): Vec3f {
    return self.MulScalar(InvSqrt(self.LengthSq()))
}

export gpu Vec3f.NormalizeOr(self, fallback: Vec3f): Vec3f {
    sq := self.LengthSq()
    if sq > 0.0 {
        return self.MulScalar(InvSqrt(sq))
    }
    return fallback
}

export gpu Vec3f.Reflect(self, n: Vec3f): Vec3f {
    return self.Sub(n.MulScalar(2.0 * self.Dot(n)))
}

export gpu Vec3f.Refract(self, n: Vec3f, eta: f32): Vec3f {
    nd := n.Dot(self)
    k := 1.0 - eta * eta * (1.0 - nd * nd)
    if k < 0.0 {
        return Vec3f(x: 0.0, y: 0.0, z: 0.0)
    }
    return self.MulScalar(eta).Sub(n.MulScalar(eta * nd + Sqrt(k)))
}

export gpu Vec3f.Min(self, o: Vec3f): Vec3f {
    return Vec3f(x: Min(self.x, o.x), y: Min(self.y, o.y), z: Min(self.z, o.z))
}

export gpu Vec3f.Max(self, o: Vec3f): Vec3f {
    return Vec3f(x: Max(self.x, o.x), y: Max(self.y, o.y), z: Max(self.z, o.z))
}

export gpu Vec3f.Abs(self): Vec3f {
    return Vec3f(x: Abs(self.x), y: Abs(self.y), z: Abs(self.z))
}

export gpu Vec3f.Clamp(self, lo: Vec3f, hi: Vec3f): Vec3f {
    return self.Max(lo).Min(hi)
}

export gpu Vec3f.Lerp(self, o: Vec3f, t: f32): Vec3f {
    return Vec3f(x: Lerp(self.x, o.x, t), y: Lerp(self.y, o.y, t), z: Lerp(self.z, o.z, t))
}

export gpu Vec3f.Floor(self): Vec3f {
    return Vec3f(x: Floor(self.x), y: Floor(self.y), z: Floor(self.z))
}

export gpu Vec3f.Ceil(self): Vec3f {
    return Vec3f(x: Ceil(self.x), y: Ceil(self.y), z: Ceil(self.z))
}

export gpu Vec3f.Fract(self): Vec3f {
    return Vec3f(x: Fract(self.x), y: Fract(self.y), z: Fract(self.z))
}

export gpu Vec3f.Saturate(self): Vec3f {
    return Vec3f(x: Saturate(self.x), y: Saturate(self.y), z: Saturate(self.z))
}

export gpu Vec3f.ToF16(self): Vec3h {
    return Vec3h(x: F16.FromF32(self.x), y: F16.FromF32(self.y), z: F16.FromF32(self.z))
}

export gpu Vec3f.Get(self, i: u32): f32 {
    if i == 0 {
        return self.x
    }
    if i == 1 {
        return self.y
    }
    return self.z
}

export gpu Vec3f.Set(mut self, i: u32, v: f32) {
    if i == 0 {
        self.x = v
    } else if i == 1 {
        self.y = v
    } else {
        self.z = v
    }
}

export gpu Vec3f.Lt(self, o: Vec3f): Vec3b {
    return Vec3b(x: self.x < o.x, y: self.y < o.y, z: self.z < o.z)
}

export gpu Vec3f.Le(self, o: Vec3f): Vec3b {
    return Vec3b(x: self.x <= o.x, y: self.y <= o.y, z: self.z <= o.z)
}

export gpu Vec3f.Gt(self, o: Vec3f): Vec3b {
    return Vec3b(x: self.x > o.x, y: self.y > o.y, z: self.z > o.z)
}

export gpu Vec3f.Ge(self, o: Vec3f): Vec3b {
    return Vec3b(x: self.x >= o.x, y: self.y >= o.y, z: self.z >= o.z)
}

// --- Vec4f methods ---

export gpu Vec4f.Xy(self): Vec2f {
    return Vec2f(x: self.x, y: self.y)
}

export gpu Vec4f.Zw(self): Vec2f {
    return Vec2f(x: self.z, y: self.w)
}

export gpu Vec4f.Xyz(self): Vec3f {
    return Vec3f(x: self.x, y: self.y, z: self.z)
}

export gpu Vec4f.Rgb(self): Vec3f {
    return Vec3f(x: self.x, y: self.y, z: self.z)
}

export gpu Vec4f.Add(self, o: Vec4f): Vec4f {
    return Vec4f(x: self.x + o.x, y: self.y + o.y, z: self.z + o.z, w: self.w + o.w)
}

export gpu Vec4f.Sub(self, o: Vec4f): Vec4f {
    return Vec4f(x: self.x - o.x, y: self.y - o.y, z: self.z - o.z, w: self.w - o.w)
}

export gpu Vec4f.Mul(self, o: Vec4f): Vec4f {
    return Vec4f(x: self.x * o.x, y: self.y * o.y, z: self.z * o.z, w: self.w * o.w)
}

export gpu Vec4f.Div(self, o: Vec4f): Vec4f {
    return Vec4f(x: self.x / o.x, y: self.y / o.y, z: self.z / o.z, w: self.w / o.w)
}

export gpu Vec4f.Neg(self): Vec4f {
    return Vec4f(x: -self.x, y: -self.y, z: -self.z, w: -self.w)
}

export gpu Vec4f.AddScalar(self, s: f32): Vec4f {
    return Vec4f(x: self.x + s, y: self.y + s, z: self.z + s, w: self.w + s)
}

export gpu Vec4f.SubScalar(self, s: f32): Vec4f {
    return Vec4f(x: self.x - s, y: self.y - s, z: self.z - s, w: self.w - s)
}

export gpu Vec4f.MulScalar(self, s: f32): Vec4f {
    return Vec4f(x: self.x * s, y: self.y * s, z: self.z * s, w: self.w * s)
}

export gpu Vec4f.DivScalar(self, s: f32): Vec4f {
    return Vec4f(x: self.x / s, y: self.y / s, z: self.z / s, w: self.w / s)
}

export gpu ScalarAddVec4f(s: f32, v: Vec4f): Vec4f {
    return Vec4f(x: s + v.x, y: s + v.y, z: s + v.z, w: s + v.w)
}

export gpu ScalarSubVec4f(s: f32, v: Vec4f): Vec4f {
    return Vec4f(x: s - v.x, y: s - v.y, z: s - v.z, w: s - v.w)
}

export gpu ScalarMulVec4f(s: f32, v: Vec4f): Vec4f {
    return Vec4f(x: s * v.x, y: s * v.y, z: s * v.z, w: s * v.w)
}

export gpu ScalarDivVec4f(s: f32, v: Vec4f): Vec4f {
    return Vec4f(x: s / v.x, y: s / v.y, z: s / v.z, w: s / v.w)
}

export gpu Vec4f.Eq(self, o: Vec4f): bool {
    return self.x == o.x && self.y == o.y && self.z == o.z && self.w == o.w
}

export gpu Vec4f.Ne(self, o: Vec4f): bool {
    return self.x != o.x || self.y != o.y || self.z != o.z || self.w != o.w
}

export gpu Vec4f.Dot(self, o: Vec4f): f32 {
    return self.x * o.x + self.y * o.y + self.z * o.z + self.w * o.w
}

export gpu Vec4f.LengthSq(self): f32 {
    return self.Dot(self)
}

export gpu Vec4f.Length(self): f32 {
    return Sqrt(self.LengthSq())
}

export gpu Vec4f.Normalize(self): Vec4f {
    return self.MulScalar(InvSqrt(self.LengthSq()))
}

export gpu Vec4f.Min(self, o: Vec4f): Vec4f {
    return Vec4f(x: Min(self.x, o.x), y: Min(self.y, o.y), z: Min(self.z, o.z), w: Min(self.w, o.w))
}

export gpu Vec4f.Max(self, o: Vec4f): Vec4f {
    return Vec4f(x: Max(self.x, o.x), y: Max(self.y, o.y), z: Max(self.z, o.z), w: Max(self.w, o.w))
}

export gpu Vec4f.Abs(self): Vec4f {
    return Vec4f(x: Abs(self.x), y: Abs(self.y), z: Abs(self.z), w: Abs(self.w))
}

export gpu Vec4f.Clamp(self, lo: Vec4f, hi: Vec4f): Vec4f {
    return self.Max(lo).Min(hi)
}

export gpu Vec4f.Lerp(self, o: Vec4f, t: f32): Vec4f {
    return Vec4f(
        x: Lerp(self.x, o.x, t),
        y: Lerp(self.y, o.y, t),
        z: Lerp(self.z, o.z, t),
        w: Lerp(self.w, o.w, t),
    )
}

export gpu Vec4f.Saturate(self): Vec4f {
    return Vec4f(x: Saturate(self.x), y: Saturate(self.y), z: Saturate(self.z), w: Saturate(self.w))
}

export gpu Vec4f.ToF16(self): Vec4h {
    return Vec4h(
        x: F16.FromF32(self.x),
        y: F16.FromF32(self.y),
        z: F16.FromF32(self.z),
        w: F16.FromF32(self.w),
    )
}

export gpu Vec4f.Get(self, i: u32): f32 {
    if i == 0 {
        return self.x
    }
    if i == 1 {
        return self.y
    }
    if i == 2 {
        return self.z
    }
    return self.w
}

export gpu Vec4f.Set(mut self, i: u32, v: f32) {
    if i == 0 {
        self.x = v
    } else if i == 1 {
        self.y = v
    } else if i == 2 {
        self.z = v
    } else {
        self.w = v
    }
}

export gpu Vec4f.Lt(self, o: Vec4f): Vec4b {
    return Vec4b(x: self.x < o.x, y: self.y < o.y, z: self.z < o.z, w: self.w < o.w)
}

export gpu Vec4f.Le(self, o: Vec4f): Vec4b {
    return Vec4b(x: self.x <= o.x, y: self.y <= o.y, z: self.z <= o.z, w: self.w <= o.w)
}

export gpu Vec4f.Gt(self, o: Vec4f): Vec4b {
    return Vec4b(x: self.x > o.x, y: self.y > o.y, z: self.z > o.z, w: self.w > o.w)
}

export gpu Vec4f.Ge(self, o: Vec4f): Vec4b {
    return Vec4b(x: self.x >= o.x, y: self.y >= o.y, z: self.z >= o.z, w: self.w >= o.w)
}

// --- Integer vectors (Vec2i/3i/4i, Vec2u/3u/4u) ---

export gpu Vec2i.Add(self, o: Vec2i): Vec2i {
    return Vec2i(x: self.x +% o.x, y: self.y +% o.y)
}

export gpu Vec2i.Sub(self, o: Vec2i): Vec2i {
    return Vec2i(x: self.x -% o.x, y: self.y -% o.y)
}

export gpu Vec2i.Mul(self, o: Vec2i): Vec2i {
    return Vec2i(x: self.x *% o.x, y: self.y *% o.y)
}

export gpu Vec2i.Neg(self): Vec2i {
    return Vec2i(x: 0 -% self.x, y: 0 -% self.y)
}

export gpu Vec2i.Eq(self, o: Vec2i): bool {
    return self.x == o.x && self.y == o.y
}

export gpu Vec2i.Ne(self, o: Vec2i): bool {
    return self.x != o.x || self.y != o.y
}

export gpu Vec2i.ToF32(self): Vec2f {
    return Vec2f(x: Cast[f32](self.x), y: Cast[f32](self.y))
}

export gpu Vec2i.Get(self, i: u32): i32 {
    if i == 0 {
        return self.x
    }
    return self.y
}

export gpu Vec2i.Set(mut self, i: u32, v: i32) {
    if i == 0 {
        self.x = v
    } else {
        self.y = v
    }
}

export gpu Vec3i.Add(self, o: Vec3i): Vec3i {
    return Vec3i(x: self.x +% o.x, y: self.y +% o.y, z: self.z +% o.z)
}

export gpu Vec3i.Sub(self, o: Vec3i): Vec3i {
    return Vec3i(x: self.x -% o.x, y: self.y -% o.y, z: self.z -% o.z)
}

export gpu Vec3i.Mul(self, o: Vec3i): Vec3i {
    return Vec3i(x: self.x *% o.x, y: self.y *% o.y, z: self.z *% o.z)
}

export gpu Vec3i.Neg(self): Vec3i {
    return Vec3i(x: 0 -% self.x, y: 0 -% self.y, z: 0 -% self.z)
}

export gpu Vec3i.Eq(self, o: Vec3i): bool {
    return self.x == o.x && self.y == o.y && self.z == o.z
}

export gpu Vec3i.Ne(self, o: Vec3i): bool {
    return self.x != o.x || self.y != o.y || self.z != o.z
}

export gpu Vec3i.ToF32(self): Vec3f {
    return Vec3f(x: Cast[f32](self.x), y: Cast[f32](self.y), z: Cast[f32](self.z))
}

export gpu Vec3i.Get(self, i: u32): i32 {
    if i == 0 {
        return self.x
    }
    if i == 1 {
        return self.y
    }
    return self.z
}

export gpu Vec3i.Set(mut self, i: u32, v: i32) {
    if i == 0 {
        self.x = v
    } else if i == 1 {
        self.y = v
    } else {
        self.z = v
    }
}

export gpu Vec4i.Add(self, o: Vec4i): Vec4i {
    return Vec4i(x: self.x +% o.x, y: self.y +% o.y, z: self.z +% o.z, w: self.w +% o.w)
}

export gpu Vec4i.Sub(self, o: Vec4i): Vec4i {
    return Vec4i(x: self.x -% o.x, y: self.y -% o.y, z: self.z -% o.z, w: self.w -% o.w)
}

export gpu Vec4i.Mul(self, o: Vec4i): Vec4i {
    return Vec4i(x: self.x *% o.x, y: self.y *% o.y, z: self.z *% o.z, w: self.w *% o.w)
}

export gpu Vec4i.Neg(self): Vec4i {
    return Vec4i(x: 0 -% self.x, y: 0 -% self.y, z: 0 -% self.z, w: 0 -% self.w)
}

export gpu Vec4i.Eq(self, o: Vec4i): bool {
    return self.x == o.x && self.y == o.y && self.z == o.z && self.w == o.w
}

export gpu Vec4i.Ne(self, o: Vec4i): bool {
    return self.x != o.x || self.y != o.y || self.z != o.z || self.w != o.w
}

export gpu Vec4i.ToF32(self): Vec4f {
    return Vec4f(x: Cast[f32](self.x), y: Cast[f32](self.y), z: Cast[f32](self.z), w: Cast[f32](self.w))
}

export gpu Vec4i.Get(self, i: u32): i32 {
    if i == 0 {
        return self.x
    }
    if i == 1 {
        return self.y
    }
    if i == 2 {
        return self.z
    }
    return self.w
}

export gpu Vec4i.Set(mut self, i: u32, v: i32) {
    if i == 0 {
        self.x = v
    } else if i == 1 {
        self.y = v
    } else if i == 2 {
        self.z = v
    } else {
        self.w = v
    }
}

export gpu Vec2u.Add(self, o: Vec2u): Vec2u {
    return Vec2u(x: self.x +% o.x, y: self.y +% o.y)
}

export gpu Vec2u.Sub(self, o: Vec2u): Vec2u {
    return Vec2u(x: self.x -% o.x, y: self.y -% o.y)
}

export gpu Vec2u.Mul(self, o: Vec2u): Vec2u {
    return Vec2u(x: self.x *% o.x, y: self.y *% o.y)
}

export gpu Vec2u.Eq(self, o: Vec2u): bool {
    return self.x == o.x && self.y == o.y
}

export gpu Vec2u.Ne(self, o: Vec2u): bool {
    return self.x != o.x || self.y != o.y
}

export gpu Vec2u.ToF32(self): Vec2f {
    return Vec2f(x: Cast[f32](self.x), y: Cast[f32](self.y))
}

export gpu Vec2u.Get(self, i: u32): u32 {
    if i == 0 {
        return self.x
    }
    return self.y
}

export gpu Vec2u.Set(mut self, i: u32, v: u32) {
    if i == 0 {
        self.x = v
    } else {
        self.y = v
    }
}

export gpu Vec3u.Add(self, o: Vec3u): Vec3u {
    return Vec3u(x: self.x +% o.x, y: self.y +% o.y, z: self.z +% o.z)
}

export gpu Vec3u.Sub(self, o: Vec3u): Vec3u {
    return Vec3u(x: self.x -% o.x, y: self.y -% o.y, z: self.z -% o.z)
}

export gpu Vec3u.Mul(self, o: Vec3u): Vec3u {
    return Vec3u(x: self.x *% o.x, y: self.y *% o.y, z: self.z *% o.z)
}

export gpu Vec3u.Eq(self, o: Vec3u): bool {
    return self.x == o.x && self.y == o.y && self.z == o.z
}

export gpu Vec3u.Ne(self, o: Vec3u): bool {
    return self.x != o.x || self.y != o.y || self.z != o.z
}

export gpu Vec3u.ToF32(self): Vec3f {
    return Vec3f(x: Cast[f32](self.x), y: Cast[f32](self.y), z: Cast[f32](self.z))
}

export gpu Vec3u.Get(self, i: u32): u32 {
    if i == 0 {
        return self.x
    }
    if i == 1 {
        return self.y
    }
    return self.z
}

export gpu Vec3u.Set(mut self, i: u32, v: u32) {
    if i == 0 {
        self.x = v
    } else if i == 1 {
        self.y = v
    } else {
        self.z = v
    }
}

export gpu Vec4u.Add(self, o: Vec4u): Vec4u {
    return Vec4u(x: self.x +% o.x, y: self.y +% o.y, z: self.z +% o.z, w: self.w +% o.w)
}

export gpu Vec4u.Sub(self, o: Vec4u): Vec4u {
    return Vec4u(x: self.x -% o.x, y: self.y -% o.y, z: self.z -% o.z, w: self.w -% o.w)
}

export gpu Vec4u.Mul(self, o: Vec4u): Vec4u {
    return Vec4u(x: self.x *% o.x, y: self.y *% o.y, z: self.z *% o.z, w: self.w *% o.w)
}

export gpu Vec4u.Eq(self, o: Vec4u): bool {
    return self.x == o.x && self.y == o.y && self.z == o.z && self.w == o.w
}

export gpu Vec4u.Ne(self, o: Vec4u): bool {
    return self.x != o.x || self.y != o.y || self.z != o.z || self.w != o.w
}

export gpu Vec4u.ToF32(self): Vec4f {
    return Vec4f(x: Cast[f32](self.x), y: Cast[f32](self.y), z: Cast[f32](self.z), w: Cast[f32](self.w))
}

export gpu Vec4u.Get(self, i: u32): u32 {
    if i == 0 {
        return self.x
    }
    if i == 1 {
        return self.y
    }
    if i == 2 {
        return self.z
    }
    return self.w
}

export gpu Vec4u.Set(mut self, i: u32, v: u32) {
    if i == 0 {
        self.x = v
    } else if i == 1 {
        self.y = v
    } else if i == 2 {
        self.z = v
    } else {
        self.w = v
    }
}

// --- Half-precision vectors (Vec2h/3h/4h) ---

export gpu Vec2h.ToF32(self): Vec2f {
    return Vec2f(x: self.x.ToF32(), y: self.y.ToF32())
}

export gpu Vec2h.Add(self, o: Vec2h): Vec2h {
    return Vec2h(x: self.x.Add(o.x), y: self.y.Add(o.y))
}

export gpu Vec2h.Sub(self, o: Vec2h): Vec2h {
    return Vec2h(x: self.x.Sub(o.x), y: self.y.Sub(o.y))
}

export gpu Vec2h.Mul(self, o: Vec2h): Vec2h {
    return Vec2h(x: self.x.Mul(o.x), y: self.y.Mul(o.y))
}

export gpu Vec2h.Div(self, o: Vec2h): Vec2h {
    return Vec2h(x: self.x.Div(o.x), y: self.y.Div(o.y))
}

export gpu Vec2h.Neg(self): Vec2h {
    return Vec2h(x: self.x.Neg(), y: self.y.Neg())
}

export gpu Vec2h.MulScalar(self, s: F16): Vec2h {
    return Vec2h(x: self.x.Mul(s), y: self.y.Mul(s))
}

export gpu Vec2h.Dot(self, o: Vec2h): F16 {
    return self.x.Mul(o.x).Add(self.y.Mul(o.y))
}

export gpu Vec2h.Get(self, i: u32): F16 {
    if i == 0 {
        return self.x
    }
    return self.y
}

export gpu Vec2h.Set(mut self, i: u32, v: F16) {
    if i == 0 {
        self.x = v
    } else {
        self.y = v
    }
}

export gpu Vec3h.ToF32(self): Vec3f {
    return Vec3f(x: self.x.ToF32(), y: self.y.ToF32(), z: self.z.ToF32())
}

export gpu Vec3h.Add(self, o: Vec3h): Vec3h {
    return Vec3h(x: self.x.Add(o.x), y: self.y.Add(o.y), z: self.z.Add(o.z))
}

export gpu Vec3h.Sub(self, o: Vec3h): Vec3h {
    return Vec3h(x: self.x.Sub(o.x), y: self.y.Sub(o.y), z: self.z.Sub(o.z))
}

export gpu Vec3h.Mul(self, o: Vec3h): Vec3h {
    return Vec3h(x: self.x.Mul(o.x), y: self.y.Mul(o.y), z: self.z.Mul(o.z))
}

export gpu Vec3h.Div(self, o: Vec3h): Vec3h {
    return Vec3h(x: self.x.Div(o.x), y: self.y.Div(o.y), z: self.z.Div(o.z))
}

export gpu Vec3h.Neg(self): Vec3h {
    return Vec3h(x: self.x.Neg(), y: self.y.Neg(), z: self.z.Neg())
}

export gpu Vec3h.MulScalar(self, s: F16): Vec3h {
    return Vec3h(x: self.x.Mul(s), y: self.y.Mul(s), z: self.z.Mul(s))
}

export gpu Vec3h.Get(self, i: u32): F16 {
    if i == 0 {
        return self.x
    }
    if i == 1 {
        return self.y
    }
    return self.z
}

export gpu Vec3h.Set(mut self, i: u32, v: F16) {
    if i == 0 {
        self.x = v
    } else if i == 1 {
        self.y = v
    } else {
        self.z = v
    }
}

export gpu Vec4h.ToF32(self): Vec4f {
    return Vec4f(x: self.x.ToF32(), y: self.y.ToF32(), z: self.z.ToF32(), w: self.w.ToF32())
}

export gpu Vec4h.Add(self, o: Vec4h): Vec4h {
    return Vec4h(x: self.x.Add(o.x), y: self.y.Add(o.y), z: self.z.Add(o.z), w: self.w.Add(o.w))
}

export gpu Vec4h.Sub(self, o: Vec4h): Vec4h {
    return Vec4h(x: self.x.Sub(o.x), y: self.y.Sub(o.y), z: self.z.Sub(o.z), w: self.w.Sub(o.w))
}

export gpu Vec4h.Mul(self, o: Vec4h): Vec4h {
    return Vec4h(x: self.x.Mul(o.x), y: self.y.Mul(o.y), z: self.z.Mul(o.z), w: self.w.Mul(o.w))
}

export gpu Vec4h.Div(self, o: Vec4h): Vec4h {
    return Vec4h(x: self.x.Div(o.x), y: self.y.Div(o.y), z: self.z.Div(o.z), w: self.w.Div(o.w))
}

export gpu Vec4h.Neg(self): Vec4h {
    return Vec4h(x: self.x.Neg(), y: self.y.Neg(), z: self.z.Neg(), w: self.w.Neg())
}

export gpu Vec4h.MulScalar(self, s: F16): Vec4h {
    return Vec4h(x: self.x.Mul(s), y: self.y.Mul(s), z: self.z.Mul(s), w: self.w.Mul(s))
}

export gpu Vec4h.Dot(self, o: Vec4h): F16 {
    return self.x.Mul(o.x).Add(self.y.Mul(o.y)).Add(self.z.Mul(o.z)).Add(self.w.Mul(o.w))
}

export gpu Vec4h.Get(self, i: u32): F16 {
    if i == 0 {
        return self.x
    }
    if i == 1 {
        return self.y
    }
    if i == 2 {
        return self.z
    }
    return self.w
}

export gpu Vec4h.Set(mut self, i: u32, v: F16) {
    if i == 0 {
        self.x = v
    } else if i == 1 {
        self.y = v
    } else if i == 2 {
        self.z = v
    } else {
        self.w = v
    }
}

// --- Bool vectors ---

export gpu Vec2b.All(self): bool {
    return self.x && self.y
}

export gpu Vec2b.Any(self): bool {
    return self.x || self.y
}

export gpu Vec2b.And(self, o: Vec2b): Vec2b {
    return Vec2b(x: self.x && o.x, y: self.y && o.y)
}

export gpu Vec2b.Or(self, o: Vec2b): Vec2b {
    return Vec2b(x: self.x || o.x, y: self.y || o.y)
}

export gpu Vec2b.Not(self): Vec2b {
    return Vec2b(x: !self.x, y: !self.y)
}

export gpu Vec2b.Get(self, i: u32): bool {
    if i == 0 {
        return self.x
    }
    return self.y
}

export gpu Vec2b.Set(mut self, i: u32, v: bool) {
    if i == 0 {
        self.x = v
    } else {
        self.y = v
    }
}

export gpu Vec3b.All(self): bool {
    return self.x && self.y && self.z
}

export gpu Vec3b.Any(self): bool {
    return self.x || self.y || self.z
}

export gpu Vec3b.And(self, o: Vec3b): Vec3b {
    return Vec3b(x: self.x && o.x, y: self.y && o.y, z: self.z && o.z)
}

export gpu Vec3b.Or(self, o: Vec3b): Vec3b {
    return Vec3b(x: self.x || o.x, y: self.y || o.y, z: self.z || o.z)
}

export gpu Vec3b.Not(self): Vec3b {
    return Vec3b(x: !self.x, y: !self.y, z: !self.z)
}

export gpu Vec3b.Get(self, i: u32): bool {
    if i == 0 {
        return self.x
    }
    if i == 1 {
        return self.y
    }
    return self.z
}

export gpu Vec3b.Set(mut self, i: u32, v: bool) {
    if i == 0 {
        self.x = v
    } else if i == 1 {
        self.y = v
    } else {
        self.z = v
    }
}

export gpu Vec4b.All(self): bool {
    return self.x && self.y && self.z && self.w
}

export gpu Vec4b.Any(self): bool {
    return self.x || self.y || self.z || self.w
}

export gpu Vec4b.And(self, o: Vec4b): Vec4b {
    return Vec4b(x: self.x && o.x, y: self.y && o.y, z: self.z && o.z, w: self.w && o.w)
}

export gpu Vec4b.Or(self, o: Vec4b): Vec4b {
    return Vec4b(x: self.x || o.x, y: self.y || o.y, z: self.z || o.z, w: self.w || o.w)
}

export gpu Vec4b.Not(self): Vec4b {
    return Vec4b(x: !self.x, y: !self.y, z: !self.z, w: !self.w)
}

export gpu Vec4b.Get(self, i: u32): bool {
    if i == 0 {
        return self.x
    }
    if i == 1 {
        return self.y
    }
    if i == 2 {
        return self.z
    }
    return self.w
}

export gpu Vec4b.Set(mut self, i: u32, v: bool) {
    if i == 0 {
        self.x = v
    } else if i == 1 {
        self.y = v
    } else if i == 2 {
        self.z = v
    } else {
        self.w = v
    }
}
