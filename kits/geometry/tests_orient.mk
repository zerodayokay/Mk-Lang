// Why: callers join answers about different points, so the sides have to agree
// for every input and every order of the points.
// What: the sign conventions, points one rounding step off a line, a plane or a
// circle, the ends of the f64 range, swapped and rotated points, repeated
// points, coordinates that are not finite, and use at compile time.
// How: signs known by hand. A million random rows against integer arithmetic
// are in TestGeometryOrient.

import std.math

const Tiny: f64 = f64.FromBits(1)
const Huge: f64 = f64.FromBits(0x7FEF_FFFF_FFFF_FFFF)

// The next f64 away from zero.
Beyond(x: f64): f64 {
    return f64.FromBits(x.Bits() + 1)
}

Line(p: [3]Vec2): Sign {
    return Orient2(p[0], p[1], p[2]).Must()
}

Side(p: [4]Vec3): Sign {
    return Orient3(p[0], p[1], p[2], p[3]).Must()
}

Circle(p: [4]Vec2): Sign {
    return InCircle(p[0], p[1], p[2], p[3]).Must()
}

test "Geometry a point left of a line, above a plane or inside a circle is positive" {
    o := V2(0.0, 0.0)
    x := V2(1.0, 0.0)
    y := V2(0.0, 1.0)
    Assert(Line([o, x, y]) == Sign.Positive)
    Assert(Line([o, x, V2(5.0, 0.0)]) == Sign.Zero)
    Assert(Line([o, x, V2(5.0, -1.0)]) == Sign.Negative)
    // The unit square has its corners on one circle.
    Assert(Circle([o, x, y, V2(0.5, 0.5)]) == Sign.Positive)
    Assert(Circle([o, x, y, V2(1.0, 1.0)]) == Sign.Zero)
    Assert(Circle([o, x, y, V2(1.0, 1.5)]) == Sign.Negative)
    // Through three points on a line, the circle is the line.
    Assert(Circle([o, x, V2(2.0, 0.0), V2(9.0, 1.0)]) == Sign.Positive)
    floor := [Splat(0.0), V3(1.0, 0.0, 0.0), V3(0.0, 1.0, 0.0)]
    for z, want in [Sign.Zero, Sign.Positive] {
        top := V3(3.0, 7.0, Cast[f64](z))
        Assert(Side([floor[0], floor[1], floor[2], top]) == want)
        Assert(Side([floor[0], floor[2], floor[1], top]) == want.Flip())
        normal := floor[1].Sub(floor[0]).Cross(floor[2].Sub(floor[0]))
        Assert(normal.Dot(top.Sub(floor[0])) == Cast[f64](z))
    }
}

test "Geometry the smallest step off a line, a plane or a circle has a side" {
    // The diagonal, at every scale. Products of the small ones underflow, those
    // of the large ones overflow.
    for exp in [-1070, -600, -520, -30, 0, 400, 520, 1020] {
        k := math.LdExp(1.0, exp)
        a := V2(-3.0 * k, -3.0 * k)
        b := V2(7.0 * k, 7.0 * k)
        Assert(Line([a, b, V2(k, k)]) == Sign.Zero)
        Assert(Line([a, b, V2(k, Beyond(k))]) == Sign.Positive)
        Assert(Line([a, b, V2(Beyond(k), k)]) == Sign.Negative)
        // The plane x + y + z = 6 k, with a normal that points up.
        base := [V3(6.0 * k, 0.0, 0.0), V3(0.0, 6.0 * k, 0.0), V3(0.0, 0.0, 6.0 * k)]
        Assert(Side([base[0], base[1], base[2], V3(k, 2.0 * k, 3.0 * k)]) == Sign.Zero)
        Assert(Side([base[0], base[1], base[2], V3(k, 2.0 * k, Beyond(3.0 * k))]) == Sign.Positive)
        // Whole points on the circle around zero with radius 5 k.
        ring := [V2(5.0 * k, 0.0), V2(-3.0 * k, 4.0 * k), V2(-4.0 * k, -3.0 * k)]
        Assert(Circle([ring[0], ring[1], ring[2], V2(3.0 * k, -4.0 * k)]) == Sign.Zero)
        Assert(Circle([ring[0], ring[1], ring[2], V2(3.0 * k, -Beyond(4.0 * k))]) == Sign.Negative)
    }
    Assert(Line([V2(-Huge, -Huge), V2(Huge, Huge), V2(Tiny, 2.0 * Tiny)]) == Sign.Positive)
    Assert(Line([V2(-Huge, -Huge), V2(Huge, Huge), V2(-0.0, 0.0)]) == Sign.Zero)
    flat := [V3(-Huge, -Huge, 0.0), V3(Huge, -Huge, 0.0), V3(Huge, Huge, 0.0)]
    Assert(Side([flat[0], flat[1], flat[2], V3(1.0, 1.0, Tiny)]) == Sign.Positive)
    Assert(Side([flat[0], flat[1], flat[2], V3(1.0, 1.0, -Tiny)]) == Sign.Negative)
    wide := [V2(Huge, -Huge), V2(Huge, Huge), V2(-Huge, Huge)]
    Assert(Circle([wide[0], wide[1], wide[2], V2(-Huge, -Huge)]) == Sign.Zero)
    Assert(Circle([wide[0], wide[1], wide[2], V2(-Tiny, Tiny)]) == Sign.Positive)
}

