// Why: a cut is sound only if one place is one point however it was found.
// What: points and planes with coordinates known by hand, places no f64 holds,
// one place found in several ways, and inputs without an answer.
// How: small whole numbers and halves of units in the last place.
// TestGeometryPoints compares random constructions with exact fractions.

import std.math

Exactly(a: &Arena, x: f64, y: f64, z: f64): OutOfMemory!Point from a {
    return (try Point.At(a, V3(x, y, z))).Must()
}

IsNear(p: &Point, x: f64, y: f64, z: f64): bool {
    q := p.Near()
    return q.x == x && q.y == y && q.z == z
}

test "Geometry an exact point keeps every finite f64" (sys: &System) {
    a := sys.arena
    for p in [
        V3(1.0, -2.0, 0.0),
        V3(0.1, 1e300, -1e-300),
        V3(Tiny, -Huge, 3.0),
        V3(Tiny, 0.0, -Tiny),
        Splat(0.0),
    ] {
        q := (try Point.At(a, p)).Must()
        Assert(IsNear(&q, p.x, p.y, p.z) && try q.IsAt(a, &q))
    }
    // A zero has one form.
    Assert((try Exactly(a, -0.0, 1.0, -0.0)).Near().x.Bits() == 0)
    for bad in [math.Nan, math.Inf, -math.Inf] {
        Assert((try Point.At(a, V3(0.0, bad, 1.0))).IsNone())
    }
}

test "Geometry an edge meets a plane at the exact fraction" (sys: &System) {
    a := sys.arena
    corners := [
        try Exactly(a, 3.0, 0.0, 0.0),
        try Exactly(a, 0.0, 3.0, 0.0),
        try Exactly(a, 0.0, 0.0, 3.0),
    ]
    plane := (try Plane.Through(a, &corners[0], &corners[1], &corners[2])).Must()
    o := try Exactly(a, 0.0, 0.0, 0.0)
    // The plane x + y + z = 3 meets the line along (1, 2, 4) at 3/7, 6/7 and 12/7.
    far := try Exactly(a, 1.0, 2.0, 4.0)
    p := (try plane.Cut(a, &o, &far)).Must()
    Assert(IsNear(&p, 3.0 / 7.0, 6.0 / 7.0, 12.0 / 7.0))
    // Its nearest f64 place is another one.
    q := p.Near()
    Assert(!try p.IsAt(a, &try Exactly(a, q.x, q.y, q.z)))
    // From the other end, from beyond both ends and through a cut point.
    Assert(try p.IsAt(a, &(try plane.Cut(a, &far, &o)).Must()))
    beyond := try Exactly(a, 2.0, 4.0, 8.0)
    Assert(try p.IsAt(a, &(try plane.Cut(a, &far, &beyond)).Must()))
}

test "Geometry an edge along a plane and planes without one place have no cut" (sys: &System) {
    a := sys.arena
    o := try Exactly(a, 0.0, 0.0, 0.0)
    x := try Exactly(a, 1.0, 0.0, 0.0)
    y := try Exactly(a, 0.0, 1.0, 0.0)
    z := try Exactly(a, 0.0, 0.0, 1.0)
    floor := (try Plane.Through(a, &o, &x, &y)).Must()
    lid := (try Plane.Through(
        a,
        &z,
        &try Exactly(a, 1.0, 0.0, 1.0),
        &try Exactly(a, 0.0, 1.0, 1.0),
    )).Must()
    wall := (try Plane.Through(a, &o, &x, &z)).Must()
    Assert((try floor.Cut(a, &x, &y)).IsNone() && (try lid.Cut(a, &x, &y)).IsNone())
    Assert((try floor.Cut(a, &z, &z)).IsNone())
    Assert((try floor.Meet(a, &lid, &wall)).IsNone() && (try floor.Meet(a, &wall, &wall)).IsNone())
    Assert((try Plane.Through(a, &o, &x, &try Exactly(a, 7.0, 0.0, 0.0))).IsNone())
    Assert((try Plane.Through(a, &x, &x, &y)).IsNone())
    Assert((try Plane.Along(a, Axis.Z, &o, &z)).IsNone())
}

