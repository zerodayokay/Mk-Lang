// Why: orientations must compose and turn vectors without building a matrix
// at each call site.
// What: Quat, an f64 rotation in x, y, z, w order with angles in degrees, the
// turn and the basis that it stands for, and the way between two rotations.
// How: the matrix of a quaternion divided by its squared length, so rounding
// drift cancels and quarter turns about the coordinate axes stay exact.

import std.math

/// A rotation. The axis is (x, y, z) times the sine of half the angle, and w
/// is the cosine of half the angle. The identity is (0, 0, 0, 1).
export struct Quat {
    export x: f64
    export y: f64
    export z: f64
    export w: f64
}

/// Rotation by `degrees` about `axis`, counterclockwise when the axis points
/// at the viewer. A positive quarter turn about +Y maps +Z to +X. The axis may
/// have any length. Quarter turns about a coordinate axis of length one move
/// coordinates exactly, and so do their products. Returns none for a zero or
/// non-finite axis or a non-finite angle. O(1), no allocation.
export nosuspend noalloc Quat.Around(axis: Vec3, degrees: f64): ?Quat {
    u := axis.Unit()
    if !(u.Dot(u) > 0.0) || !math.IsFinite(degrees) {
        return none
    }
    half := HalfAngle(degrees)
    v := u.Scale(half.sin)
    return some(Quat(x: v.x, y: v.y, z: v.z, w: half.cos))
}

// Sine and cosine of half the angle, after taking off whole turns. Every step
// in degrees is exact, and above 45 the two functions trade places. The half
// of a quarter turn gets one value for both, so their squares cancel.
HalfAngle(degrees: f64): (sin: f64, cos: f64) {
    rest := math.Mod(degrees, 360.0)
    size := math.Abs(rest)
    backward := size > 180.0
    half := 0.5 * (if backward { 360.0 - size } else { size })
    sign := math.CopySign(1.0, if backward { -rest } else { rest })
    if half == 45.0 {
        root := math.Sqrt(0.5)
        return (sin: sign * root, cos: root)
    }
    if half < 45.0 {
        rad := half * (math.Pi / 180.0)
        return (sin: sign * math.Sin(rad), cos: math.Cos(rad))
    }
    rad := (90.0 - half) * (math.Pi / 180.0)
    return (sin: sign * math.Cos(rad), cos: math.Sin(rad))
}

/// Composes self * b for rotations. The right rotation acts first. The product
/// of unit quaternions has unit length up to rounding. O(1), no allocation.
export nosuspend noalloc Quat.Mul(self, b: Quat): Quat {
    return Quat(
        x: self.w * b.x + self.x * b.w + self.y * b.z - self.z * b.y,
        y: self.w * b.y - self.x * b.z + self.y * b.w + self.z * b.x,
        z: self.w * b.z + self.x * b.y - self.y * b.x + self.z * b.w,
        w: self.w * b.w - self.x * b.x - self.y * b.y - self.z * b.z,
    )
}

/// The opposite rotation, the inverse of a unit quaternion. O(1), no allocation.
export nosuspend noalloc Quat.Conjugate(self): Quat {
    return Quat(x: -self.x, y: -self.y, z: -self.z, w: self.w)
}

/// Scales any nonzero finite quaternion to length one. Returns none for zero
/// or a non-finite component. O(1), no allocation.
export nosuspend noalloc Quat.Unit(self): ?Quat {
    q := self.Level()
    n := math.Sqrt(q.x * q.x + q.y * q.y + q.z * q.z + q.w * q.w)
    if !(n > 0.0 && math.IsFinite(n)) {
        return none
    }
    return some(Quat(x: q.x / n, y: q.y / n, z: q.z / n, w: q.w / n))
}

/// Turns `v`. A nonzero finite quaternion of any length acts as its unit.
/// Zero or a non-finite component gives NaN. Build an Affine once when
/// transforming many vectors. O(1), no allocation.
export nosuspend noalloc Quat.Rotate(self, v: Vec3): Vec3 {
    s := Scaled(v)
    return Shift(self.Axes().World(s.part), s.exp)
}

