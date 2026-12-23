// Why: objects placed in a large world need one double precision transform for
// points, rays and the single precision data a GPU reads.
// What: Affine, its composition, its action on points and directions, and the
// checked conversion to f32.
// How: three row-major rows for column vectors, with the implied last row
// 0, 0, 0, 1. A sum that overflows on the way is recomputed at a safe scale.

import std.math
import raster

/// A 3x4 row-major matrix for column vectors. Row r and column c are at
/// m[4 * r + c], so the translation is m[3], m[7] and m[11].
export struct Affine {
    export m: [12]f64
}

/// The transform that moves nothing. O(1), no allocation.
export nosuspend noalloc Affine.Identity(): Affine {
    return Affine(m: [
        1.0, 0.0, 0.0, 0.0,
        0.0, 1.0, 0.0, 0.0,
        0.0, 0.0, 1.0, 0.0,
    ])
}

/// Composes translation * rotation * scale, so the scale acts first. A
/// negative scale mirrors and a zero scale flattens. The rotation may have any
/// nonzero finite length. Other rotations and overflow give a transform that
/// IsFinite rejects. O(1), no allocation.
export nosuspend noalloc Affine.New(translation: Vec3, rotation: Quat, scale: Vec3): Affine {
    axes := rotation.Axes()
    x := axes.u.Scale(scale.x)
    y := axes.v.Scale(scale.y)
    z := axes.n.Scale(scale.z)
    return Affine(m: [
        x.x, y.x, z.x, translation.x,
        x.y, y.y, z.y, translation.y,
        x.z, y.z, z.z, translation.z,
    ])
}

/// Composes self * b. The right transform acts first. O(1), no allocation.
export nosuspend noalloc Affine.Mul(&self, b: Affine): Affine {
    var out := b
    for c in 0..4 {
        v := b.Column(c)
        p := if c == 3 { self.Point(v) } else { self.Direction(v) }
        out.m[c] = p.x
        out.m[4 + c] = p.y
        out.m[8 + c] = p.z
    }
    return out
}

/// Transforms a position. From finite inputs a coordinate is infinite only
/// when it does not fit in f64. O(1), no allocation.
export nosuspend noalloc Affine.Point(&self, p: Vec3): Vec3 {
    return V3(
        RowTimes(self.Row(0), p, self.m[3]),
        RowTimes(self.Row(1), p, self.m[7]),
        RowTimes(self.Row(2), p, self.m[11]),
    )
}

/// Point without its guard against sums that overflow on the way, for many
/// points of known size. A finite coordinate is the same as Point's, bit for
/// bit. All three are finite while no coordinate of `p` and no coefficient
/// exceeds 1e153 in magnitude and no translation exceeds 1e307. Beyond that, a
/// coordinate can be infinite or NaN where Point's is finite. O(1), no
/// allocation.
export nosuspend noalloc Affine.PointPlain(&self, p: Vec3): Vec3 {
    return V3(
        RowSum(self.Row(0), p, self.m[3]),
        RowSum(self.Row(1), p, self.m[7]),
        RowSum(self.Row(2), p, self.m[11]),
    )
}

/// Transforms a displacement or a ray direction, ignoring the translation. The
/// length changes with the scale. Use Normal for surface normals. O(1), no
/// allocation.
export nosuspend noalloc Affine.Direction(&self, v: Vec3): Vec3 {
    return V3(
        RowTimes(self.Row(0), v, 0.0),
        RowTimes(self.Row(1), v, 0.0),
        RowTimes(self.Row(2), v, 0.0),
    )
}

/// Whether all twelve coefficients are finite. O(1), no allocation.
export nosuspend noalloc Affine.IsFinite(&self): bool {
    for v in self.m {
        if !math.IsFinite(v) {
            return false
        }
    }
    return true
}

/// The twelve coefficients rounded to f32 in the same row-major order, as a
/// ray tracing instance takes them. Returns none when one is not finite in f32
/// or when rounding alone makes an invertible transform singular. Subtract the
/// viewer's position from a large translation first. O(1), no allocation.
export nosuspend noalloc Affine.Narrow(&self): ?[12]f32 {
    var out: [12]f32 = [0.0; 12]
    var rounded := Affine.Identity()
    for i in 0..12 {
        out[i] = raster.Narrow(self.m[i]) else return none
        rounded.m[i] = f64(out[i])
    }
    if !rounded.Adjugate().IsRegular() && self.Adjugate().IsRegular() {
        return none
    }
    return some(out)
}

/// The same transform for shaders and projections, with the last row 0, 0, 0,
/// 1. Returns none as Narrow does. O(1), no allocation.
export nosuspend noalloc Affine.NarrowMat4(&self): ?raster.Mat4 {
    rows := self.Narrow() else return none
    var out := raster.Identity()
    for i in 0..12 {
        out.m[i] = rows[i]
    }
    return some(out)
}

Affine.Row(&self, r: int): Vec3 {
    return V3(self.m[4 * r], self.m[4 * r + 1], self.m[4 * r + 2])
}

Affine.Column(&self, c: int): Vec3 {
    return V3(self.m[c], self.m[4 + c], self.m[8 + c])
}

// Shared, so that a finite result has the same bits with and without the guard.
RowSum(row: Vec3, v: Vec3, shift: f64): f64 {
    return row.Dot(v) + shift
}

// One output coordinate. After an overflow on the way, the same sum is taken
// with both factors scaled by powers of two and its exponent restored.
RowTimes(row: Vec3, v: Vec3, shift: f64): f64 {
    sum := RowSum(row, v, shift)
    if math.IsFinite(sum) {
        return sum
    }
    a := Scaled(row)
    b := Scaled(v)
    exp := a.exp + b.exp
    return Adjust(a.part.Dot(b.part) + Adjust(shift, -exp), exp)
}
