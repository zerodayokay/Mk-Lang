// Why: an answer for the rounded copy of a place contradicts the answers for its
// neighbours.
// What: the sides of points on and one rounding beside a plane, turns of points on
// one line, and both for places beyond the range of f64.
// How: small whole numbers whose fractions no f64 holds. TestGeometryPoints
// compares random points with exact fractions.

test "Geometry a point made on a plane is on it and its f64 copy is not" (sys: &System) {
    a := sys.arena
    corners := [
        try Exactly(a, 3.0, 0.0, 0.0),
        try Exactly(a, 0.0, 3.0, 0.0),
        try Exactly(a, 0.0, 0.0, 3.0),
    ]
    plane := (try Plane.Through(a, &corners[0], &corners[1], &corners[2])).Must()
    back := (try Plane.Through(a, &corners[0], &corners[2], &corners[1])).Must()
    o := try Exactly(a, 0.0, 0.0, 0.0)
    far := try Exactly(a, 1.0, 2.0, 4.0)
    p := (try plane.Cut(a, &o, &far)).Must()
    Assert((try plane.Side(a, &p)) == Sign.Zero && (try back.Side(a, &p)) == Sign.Zero)
    Assert((try plane.Side(a, &o)) == Sign.Negative && (try plane.Side(a, &far)) == Sign.Positive)
    Assert((try back.Side(a, &o)) == Sign.Positive && (try back.Side(a, &far)) == Sign.Negative)
    // 3/7 + 6/7 + 12/7 is 3 and the sum of the nearest f64 is 3 * 2^-54 less.
    q := p.Near()
    rounded := try Exactly(a, q.x, q.y, q.z)
    Assert((try plane.Side(a, &rounded)) == Sign.Negative)
    Assert((try back.Side(a, &rounded)) == Sign.Positive)
}

test "Geometry points turn as they do in exact numbers" (sys: &System) {
    a := sys.arena
    o := try Exactly(a, 0.0, 0.0, 0.0)
    lid := (try Plane.Through(
        a,
        &try Exactly(a, 1.0, 0.0, 0.0),
        &try Exactly(a, 0.0, 1.0, 0.0),
        &try Exactly(a, 0.0, 0.0, 1.0),
    )).Must()
    far := try Exactly(a, 3.0, 5.0, 7.0)
    p := (try lid.Cut(a, &o, &far)).Must()
    near := p.Near()
    held := try Exactly(a, near.x, near.y, near.z)
    var bent := 0
    for axis in [Axis.X, Axis.Y, Axis.Z] {
        Assert((try axis.Turn(a, &o, &p, &far)) == Sign.Zero)
        turn := try axis.Turn(a, &o, &held, &far)
        Assert((try axis.Turn(a, &held, &far, &o)) == turn)
        Assert((try axis.Turn(a, &far, &held, &o)) == turn.Flip())
        flat := [axis.Flatten(o.Near()), axis.Flatten(near), axis.Flatten(far.Near())]
        Assert(turn == Orient2(flat[0], flat[1], flat[2]).Must())
        bent += if turn != Sign.Zero { 1 } else { 0 }
        // Along is the plane that this turn asks about.
        upright := (try Plane.Along(a, axis, &o, &far)).Must()
        Assert((try upright.Side(a, &held)) == (try axis.Turn(a, &o, &far, &held)))
        side := try Exactly(a, 5.0, 1.0, 2.0)
        Assert((try upright.Side(a, &side)) == (try axis.Turn(a, &o, &far, &side)))
    }
    Assert(bent > 0)
}

test "Geometry places beyond f64 have sides and turns" (sys: &System) {
    a := sys.arena
    floor := (try Plane.Through(
        a,
        &try Exactly(a, 0.0, 0.0, 0.0),
        &try Exactly(a, 1.0, 0.0, 0.0),
        &try Exactly(a, 0.0, 1.0, 0.0),
    )).Must()
    from := try Exactly(a, 0.0, 0.0, 3.0 * Tiny)
    p := (try floor.Cut(a, &from, &try Exactly(a, Huge, 0.0, 2.0 * Tiny))).Must()
    aside := try Exactly(a, Huge, 1.0, 0.0)
    Assert((try floor.Side(a, &p)) == Sign.Zero && (try floor.Side(a, &from)) == Sign.Positive)
    Assert((try Axis.Z.Turn(a, &from, &p, &aside)) == Sign.Positive)
    Assert((try Axis.Z.Turn(a, &p, &from, &aside)) == Sign.Negative)
    Assert((try Axis.Z.Turn(a, &p, &p, &aside)) == Sign.Zero)
}