/// The rotation as one turn, for Around to make again: an axis of length one
/// and degrees from 0 to 180. A nonzero finite quaternion of any length acts
/// as its unit, and q and -q give the same. A rotation that turns nothing has
/// a zero axis and 0 degrees. A half turn has two axes and gets the one whose
/// first coordinate that is not zero is positive. Returns none for zero or a
/// non-finite component. O(1), no allocation.
export nosuspend noalloc Quat.Turn(self): ?(axis: Vec3, degrees: f64) {
    q := self.Unit() else return none
    v := V3(q.x, q.y, q.z)
    first := if v.x != 0.0 { v.x } else if v.y != 0.0 { v.y } else { v.z }
    backward := q.w < 0.0 || q.w == 0.0 && first < 0.0
    half := math.Atan2(v.Len(), math.Abs(q.w))
    return some((
        axis: v.Unit().Scale(if backward { -1.0 } else { 1.0 }),
        degrees: 2.0 * half * (180.0 / math.Pi),
    ))
}

/// Spherical interpolation: the rotation after the share `t` of the shortest
/// turn from self to `to`, at an even speed. Up to rounding 0 gives self and 1
/// gives `to`, and a share beyond them goes on about the same axis. When both
/// are half a turn apart the axis is that of Turn. The rotation does not
/// depend on the signs and lengths of the quaternions, and the result has
/// length one. For shares from 0 to 1 its sign follows that of self without a
/// jump, and beyond them it is not specified. Returns none when one of them
/// has no Unit or the angle is not finite. O(1), no allocation.
export nosuspend noalloc Quat.Slerp(self, to: Quat, t: f64): ?Quat {
    from := self.Unit() else return none
    end := to.Unit() else return none
    turn := end.Mul(from.Conjugate()).Turn() else return none
    degrees := turn.degrees * t
    if !math.IsFinite(degrees) {
        return none
    }
    // Without an axis both are the same rotation.
    step := Quat.Around(turn.axis, degrees) else return some(from)
    return step.Mul(from).Unit()
}

// How far a basis may be from right angles, lengths of one and a right hand.
const BasisSlack: f64 = 1e-6

/// The rotation that sends +X to u, +Y to v and +Z to n, so its Rotate does
/// what World does. Its sign is not specified. Returns none unless the three
/// have length one, stand at right angles and are right-handed, each to within
/// 1e-6. O(1), no allocation.
export nosuspend noalloc Basis.Rotation(&self): ?Quat {
    [u, v, n] := [self.u, self.v, self.n]
    level := math.Abs(u.Len() - 1.0) <= BasisSlack && math.Abs(v.Len() - 1.0) <= BasisSlack
    if !(level && math.Abs(u.Dot(v)) <= BasisSlack && u.Cross(v).Sub(n).Len() <= BasisSlack) {
        return none
    }
    // Four times one component times all four. The largest one loses nothing
    // (Shepperd, "Quaternion from Rotation Matrix", 1978).
    trace := u.x + v.y + n.z
    most := Greater(Greater(u.x, v.y), n.z)
    q := if trace >= most {
        Quat(x: v.z - n.y, y: n.x - u.z, z: u.y - v.x, w: 1.0 + trace)
    } else if u.x == most {
        Quat(x: 1.0 + u.x - v.y - n.z, y: u.y + v.x, z: u.z + n.x, w: v.z - n.y)
    } else if v.y == most {
        Quat(x: u.y + v.x, y: 1.0 - u.x + v.y - n.z, z: v.z + n.y, w: n.x - u.z)
    } else {
        Quat(x: u.z + n.x, y: v.z + n.y, z: 1.0 - u.x - v.y + n.z, w: u.y - v.x)
    }
    return q.Unit()
}

// A power of two times the quaternion, with squares inside the f64 range.
Quat.Level(self): Quat {
    exp := -Exponent(Greater(
        Greater(math.Abs(self.x), math.Abs(self.y)),
        Greater(math.Abs(self.z), math.Abs(self.w)),
    ))
    return Quat(
        x: Adjust(self.x, exp),
        y: Adjust(self.y, exp),
        z: Adjust(self.z, exp),
        w: Adjust(self.w, exp),
    )
}

// Where the rotation sends +X, +Y and +Z, the columns of its matrix.
Quat.Axes(self): Basis {
    Quat(x, y, z, w) := self.Level()
    n := x * x + y * y + z * z + w * w
    return Basis(
        u: V3(
            (w * w + x * x - y * y - z * z) / n,
            2.0 * (x * y + w * z) / n,
            2.0 * (x * z - w * y) / n,
        ),
        v: V3(
            2.0 * (x * y - w * z) / n,
            (w * w - x * x + y * y - z * z) / n,
            2.0 * (y * z + w * x) / n,
        ),
        n: V3(
            2.0 * (x * z + w * y) / n,
            2.0 * (y * z - w * x) / n,
            (w * w - x * x - y * y + z * z) / n,
        ),
    )
}
