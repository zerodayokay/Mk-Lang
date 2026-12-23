// Why: a face in space is cut, sorted and tested in a plane, and a projection
// that rounds makes its points cross.
// What: Axis, the choice of the coordinate to drop, and the view along it.
// How: dropping a coordinate is exact. The other two follow in the order x, y,
// z, x, so that a loop turns the same way as seen from the tip of the axis.

import std.derive
import std.math

/// One of the coordinate axes.
export enum Axis {
    X
    Y
    Z
}

gen derive.Eq(Axis)

/// The axis along which the magnitude of `normal` is largest, and the first of
/// equal ones. A face with this normal is seen along it with at least 0.57 of
/// its area. O(1), no allocation.
export nosuspend noalloc Axis.Of(normal: Vec3): Axis {
    x := math.Abs(normal.x)
    y := math.Abs(normal.y)
    z := math.Abs(normal.z)
    if x >= y && x >= z {
        return Axis.X
    }
    return if y >= z { Axis.Y } else { Axis.Z }
}

/// The point without the coordinate of this axis: (y, z), (z, x) or (x, y).
/// What turns counterclockwise seen from the tip of the axis does so in the
/// result. O(1), no allocation.
export nosuspend noalloc Axis.Flatten(self, p: Vec3): Vec2 {
    return match self {
        .X { V2(p.y, p.z) }
        .Y { V2(p.z, p.x) }
        .Z { V2(p.x, p.y) }
    }
}

/// The coordinate of `p` along this axis. O(1), no allocation.
export nosuspend noalloc Axis.Along(self, p: Vec3): f64 {
    return match self {
        .X { p.x }
        .Y { p.y }
        .Z { p.z }
    }
}

// The place of the axis among three numbers.
Axis.Index(self): int {
    return match self {
        .X { 0 }
        .Y { 1 }
        .Z { 2 }
    }
}

test "Geometry a normal is longest along the first of equal axes" {
    for (normal, want) in [
        (normal: V3(1.0, -1.0, 1.0), want: Axis.X),
        (normal: V3(0.5, -1.0, 1.0), want: Axis.Y),
        (normal: V3(0.5, 1.0, -1.5), want: Axis.Z),
        (normal: V3(0.0, 0.0, -0.1), want: Axis.Z),
    ] {
        Assert(Axis.Of(normal) == want)
    }
}

test "Geometry a turn seen from the tip of an axis stays counterclockwise" {
    [x, y, z] := [V3(1.0, 0.0, 0.0), V3(0.0, 1.0, 0.0), V3(0.0, 0.0, 1.0)]
    for (axis, b, c) in [
        (axis: Axis.X, b: y, c: z),
        (axis: Axis.Y, b: z, c: x),
        (axis: Axis.Z, b: x, c: y),
    ] {
        flat := [axis.Flatten(Splat(0.0)), axis.Flatten(b), axis.Flatten(c)]
        Assert(Orient2(flat[0], flat[1], flat[2]).Must() == Sign.Positive)
        Assert(Axis.Of(b.Cross(c)) == axis)
    }
}
