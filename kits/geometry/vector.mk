// Why: shading, intersections and camera directions share the same arithmetic.
// What: right-handed vectors, rays and local coordinate frames in f64.
// How: component operations on plain values and scaled lengths at the extremes.

import std.math

// Concrete comparisons keep these operations independent of an Ord callback.
Lesser(a: f64, b: f64): f64 {
    return if b < a { b } else { a }
}

Greater(a: f64, b: f64): f64 {
    return if b > a { b } else { a }
}

/// A point, a direction or a linear RGB colour.
export struct Vec3 {
    export x: f64
    export y: f64
    export z: f64
}

/// Makes a vector from its three components. O(1).
export nosuspend noalloc V3(x: f64, y: f64, z: f64): Vec3 {
    return Vec3(x, y, z)
}

/// The vector with every component `k`. O(1).
export nosuspend noalloc Splat(k: f64): Vec3 {
    return Vec3(x: k, y: k, z: k)
}

/// Componentwise sum. O(1).
export nosuspend noalloc Vec3.Add(self, o: Vec3): Vec3 {
    return Vec3(x: self.x + o.x, y: self.y + o.y, z: self.z + o.z)
}

/// Componentwise difference. O(1).
export nosuspend noalloc Vec3.Sub(self, o: Vec3): Vec3 {
    return Vec3(x: self.x - o.x, y: self.y - o.y, z: self.z - o.z)
}

/// Scales by `k`. O(1).
export nosuspend noalloc Vec3.Scale(self, k: f64): Vec3 {
    return Vec3(x: self.x * k, y: self.y * k, z: self.z * k)
}

/// Componentwise product, as a filter applies to a colour. O(1).
export nosuspend noalloc Vec3.Mul(self, o: Vec3): Vec3 {
    return Vec3(x: self.x * o.x, y: self.y * o.y, z: self.z * o.z)
}

/// The dot product. O(1).
export nosuspend noalloc Vec3.Dot(self, o: Vec3): f64 {
    return self.x * o.x + self.y * o.y + self.z * o.z
}

/// The cross product. O(1).
export nosuspend noalloc Vec3.Cross(self, o: Vec3): Vec3 {
    return Vec3(
        x: self.y * o.z - self.z * o.y,
        y: self.z * o.x - self.x * o.z,
        z: self.x * o.y - self.y * o.x,
    )
}

/// The Euclidean length, infinite if the result overflows. O(1).
export nosuspend noalloc Vec3.Len(self): f64 {
    return math.Hypot(math.Hypot(self.x, self.y), self.z)
}

/// A finite vector scaled to length one. Zero stays zero. O(1).
export nosuspend noalloc Vec3.Unit(self): Vec3 {
    n := self.Len()
    if n == 0.0 {
        return self
    }
    if n >= f64.FromBits(0x0010000000000000) && math.IsFinite(n) {
        return self.Scale(1.0 / n)
    }
    // Avoid a subnormal length or a non-finite reciprocal. Divide each
    // component directly, even when 1 / scale would itself overflow.
    scale := Greater(math.Abs(self.x), Greater(math.Abs(self.y), math.Abs(self.z)))
    scaled := V3(self.x / scale, self.y / scale, self.z / scale)
    return scaled.Scale(1.0 / scaled.Len())
}

/// Whether each component is finite. O(1).
export nosuspend noalloc Vec3.IsFinite(self): bool {
    return math.IsFinite(self.x) && math.IsFinite(self.y) && math.IsFinite(self.z)
}

/// The mirror direction of `self` about the unit normal `n`. O(1).
export nosuspend noalloc Vec3.Reflect(self, n: Vec3): Vec3 {
    return self.Sub(n.Scale(2.0 * self.Dot(n)))
}

/// Returns component 0, 1 or 2, or none outside that range. O(1).
export nosuspend noalloc Vec3.Axis(self, axis: int): ?f64 {
    if axis < 0 || axis > 2 {
        return none
    }
    return some(if axis == 0 { self.x } else if axis == 1 { self.y } else { self.z })
}

/// The componentwise minimum. O(1).
export nosuspend noalloc Vec3.Min(self, o: Vec3): Vec3 {
    return Vec3(x: Lesser(self.x, o.x), y: Lesser(self.y, o.y), z: Lesser(self.z, o.z))
}

