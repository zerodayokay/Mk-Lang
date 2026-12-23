// Why: a wrong sign or order still turns objects, only the wrong way.
// What: handedness, composition, exact quarter turns and extreme lengths.
// How: turns worked out by hand on a vector with three distinct components,
// then the same angles through Basis.Yaw and the raster matrices.

import std.math
import raster

Equal(a: Vec3, b: Vec3): bool {
    return a.x == b.x && a.y == b.y && a.z == b.z
}

test "Geometry quarter turns move coordinates exactly" {
    v := V3(1.0, 2.0, 3.0)
    x := V3(1.0, 0.0, 0.0)
    y := V3(0.0, 1.0, 0.0)
    z := V3(0.0, 0.0, 1.0)
    Assert(Equal(Quat.Around(x, 90.0).Must().Rotate(v), V3(1.0, -3.0, 2.0)))
    Assert(Equal(Quat.Around(y, 90.0).Must().Rotate(v), V3(3.0, 2.0, -1.0)))
    Assert(Equal(Quat.Around(z, 90.0).Must().Rotate(v), V3(-2.0, 1.0, 3.0)))
    Assert(Equal(Quat.Around(y, 180.0).Must().Rotate(v), V3(-1.0, 2.0, -3.0)))
    Assert(Equal(Quat.Around(y, -180.0).Must().Rotate(v), V3(-1.0, 2.0, -3.0)))
    whole := math.LdExp(360.0, 40)
    for degrees in [-90.0, 270.0, -450.0, whole + 270.0, -90.0 - whole] {
        Assert(Equal(Quat.Around(y, degrees).Must().Rotate(v), V3(-3.0, 2.0, 1.0)))
    }
    for degrees in [0.0, 360.0, -720.0, whole] {
        Assert(Equal(Quat.Around(x, degrees).Must().Rotate(v), v))
    }
}

test "Geometry products of quarter turns stay exact and apply the right one first" {
    v := V3(1.0, 2.0, 3.0)
    turns := [
        Quat(x: 0.0, y: 0.0, z: 0.0, w: 1.0),
        Quat.Around(V3(1.0, 0.0, 0.0), 90.0).Must(),
        Quat.Around(V3(0.0, 1.0, 0.0), 90.0).Must(),
        Quat.Around(V3(0.0, 0.0, 1.0), 90.0).Must(),
    ]
    for a in turns {
        for b in turns {
            for c in turns {
                q := a.Mul(b).Mul(c)
                Assert(Equal(q.Rotate(v), a.Rotate(b.Rotate(c.Rotate(v)))))
                Assert(Equal(q.Conjugate().Rotate(q.Rotate(v)), v))
            }
        }
    }
    // About X the vector becomes (1, -3, 2), then about Y (2, -3, -1).
    Assert(Equal(turns[2].Mul(turns[1]).Rotate(v), V3(2.0, -3.0, -1.0)))
}

test "Geometry rotations agree with the yaw basis and the raster matrices" {
    v := V3(1.0, 2.0, 3.0)
    f := raster.V3(1.0, 2.0, 3.0)
    for degrees in [-170.0, -30.0, 10.0, 45.0, 90.0, 100.0, 200.0, 1000.0] {
        yaw := Quat.Around(V3(0.0, 5.0, 0.0), degrees).Must().Rotate(v)
        Assert(yaw.Sub(Basis.Yaw(degrees).World(v)).Len() < 1e-13)
        turns := [
            (axis: V3(1.0, 0.0, 0.0), m: raster.RotateX(Cast[f32](degrees))),
            (axis: V3(0.0, 1.0, 0.0), m: raster.RotateY(Cast[f32](degrees))),
            (axis: V3(0.0, 0.0, 1.0), m: raster.RotateZ(Cast[f32](degrees))),
        ]
        for turn in turns {
            got := Quat.Around(turn.axis, degrees).Must().Rotate(v)
            want := turn.m.Direction(f)
            Assert(got.Sub(V3(f64(want.x), f64(want.y), f64(want.z))).Len() < 1e-5)
        }
    }
    // A third of a turn about the diagonal cycles the axes.
    third := Quat.Around(Splat(-2.0), -120.0).Must()
    Assert(third.Rotate(v).Sub(V3(3.0, 1.0, 2.0)).Len() < 1e-14)
}

