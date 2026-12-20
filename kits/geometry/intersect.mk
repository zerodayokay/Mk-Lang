// Why: nearest-hit tests and grid traversal have different boundary rules.
// What: ray queries for spheres, planes, triangles and axis-aligned boxes.
// How: use the open interval for surfaces and retain both ends when
// clipping a box. Returned parameters multiply the original direction.

import std.math

// A determinant multiplies three coordinates, the sphere discriminant
// four. Leave ordinary coordinates alone. Scale extreme inputs by exact
// powers of two, restoring their exponents only on the answer.
Exponent(size: f64): int {
    if size == 0.0 || size >= 1e-60 && size <= 1e60 {
        return 0
    }
    return math.FrExp(size).exp
}

Adjust(value: f64, exp: int): f64 {
    return if exp == 0 { value } else { math.LdExp(value, exp) }
}

Shift(v: Vec3, exp: int): Vec3 {
    if exp == 0 {
        return v
    }
    return V3(math.LdExp(v.x, exp), math.LdExp(v.y, exp), math.LdExp(v.z, exp))
}

Scaled(v: Vec3): (part: Vec3, exp: int) {
    size := Greater(math.Abs(v.x), Greater(math.Abs(v.y), math.Abs(v.z)))
    exp := Exponent(size)
    return (part: Shift(v, -exp), exp)
}

// Opposite signs can make a subtraction overflow before normalization.
Separation(a: Vec3, b: Vec3): (part: Vec3, exp: int) {
    delta := a.Sub(b)
    if delta.IsFinite() {
        return Scaled(delta)
    }
    half := Scaled(a.Scale(0.5).Sub(b.Scale(0.5)))
    return (part: half.part, exp: half.exp + 1)
}

/// The closest sphere hit in (low, high). A tangent counts and a ray
/// starting inside can hit the far surface. Requires a positive finite
/// radius. O(1), no allocation.
export nosuspend noalloc Ray.Sphere(&self, center: Vec3, radius: f64, low: f64, high: f64): ?f64 {
    if !(radius > 0.0 && math.IsFinite(radius) && low < high) {
        return none
    }
    direction := Scaled(self.dir)
    d := direction.part
    a := d.Dot(d)
    if !(a > 0.0 && math.IsFinite(a)) {
        return none
    }
    offset := Separation(center, self.origin)
    r_exp := Exponent(radius)
    // Scale both offset and radius to the larger exponent so neither overflows
    // when computing `to`, `perp = to x d`, or `r * r * a - perp.Dot(perp)`.
    scale := if offset.part.x == 0.0 && offset.part.y == 0.0 && offset.part.z == 0.0 {
        r_exp
    } else if offset.exp > r_exp {
        offset.exp
    } else {
        r_exp
    }
    to := Shift(offset.part, offset.exp - scale)
    r := Adjust(radius, -scale)
    b := to.Dot(d)
    // Perpendicular distance avoids subtracting two squared distances
    // to the center, which can erase a small sphere far down the ray.
    perp := to.Cross(d)
    disc := r * r * a - perp.Dot(perp)
    if !(disc >= 0.0 && math.IsFinite(disc)) {
        return none
    }
    root := math.Sqrt(disc)
    first := Adjust((b - root) / a, scale - direction.exp)
    if first > low && first < high {
        return some(first)
    }
    last := Adjust((b + root) / a, scale - direction.exp)
    if last > low && last < high {
        return some(last)
    }
    return none
}

/// Meets the two-sided plane through point in (low, high). Parallel rays
/// and a zero normal miss. The normal may have any length. O(1), no allocation.
export nosuspend noalloc Ray.Plane(&self, point: Vec3, normal: Vec3, low: f64, high: f64): ?f64 {
    n := Scaled(normal).part
    d := Scaled(self.dir)
    denom := n.Dot(d.part)
    if denom == 0.0 || !math.IsFinite(denom) {
        return none
    }
    offset := Separation(point, self.origin)
    t := Adjust(offset.part.Dot(n) / denom, offset.exp - d.exp)
    return if t > low && t < high { some(t) } else { none }
}

/// Meets the two-sided triangle ABC in (low, high), including its edges.
/// The three corner weights are 1-u-v, u and v. Degenerate triangles
/// and parallel rays miss. O(1), no allocation.
export nosuspend noalloc Ray.Triangle(
    &self, a: Vec3, b: Vec3, c: Vec3, low: f64, high: f64,
): ?(t: f64, u: f64, v: f64) {
    // Möller–Trumbore. Keep the two edge vectors unnormalized.
    e1 := Separation(b, a)
    e2 := Separation(c, a)
    d := Scaled(self.dir)
    p := d.part.Cross(e2.part)
    det := e1.part.Dot(p)
    if det == 0.0 || !math.IsFinite(det) {
        return none
    }
    s := Separation(self.origin, a)
    u := Adjust(s.part.Dot(p) / det, s.exp - e1.exp)
    if !(u >= 0.0 && u <= 1.0) {
        return none
    }
    q := s.part.Cross(e1.part)
    v := Adjust(d.part.Dot(q) / det, s.exp - e2.exp)
    if !(v >= 0.0 && u + v <= 1.0) {
        return none
    }
    t := Adjust(e2.part.Dot(q) / det, s.exp - d.exp)
    if t > low && t < high {
        return some((t, u, v))
    }
    return none
}

Slab(edge: f64, origin: f64, direction: f64): f64 {
    delta := edge - origin
    if math.IsFinite(delta) {
        return delta / direction
    }
    return 2.0 * ((edge * 0.5 - origin * 0.5) / direction)
}

/// Clips [low, high] against a closed axis-aligned box. A single point
/// is a hit. Reversed bounds, a zero direction or non-finite coordinates
/// return none. The interval endpoints may be infinite. O(1), no allocation.
export nosuspend noalloc Ray.Box(
    &self, lo: Vec3, hi: Vec3, low: f64, high: f64,
): ?(enter: f64, exit: f64) {
    if !(low <= high) || !lo.IsFinite() || !hi.IsFinite() || !self.dir.IsFinite() || !self.origin.IsFinite() {
        return none
    }
    if self.dir.x == 0.0 && self.dir.y == 0.0 && self.dir.z == 0.0 {
        return none
    }
    var enter := low
    var exit := high
    for axis in 0..3 {
        o := self.origin.Axis(axis).Must()
        d := self.dir.Axis(axis).Must()
        left := lo.Axis(axis).Must()
        right := hi.Axis(axis).Must()
        if left > right {
            return none
        }
        if d == 0.0 {
            if o < left || o > right {
                return none
            }
            continue
        }
        a := Slab(left, o, d)
        b := Slab(right, o, d)
        enter = Greater(enter, Lesser(a, b))
        exit = Lesser(exit, Greater(a, b))
        if enter > exit {
            return none
        }
    }
    if enter == math.Inf || exit == -math.Inf {
        return none
    }
    return some((enter, exit))
}