test "Geometry one place found in four ways is one point" (sys: &System) {
    a := sys.arena
    // Lines and planes through (1/3, 1/3, 1/3) and through corners at tenths.
    o := try Exactly(a, 0.0, 0.0, 0.0)
    e := try Exactly(a, 0.1, 0.1, 0.1)
    [x, y, z] := [
        try Exactly(a, 1.0, 0.0, 0.0),
        try Exactly(a, 0.0, 1.0, 0.0),
        try Exactly(a, 0.0, 0.0, 1.0),
    ]
    lid := (try Plane.Through(a, &x, &y, &z)).Must()
    p := (try lid.Cut(a, &o, &e)).Must()
    third := 1.0 / 3.0
    Assert(IsNear(&p, third, third, third))
    [upright, steep] := [
        (try Plane.Through(a, &o, &z, &e)).Must(),
        (try Plane.Through(a, &o, &x, &e)).Must(),
    ]
    q := (try lid.Meet(a, &upright, &steep)).Must()
    r := (try steep.Meet(a, &lid, &upright)).Must()
    // Two medians of the triangle, seen from above.
    middle := try Exactly(a, 0.5, 0.0, 0.5)
    other := try Exactly(a, 0.0, 0.5, 0.5)
    across := (try Plane.Along(a, Axis.Z, &x, &other)).Must()
    s := (try across.Cut(a, &y, &middle)).Must()
    for point in [&q, &r, &s] {
        Assert(try p.IsAt(a, point))
        Assert(IsNear(point, third, third, third))
        for axis in [Axis.X, Axis.Y, Axis.Z] {
            Assert((try p.Compare(a, point, axis)) == Sign.Zero)
        }
    }
    Assert(!try p.IsAt(a, &try Exactly(a, third, third, third)))
}

test "Geometry the order of points is that of the places and not of their f64" (sys: &System) {
    a := sys.arena
    // 1/3 is above its nearest f64 and 2/3 as well.
    zero := try Exactly(a, 0.0, 0.0, 0.0)
    way := try Exactly(a, 3.0, 6.0, -3.0)
    ones := [
        try Exactly(a, 1.0, 0.0, 0.0),
        try Exactly(a, 1.0, 1.0, 0.0),
        try Exactly(a, 1.0, 0.0, 1.0),
    ]
    level := (try Plane.Through(a, &ones[0], &ones[1], &ones[2])).Must()
    nine := try Exactly(a, 9.0, 18.0, -9.0)
    p := (try level.Cut(a, &zero, &nine)).Must()
    Assert(IsNear(&p, 1.0, 2.0, -1.0) && try p.IsAt(a, &(try level.Cut(a, &zero, &way)).Must()))
    lid := (try Plane.Through(
        a,
        &try Exactly(a, 1.0, 0.0, 0.0),
        &try Exactly(a, 0.0, 1.0, 0.0),
        &try Exactly(a, 0.0, 0.0, 1.0),
    )).Must()
    q := (try lid.Cut(a, &zero, &try Exactly(a, 1.0, 1.0, 1.0))).Must()
    near := q.Near()
    held := try Exactly(a, near.x, near.y, near.z)
    above := try Exactly(a, Beyond(near.x), near.y, near.z)
    Assert((try q.Compare(a, &held, Axis.X)) == Sign.Positive)
    Assert((try held.Compare(a, &q, Axis.Y)) == Sign.Negative)
    Assert((try q.Compare(a, &above, Axis.X)) == Sign.Negative)
    Assert((try p.Compare(a, &q, Axis.Z)) == Sign.Negative)
}

test "Geometry a place beyond f64 is infinite and still has an order" (sys: &System) {
    a := sys.arena
    floor := (try Plane.Through(
        a,
        &try Exactly(a, 0.0, 0.0, 0.0),
        &try Exactly(a, 1.0, 0.0, 0.0),
        &try Exactly(a, 0.0, 1.0, 0.0),
    )).Must()
    // The lines fall by one least f64 on their way of Huge.
    from := try Exactly(a, 0.0, 0.0, 3.0 * Tiny)
    p := (try floor.Cut(a, &from, &try Exactly(a, Huge, 0.0, 2.0 * Tiny))).Must()
    q := (try floor.Cut(
        a,
        &try Exactly(a, 0.0, 0.0, 4.0 * Tiny),
        &try Exactly(a, Huge, 0.0, 3.0 * Tiny),
    )).Must()
    Assert(IsNear(&p, math.Inf, 0.0, 0.0) && IsNear(&q, math.Inf, 0.0, 0.0))
    Assert((try q.Compare(a, &p, Axis.X)) == Sign.Positive && !try p.IsAt(a, &q))
}