test "Geometry quaternions normalize at any finite length" {
    least := f64.FromBits(1)
    for k in [least, 1e-200, 1.0, 1e200, 1.6e308] {
        q := Quat(x: 0.0, y: k, z: 0.0, w: -k)
        u := q.Unit().Must()
        Assert(u.x == 0.0 && u.z == 0.0 && u.y == -u.w && math.Abs(u.y - math.Sqrt(0.5)) < 1e-15)
        Assert(Equal(q.Rotate(V3(1.0, 2.0, 3.0)), V3(-3.0, 2.0, 1.0)))
    }
    for bad in [0.0, -0.0, math.Nan, math.Inf, -math.Inf] {
        Assert(Quat(x: 0.0, y: 0.0, z: 0.0, w: bad).Unit().IsNone())
        Assert(Quat(x: bad, y: 0.0, z: 0.0, w: 0.0).Unit().IsNone())
    }
    Assert(Quat(x: math.Nan, y: 1e200, z: 0.0, w: least).Unit().IsNone())
}

test "Geometry rotation keeps extreme vectors and rejects what has no axis" {
    y := V3(0.0, 1.0, 0.0)
    quarter := Quat.Around(y, 90.0).Must()
    for k in [f64.FromBits(1), 1e-300, 1.6e308] {
        Assert(Equal(quarter.Rotate(V3(k, -k, 0.0)), V3(0.0, -k, -k)))
        Assert(Equal(
            Quat.Around(V3(0.0, k, 0.0), 180.0).Must().Rotate(V3(k, 0.0, 0.0)),
            V3(-k, 0.0, 0.0),
        ))
    }
    // Half a turn about (5, 2, -1) has the rows (2, 2, -1) / 3, (10, -11, -2)
    // / 15 and (-5, -2, -14) / 15. The first sum passes the largest f64 on the
    // way to k. The last one ends beyond it.
    k := 1.6e308
    turned := Quat(x: 5.0, y: 2.0, z: -1.0, w: 0.0).Rotate(Splat(k))
    Assert(math.Abs(turned.x / k - 1.0) < 1e-15 && math.Abs(turned.y / k + 0.2) < 1e-15)
    Assert(turned.z == -math.Inf)
    for axis in [Splat(0.0), Splat(math.Nan), V3(math.Inf, 0.0, 0.0), V3(0.0, 1.0, math.Nan)] {
        Assert(Quat.Around(axis, 90.0).IsNone())
    }
    for degrees in [math.Nan, math.Inf, -math.Inf] {
        Assert(Quat.Around(y, degrees).IsNone())
    }
    Assert(math.IsNan(Quat(x: 0.0, y: 0.0, z: 0.0, w: 0.0).Rotate(y).y))
}

test "Geometry world directions return to local coordinates" {
    b := Basis.Around(V3(0.6, 0.0, 0.8))
    v := V3(1.0, 2.0, 3.0)
    Assert(b.Local(b.World(v)).Sub(v).Len() < 1e-14)
    Assert(b.Local(b.n).Sub(V3(0.0, 0.0, 1.0)).Len() < 1e-15)
    // Columns hold the images of the axes, so this frame cycles coordinates.
    cycle := Basis(u: V3(0.0, 1.0, 0.0), v: V3(0.0, 0.0, 1.0), n: V3(1.0, 0.0, 0.0))
    Assert(Equal(cycle.World(v), V3(3.0, 1.0, 2.0)) && Equal(cycle.Local(v), V3(2.0, 3.0, 1.0)))
}

