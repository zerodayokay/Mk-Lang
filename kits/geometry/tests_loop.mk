// Why: a normal that flips or drifts turns a face inside out.
// What: AreaVector of flat, dented, distant and bent loops, and loops without
// an area.
// How: areas known by hand in numbers that f64 holds exactly. TestGeometryExact
// checks the error bound on random loops.

// An arrowhead with a dent at its third point: a square of 4 by 4 less a
// triangle with base 4 and height 3.
Dented(at: Vec3): [5]Vec3 {
    return [
        at,
        at.Add(V3(4.0, 0.0, 0.0)),
        at.Add(V3(4.0, 4.0, 0.0)),
        at.Add(V3(2.0, 1.0, 0.0)),
        at.Add(V3(0.0, 4.0, 0.0)),
    ]
}

test "Geometry the area vector of a dented loop is its normal times its area" {
    Assert(Equal(AreaVector(&Dented(Splat(0.0))), V3(0.0, 0.0, 10.0)))
    p := Dented(Splat(0.0))
    // Any first point gives the same vector, the dent included.
    for i in 0..5 {
        turned := [p[i], p[(i + 1) % 5], p[(i + 2) % 5], p[(i + 3) % 5], p[(i + 4) % 5]]
        Assert(Equal(AreaVector(&turned), V3(0.0, 0.0, 10.0)))
    }
    back := AreaVector(&[p[4], p[3], p[2], p[1], p[0]])
    Assert(back.x == 0.0 && back.y == 0.0 && back.z == -10.0)
}

test "Geometry distance from the origin costs the area vector no precision" {
    far := V3(1e12, -3e12, 7e11)
    loop := Dented(far)
    Assert(Equal(AreaVector(&loop), V3(0.0, 0.0, 10.0)))
    // Cross products from the origin lose the area altogether.
    var sum := Splat(0.0)
    for i in 0..5 {
        sum = sum.Add(loop[i].Cross(loop[(i + 1) % 5]))
    }
    Assert(!(sum.Scale(0.5).Sub(V3(0.0, 0.0, 10.0)).Len() < 10.0))
}

test "Geometry the area vector of a bent quad is half the product of its diagonals" {
    quad := [Splat(0.0), V3(1.0, 0.0, 0.0), V3(1.0, 1.0, 1.0), V3(0.0, 1.0, 0.0)]
    Assert(Equal(AreaVector(&quad), V3(-0.5, -0.5, 1.0)))
    // Both ways to split it into triangles have the same sum.
    split := AreaVector(&[quad[0], quad[1], quad[2]]).Add(AreaVector(&[quad[0], quad[2], quad[3]]))
    other := AreaVector(&[quad[1], quad[2], quad[3]]).Add(AreaVector(&[quad[1], quad[3], quad[0]]))
    Assert(Equal(split, V3(-0.5, -0.5, 1.0)) && Equal(other, split))
}

test "Geometry loops without an area give zero" {
    a := V3(1.0, 2.0, 3.0)
    b := V3(-5.0, 0.5, 9.0)
    Assert(Equal(AreaVector(&[]), Splat(0.0)) && Equal(AreaVector(&[a]), Splat(0.0)))
    Assert(Equal(AreaVector(&[a, b]), Splat(0.0)) && Equal(AreaVector(&[a, b, a]), Splat(0.0)))
    line := AreaVector(&[a, a.Add(b), a.Add(b.Scale(2.0)), a.Add(b.Scale(-4.0))])
    Assert(line.Dot(line) == 0.0)
    figure := [Splat(0.0), V3(2.0, 2.0, 0.0), V3(2.0, 0.0, 0.0), V3(0.0, 2.0, 0.0)]
    Assert(AreaVector(&figure).Len() == 0.0) // the two halves turn opposite ways
}

const Triangle: Vec3 = AreaVector(&[Splat(0.0), V3(0.0, 3.0, 0.0), V3(0.0, 0.0, 5.0)])

test "Geometry area vectors work at compile time" {
    Assert(Equal(Triangle, V3(7.5, 0.0, 0.0)))
}