/// The componentwise maximum. O(1).
export nosuspend noalloc Vec3.Max(self, o: Vec3): Vec3 {
    return Vec3(x: Greater(self.x, o.x), y: Greater(self.y, o.y), z: Greater(self.z, o.z))
}

/// Parametric line from `origin` along `dir`. Intersections accept non-unit directions.
export struct Ray {
    export origin: Vec3
    export dir: Vec3
}

/// The point at parameter `t`. For a unit direction t is signed distance. O(1).
export nosuspend noalloc Ray.At(&self, t: f64): Vec3 {
    step := self.dir.Scale(t)
    if step.IsFinite() {
        return self.origin.Add(step)
    }
    // A large step can still end at a finite point after translation.
    // Recompute only overflowing coordinates, keeping tiny steps intact.
    return V3(
        Coordinate(self.origin.x, self.dir.x, step.x, t),
        Coordinate(self.origin.y, self.dir.y, step.y, t),
        Coordinate(self.origin.z, self.dir.z, step.z, t),
    )
}

Coordinate(start: f64, direction: f64, step: f64, t: f64): f64 {
    if math.IsFinite(step) {
        return start + step
    }
    return 2.0 * (0.5 * start + 0.5 * direction * t)
}

/// Two unit vectors that with `n` form a right-handed orthonormal basis.
export struct Basis {
    export u: Vec3
    export v: Vec3
    export n: Vec3
}

/// Builds the basis around the unit normal `n` without a branch on its
/// direction (Duff et al., "Building an Orthonormal Basis, Revisited", JCGT
/// 2017). O(1).
export nosuspend noalloc Basis.Around(n: Vec3): Basis {
    sign := math.CopySign(1.0, n.z)
    a := -1.0 / (sign + n.z)
    b := n.x * n.y * a
    u := Vec3(x: 1.0 + sign * n.x * n.x * a, y: sign * b, z: -sign * n.x)
    v := Vec3(x: b, y: sign + n.y * n.y * a, z: -n.y)
    return Basis(u, v, n)
}

/// Rotation by degrees about +Y. A positive quarter turn maps +Z to +X.
/// Construct once when transforming many points. O(1).
export nosuspend noalloc Basis.Yaw(degrees: f64): Basis {
    rad := degrees * (math.Pi / 180.0)
    c := math.Cos(rad)
    s := math.Sin(rad)
    return Basis(u: V3(c, 0.0, -s), v: V3(0.0, 1.0, 0.0), n: V3(s, 0.0, c))
}

/// Turns local coordinates into world coordinates. O(1).
export nosuspend noalloc Basis.World(&self, l: Vec3): Vec3 {
    return self.u.Scale(l.x).Add(self.v.Scale(l.y)).Add(self.n.Scale(l.z))
}

/// Turns world coordinates into local coordinates, the inverse of World for
/// an orthonormal basis. O(1).
export nosuspend noalloc Basis.Local(&self, w: Vec3): Vec3 {
    return V3(self.u.Dot(w), self.v.Dot(w), self.n.Dot(w))
}

test "Geometry basis Around gives unit vectors at right angles" {
    for n in [V3(0.0, 0.0, 1.0), V3(0.0, 0.0, -1.0), V3(0.6, 0.0, 0.8), V3(0.0, 1.0, 0.0)] {
        b := Basis.Around(n)
        Assert(math.Abs(b.u.Dot(b.v)) < 1e-12)
        Assert(math.Abs(b.u.Dot(n)) < 1e-12)
        Assert(math.Abs(b.u.Len() - 1.0) < 1e-12)
    }
}

test "Geometry reflect mirrors a direction about a normal" {
    r := V3(1.0, -1.0, 0.0).Reflect(V3(0.0, 1.0, 0.0))
    Assert(r.x == 1.0 && r.y == 1.0 && r.z == 0.0)
}

test "Geometry unit direction survives an unrepresentable reciprocal" {
    n := V3(f64.FromBits(1), 0.0, 0.0).Unit()
    Assert(n.x == 1.0 && n.y == 0.0 && n.z == 0.0)
}

test "Geometry unit direction survives a length above the f64 range" {
    n := V3(1.6e308, 1.6e308, 0.0).Unit()
    Assert(math.Abs(n.Len() - 1.0) < 1e-15 && n.x == n.y && n.x > 0.0)
}