test "Geometry a unit direction has a positive square and nothing else does" {
    kinds := [0.0, -0.0, f64.FromBits(1), 1e-200, -1.0, 1.6e308, math.Inf, -math.Inf, math.Nan]
    for x in kinds {
        for y in kinds {
            for z in kinds {
                v := V3(x, y, z)
                u := v.Unit()
                usable := v.IsFinite() && (x != 0.0 || y != 0.0 || z != 0.0)
                Assert((u.Dot(u) > 0.0) == usable)
                Assert(!usable || math.Abs(u.Len() - 1.0) < 1e-15)
            }
        }
    }
}

test "Geometry a rotation is one turn about one axis" {
    [x, y, z] := [V3(1.0, 0.0, 0.0), V3(0.0, 1.0, 0.0), V3(0.0, 0.0, 1.0)]
    for axis in [x, y, z] {
        for (given, sign, degrees) in [
            (given: 90.0, sign: 1.0, degrees: 90.0),
            (given: -90.0, sign: -1.0, degrees: 90.0),
            (given: 270.0, sign: -1.0, degrees: 90.0),
            (given: 180.0, sign: 1.0, degrees: 180.0),
            (given: -180.0, sign: 1.0, degrees: 180.0),
            (given: 750.0, sign: 1.0, degrees: 30.0),
        ] {
            q := Quat.Around(axis, given).Must()
            opposite := Quat(x: -q.x, y: -q.y, z: -q.z, w: -q.w)
            for same in [q, opposite] {
                turn := same.Turn().Must()
                Assert(Equal(turn.axis, axis.Scale(sign)))
                Assert(math.Abs(turn.degrees - degrees) < 1e-13)
            }
        }
    }
    // A third of a turn about the diagonal, at a length that squares to zero.
    third := Quat(x: -1e-200, y: -1e-200, z: -1e-200, w: -1e-200).Turn().Must()
    Assert(third.axis.Sub(Splat(math.Sqrt(1.0 / 3.0))).Len() < 1e-15)
    Assert(math.Abs(third.degrees - 120.0) < 1e-13)
    for still in [1.0, -1.0, 1e300] {
        turn := Quat(x: 0.0, y: 0.0, z: 0.0, w: still).Turn().Must()
        Assert(Equal(turn.axis, Splat(0.0)) && turn.degrees == 0.0)
    }
    // The least turn still names its axis.
    least := Quat(x: 0.0, y: f64.FromBits(1), z: 0.0, w: 1.0).Turn().Must()
    Assert(Equal(least.axis, y) && least.degrees < 1e-300)
    for bad in [0.0, math.Nan, math.Inf] {
        Assert(Quat(x: 0.0, y: 0.0, z: 0.0, w: bad).Turn().IsNone())
    }
}

