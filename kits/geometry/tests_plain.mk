// Why: a caller that leaves the guarded transform must not get other points.
// What: PointPlain against Point inside its stated range, at the ends of that
// range and beyond it.
// How: compare the bits of every coordinate. Random values take their exponent
// from the whole range, so subnormal products and cancelled sums occur.

import std.math

// The stated limits for coefficients and coordinates, and for translations.
const MostFactor: f64 = 1e153
const MostShift: f64 = 1e307

Bits(v: Vec3): [3]u64 {
    return [v.x.Bits(), v.y.Bits(), v.z.Bits()]
}

SameBits(a: Vec3, b: Vec3): bool {
    p := Bits(a)
    q := Bits(b)
    return p[0] == q[0] && p[1] == q[1] && p[2] == q[2]
}

// A finite number of any exponent and sign, at most `limit` in size.
Within(rng: mut math.Rng, limit: f64): f64 {
    x := f64.FromBits(rng.U64())
    if math.Abs(x) <= limit {
        return x
    }
    // One in four at the limit itself, the rest anywhere near it.
    return if rng.Below(4) == 0 { limit } else { -limit * rng.Float() }
}

test "Geometry a plain point has the bits of a guarded one inside its range" {
    var rng := math.Rng.New(153)
    for round in 0..20000 {
        // Half of the rounds use sizes that a scene has.
        size := if round % 2 == 0 { MostFactor } else { 1e4 }
        var m := Affine.Identity()
        for i in 0..12 {
            m.m[i] = Within(mut rng, if i % 4 == 3 && round % 2 == 0 { MostShift } else { size })
        }
        p := V3(Within(mut rng, size), Within(mut rng, size), Within(mut rng, size))
        plain := m.PointPlain(p)
        Assert(plain.IsFinite() && SameBits(plain, m.Point(p)))
    }
}

test "Geometry a plain point stays finite at the ends of its range" {
    for sign in [1.0, -1.0] {
        var m := Affine(m: [MostFactor; 12])
        for r in 0..3 {
            m.m[4 * r + 3] = sign * MostShift
        }
        plain := m.PointPlain(Splat(sign * MostFactor))
        Assert(plain.IsFinite() && SameBits(plain, m.Point(Splat(sign * MostFactor))))
        Assert(sign * plain.x > 1.2e307)
    }
}

test "Geometry a finite plain coordinate is right even beyond the range" {
    var rng := math.Rng.New(307)
    var finite := 0
    var lost := 0
    for _ in 0..20000 {
        var m := Affine.Identity()
        for i in 0..12 {
            m.m[i] = Within(mut rng, 1e200)
        }
        p := V3(Within(mut rng, 1e200), Within(mut rng, 1e200), Within(mut rng, 1e200))
        plain := m.PointPlain(p)
        guarded := m.Point(p)
        for axis in 0..3 {
            a := plain.Axis(axis).Must()
            b := guarded.Axis(axis).Must()
            if math.IsFinite(a) {
                Assert(a.Bits() == b.Bits())
                finite += 1
            } else {
                lost += 1
            }
        }
    }
    Assert(finite > 10000 && lost > 10000)
    // Two products of 1e310 cancel. Only the guard finds what remains.
    m := Affine(m: [1e155, -1e155, 0.0, 7.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0])
    p := V3(1e155, 1e155, 2.0)
    Assert(m.Point(p).x == 7.0 && !m.PointPlain(p).IsFinite())
    Assert(m.PointPlain(p).y == 1e155 && m.PointPlain(p).z == 2.0)
}