// Every exchange of two points must flip the sign and every rotation of three
// must keep it.
CheckOrders2(p: [4]Vec2) {
    line := Line([p[0], p[1], p[2]])
    circle := Circle(p)
    Assert(Line([p[1], p[2], p[0]]) == line && Line([p[2], p[0], p[1]]) == line)
    Assert(Circle([p[1], p[2], p[0], p[3]]) == circle && Circle([p[0], p[2], p[3], p[1]]) == circle)
    for i in 0..3 {
        for j in i + 1..4 {
            var q := p
            Swap2(mut q, i, j)
            Assert(Circle(q) == circle.Flip())
            if j < 3 {
                Assert(Line([q[0], q[1], q[2]]) == line.Flip())
            }
        }
    }
}

Swap2(p: mut [4]Vec2, i: int, j: int) {
    kept := p[i]
    p[i] = p[j]
    p[j] = kept
}

CheckOrders3(p: [4]Vec3) {
    side := Side(p)
    Assert(Side([p[1], p[2], p[0], p[3]]) == side && Side([p[0], p[2], p[3], p[1]]) == side)
    for i in 0..3 {
        for j in i + 1..4 {
            var q := p
            q[i] = p[j]
            q[j] = p[i]
            Assert(Side(q) == side.Flip())
        }
    }
}

test "Geometry swapped points flip every sign and rotated points keep it" {
    var rng := math.Rng.New(1997)
    ends := [0.0, -0.0, Tiny, -Tiny, 1.0, Beyond(1.0), 0.1, Huge, -Huge]
    for round in 0..600 {
        var c: [12]f64 = [0.0; 12]
        slope := rng.Float()
        for i in 0..12 {
            c[i] = match round % 3 {
                0 { ends[rng.Below(9)] }
                1 { f64.FromBits(rng.U64() & 0xBFFF_FFFF_FFFF_FFFF) } // below 2 in size
                _ { if i % 3 == 0 { rng.Float() } else { slope * c[i - i % 3] + 0.1 } }
            }
        }
        CheckOrders2([V2(c[0], c[1]), V2(c[3], c[4]), V2(c[6], c[7]), V2(c[9], c[10])])
        CheckOrders3([
            V3(c[0], c[1], c[2]),
            V3(c[3], c[4], c[5]),
            V3(c[6], c[7], c[8]),
            V3(c[9], c[10], c[11]),
        ])
    }
}

test "Geometry repeated points have no side and non-finite ones no sign" {
    a := V2(0.1, 0.7)
    b := V2(-Huge, 0.3)
    c := V2(Tiny, 1e200)
    Assert(Line([a, a, b]) == Sign.Zero && Line([a, b, a]) == Sign.Zero)
    Assert(Circle([a, b, c, a]) == Sign.Zero && Circle([a, b, b, c]) == Sign.Zero)
    p := V3(0.1, 0.7, Huge)
    q := V3(-Huge, 0.3, Tiny)
    Assert(Side([p, q, V3(1.0, 2.0, 3.0), q]) == Sign.Zero)
    Assert(Side([p, p, V3(1.0, 2.0, 3.0), q]) == Sign.Zero)
    for bad in [math.Nan, math.Inf, -math.Inf] {
        for i in 0..4 {
            var flat := [a, b, c, V2(2.0, 3.0)]
            flat[i] = if i % 2 == 0 { V2(bad, 0.0) } else { V2(0.0, bad) }
            Assert(InCircle(flat[0], flat[1], flat[2], flat[3]).IsNone())
            Assert(i == 3 || Orient2(flat[0], flat[1], flat[2]).IsNone())
            var solid := [p, q, V3(1.0, 2.0, 3.0), Splat(0.0)]
            solid[i] = V3(0.0, if i % 2 == 0 { bad } else { 1.0 }, bad)
            Assert(Orient3(solid[0], solid[1], solid[2], solid[3]).IsNone())
        }
    }
}

// The estimate cannot decide any of these. The two products of Bent agree in
// their first 15 digits, and those of Lifted underflow.
const Straight: ?Sign = Orient2(V2(0.1, 0.1), V2(0.7, 0.7), V2(0.3, 0.3))
const Bent: ?Sign = Orient2(V2(0.5, 0.5), V2(12.0, 12.0), V2(24.0, 24.000000000000004))
const Lifted: ?Sign = Orient3(
    Splat(0.0),
    V3(Tiny, 0.0, 0.0),
    V3(0.0, Tiny, 0.0),
    V3(0.0, 0.0, Tiny),
)

test "Geometry predicates give the same signs at compile time" {
    Assert(Straight.Must() == Sign.Zero && Bent.Must() == Sign.Positive)
    Assert(Lifted.Must() == Sign.Positive)
    a := V2(0.5, 0.5)
    b := V2(12.0, 12.0)
    c := V2(24.0, 24.000000000000004)
    size := math.Abs((a.x - c.x) * (b.y - c.y)) + math.Abs((a.y - c.y) * (b.x - c.x))
    det := (a.x - c.x) * (b.y - c.y) - (a.y - c.y) * (b.x - c.x)
    Assert(Clear(det, LineShare * size + Floor).IsNone())
}