test "Geometry the way between two rotations is the short one at an even speed" {
    x := V3(1.0, 0.0, 0.0)
    z := V3(0.0, 0.0, 1.0)
    from := Quat.Around(z, 10.0).Must()
    to := Quat.Around(z, 350.0).Must()
    opposite := Quat(x: -to.x, y: -to.y, z: -to.z, w: -to.w)
    for end in [to, opposite] {
        // Twenty degrees back, not 340 forward.
        for (share, degrees) in [
            (share: 0.0, degrees: 10.0),
            (share: 0.25, degrees: 5.0),
            (share: 0.5, degrees: 0.0),
            (share: 1.0, degrees: -10.0),
            (share: 3.0, degrees: -50.0),
            (share: -1.0, degrees: 30.0),
        ] {
            got := from.Slerp(end, share).Must().Rotate(x)
            Assert(got.Sub(Quat.Around(z, degrees).Must().Rotate(x)).Len() < 1e-15 * 4.0)
        }
    }
    // Half a turn apart the way goes counterclockwise about +Z for both signs.
    for back in [180.0, -180.0] {
        middle := Quat.Around(z, 0.0).Must().Slerp(Quat.Around(z, back).Must(), 0.5).Must()
        Assert(Equal(middle.Rotate(x), V3(0.0, 1.0, 0.0)))
    }
    // Between turns about two axes the way is about a third one: a third of a
    // turn about (-1, 1, 1) takes a quarter about X to a quarter about Y.
    a := Quat.Around(x, 90.0).Must()
    b := Quat.Around(V3(0.0, 1.0, 0.0), 90.0).Must()
    way := b.Mul(a.Conjugate()).Turn().Must()
    Assert(way.axis.Sub(V3(-1.0, 1.0, 1.0).Unit()).Len() < 1e-15)
    Assert(math.Abs(way.degrees - 120.0) < 1e-13)
    half := Quat.Around(way.axis, 60.0).Must().Mul(a)
    Assert(a.Slerp(b, 0.5).Must().Rotate(z).Sub(half.Rotate(z)).Len() < 1e-15 * 4.0)
    // On the way every step is close to the one before, sign included.
    for end in [b, Quat(x: -b.x, y: -b.y, z: -b.z, w: -b.w)] {
        var last := a
        for k in 0..101 {
            q := a.Slerp(end, 0.01 * Cast[f64](k)).Must()
            Assert(q.x * last.x + q.y * last.y + q.z * last.z + q.w * last.w > 0.999)
            last = q
        }
    }
    // The same rotation twice has no axis and stays.
    Assert(Equal(a.Slerp(a, 0.3).Must().Rotate(z), a.Rotate(z)))
    none_at_all := Quat(x: 0.0, y: 0.0, z: 0.0, w: 0.0)
    Assert(a.Slerp(none_at_all, 0.5).IsNone() && none_at_all.Slerp(a, 0.5).IsNone())
    for share in [math.Nan, math.Inf, 1.7e308] {
        Assert(a.Slerp(b, share).IsNone())
    }
}

test "Geometry a basis and its rotation send vectors to the same places" {
    v := V3(1.0, 2.0, 3.0)
    axes := [
        V3(1.0, 0.0, 0.0),
        V3(-1.0, 0.0, 0.0),
        V3(0.0, 1.0, 0.0),
        V3(0.0, -1.0, 0.0),
        V3(0.0, 0.0, 1.0),
        V3(0.0, 0.0, -1.0),
    ]
    // The 24 ways to put a cube into itself, and as many mirrored ones.
    var turned := 0
    for a in axes {
        for b in axes {
            if a.Dot(b) != 0.0 {
                continue
            }
            whole := Basis(u: a, v: b, n: a.Cross(b))
            Assert(Equal(whole.Rotation().Must().Rotate(v), whole.World(v)))
            Assert(Basis(u: a, v: b, n: b.Cross(a)).Rotation().IsNone())
            turned += 1
        }
    }
    Assert(turned == 24)
    for degrees in [-179.0, -100.0, -30.0, 0.1, 45.0, 120.0, 179.9] {
        yaw := Basis.Yaw(degrees)
        Assert(yaw.Rotation().Must().Rotate(v).Sub(yaw.World(v)).Len() < 1e-14)
        around := Basis.Around(yaw.World(V3(0.6, 0.0, 0.8)))
        Assert(around.Rotation().Must().Rotate(v).Sub(around.World(v)).Len() < 1e-14)
    }
    [u, w, n] := [axes[0], axes[2], axes[4]]
    for bad in [
        Basis(u: u.Scale(1.00001), v: w, n),
        Basis(u, v: w, n: n.Scale(0.0)),
        Basis(u, v: V3(0.00001, 1.0, 0.0), n),
        Basis(u: V3(math.Nan, 0.0, 0.0), v: w, n),
        Basis(u, v: w, n: V3(0.0, 0.0, math.Inf)),
    ] {
        Assert(bad.Rotation().IsNone())
    }
}
