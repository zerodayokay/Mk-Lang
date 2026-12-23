// Why: one wrong side at a nearly straight corner breaks a triangulation or a
// mesh long after the test that gave it.
// What: Vec2, Sign and the predicates Orient2, Orient3 and InCircle, whose
// sign is exact for every finite input.
// How: a determinant in f64 decides when it exceeds a bound on its rounding
// error, after Shewchuk, "Adaptive Precision Floating-Point Arithmetic and Fast
// Robust Geometric Predicates", 1997. Otherwise Leibniz' formula over the
// unrounded coordinates decides, in integers wide enough for all of f64.

import std.derive
import std.math

/// A point or a direction in a plane, with y a quarter turn counterclockwise
/// from x.
export struct Vec2 {
    export x: f64
    export y: f64
}

/// Makes a plane vector from its two components. O(1).
export nosuspend noalloc V2(x: f64, y: f64): Vec2 {
    return Vec2(x, y)
}

/// Whether each component is finite. O(1).
export nosuspend noalloc Vec2.IsFinite(self): bool {
    return math.IsFinite(self.x) && math.IsFinite(self.y)
}

/// The exact sign of a determinant. It says on which side a point lies and
/// nothing about how far away. `==` and `!=` compare two signs, and Eq does where
/// a type parameter asks for it.
export enum Sign {
    Negative
    Zero
    Positive
}

gen derive.Eq(Sign)

/// The opposite sign. Zero stays zero. O(1).
export nosuspend noalloc Sign.Flip(self): Sign {
    return match self {
        .Negative { Sign.Positive }
        .Zero { Sign.Zero }
        .Positive { Sign.Negative }
    }
}

// Each bound is a share of the summed magnitudes of the products. With e =
// 2^-53, a coordinate difference, a product and a sum are each off by at most e
// of their size, and the last sum cannot change the sign. That adds up to 3 e
// for Orient2, 7 e for Orient3 and 10 e for InCircle, plus terms in e^2. The
// next power of two above is exact to multiply with and leaves room for those
// terms and for the rounding of the bound itself.
const LineShare: f64 = f64.FromBits(0x3CC0000000000000)   // 2^-51
const PlaneShare: f64 = f64.FromBits(0x3CD0000000000000)  // 2^-50
const CircleShare: f64 = f64.FromBits(0x3CE0000000000000) // 2^-49

// A product that underflows is off by up to 2^-1075 whatever its size.
// Underflow raises each factor of a later product by this much, so that its
// share of the bound, 2^-1070 or more, exceeds what the factor lost. Floor
// covers the last products. Sums and differences lose nothing to underflow.
const Underflow: f64 = f64.FromBits(0x0030000000000000) // 2^-1020
const Floor: f64 = f64.FromBits(0x10)                   // 2^-1070

// None when the rounding error could reach zero. A step that overflows makes
// the bound infinite or NaN, and so does a coordinate that is not finite.
Clear(det: f64, bound: f64): ?Sign {
    if det > bound {
        return some(Sign.Positive)
    }
    return if det < -bound { some(Sign.Negative) } else { none }
}

/// On which side of the directed line from `a` to `b` the point `c` lies:
/// Positive on the left, where `a`, `b`, `c` turn counterclockwise, Negative on
/// the right and Zero on the line or when two points are equal. Exact for all
/// finite points, and none for any other. Swapping two points flips the sign,
/// rotating the three keeps it. O(1), no allocation.
export nosuspend noalloc Orient2(a: Vec2, b: Vec2, c: Vec2): ?Sign {
    left := (a.x - c.x) * (b.y - c.y)
    right := (a.y - c.y) * (b.x - c.x)
    bound := LineShare * (math.Abs(left) + math.Abs(right)) + Floor
    if sign := Clear(left - right, bound) {
        return some(sign)
    }
    return ExactLine(a, b, c)
}

/// On which side of the plane through `a`, `b` and `c` the point `d` lies:
/// Positive on the side of the normal (b - a) x (c - a), from where `a`, `b`,
/// `c` turn counterclockwise, Negative on the other and Zero on the plane or
/// when the three lie on a line. Exact for all finite points, and none for any
/// other. Swapping any two of the four points flips the sign, rotating three of
/// them keeps it. O(1), no allocation.
export nosuspend noalloc Orient3(a: Vec3, b: Vec3, c: Vec3, d: Vec3): ?Sign {
    u := b.Sub(a)
    v := c.Sub(a)
    w := d.Sub(a)
    x := Minor(u.y, u.z, v.y, v.z)
    y := Minor(u.z, u.x, v.z, v.x)
    z := Minor(u.x, u.y, v.x, v.y)
    size := math.Abs(w.x) * x.size + math.Abs(w.y) * y.size + math.Abs(w.z) * z.size
    det := w.x * x.det + w.y * y.det + w.z * z.det
    if sign := Clear(det, PlaneShare * size + Floor) {
        return some(sign)
    }
    return ExactPlane(a, b, c, d)
}

/// Whether `d` lies inside the circle through `a`, `b` and `c`: for a
/// counterclockwise triangle Positive inside, Negative outside and Zero on the
/// circle, for a clockwise one the opposite. When the three lie on a line in
/// this order, that line is the circle and Positive is on its left. Exact for
/// all finite points, and none for any other. Swapping any two of the four
/// points flips the sign, rotating three of them keeps it. O(1), no allocation.
export nosuspend noalloc InCircle(a: Vec2, b: Vec2, c: Vec2, d: Vec2): ?Sign {
    ax := a.x - d.x
    ay := a.y - d.y
    bx := b.x - d.x
    by := b.y - d.y
    cx := c.x - d.x
    cy := c.y - d.y
    ab := Minor(ax, ay, bx, by)
    bc := Minor(bx, by, cx, cy)
    ca := Minor(cx, cy, ax, ay)
    aa := ax * ax + ay * ay
    bb := bx * bx + by * by
    cc := cx * cx + cy * cy
    size := (aa + Underflow) * bc.size + (bb + Underflow) * ca.size + (cc + Underflow) * ab.size
    if sign := Clear(aa * bc.det + bb * ca.det + cc * ab.det, CircleShare * size + Floor) {
        return some(sign)
    }
    return ExactCircle(a, b, c, d)
}

// The determinant of two rows and the summed magnitudes of its products.
Minor(ax: f64, ay: f64, bx: f64, by: f64): (det: f64, size: f64) {
    left := ax * by
    right := ay * bx
    return (det: left - right, size: math.Abs(left) + math.Abs(right) + Underflow)
}
