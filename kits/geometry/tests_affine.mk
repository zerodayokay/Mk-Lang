// Why: a transform must agree with its inverse, its normals and its f32 copy.
// What: composition order, layout, exact inverses, singular limits, mirrored
// normals, overflow and narrowing.
// How: quarter turns and powers of two make most answers exact. The others
// are worked out by hand and compared with a stated tolerance.

import std.math
import raster

// Translation by (10, 20, 30) after a quarter turn about +Y after a scale.
Placed(scale: Vec3): Affine {
    turn := Quat.Around(V3(0.0, 1.0, 0.0), 90.0).Must()
    return Affine.New(V3(10.0, 20.0, 30.0), turn, scale)
}

SameMatrix(a: &Affine, b: &Affine): bool {
    for i in 0..12 {
        if a.m[i] != b.m[i] {
            return false
        }
    }
    return true
}

test "Geometry placement scales, then turns, then translates" {
    m := Placed(V3(2.0, 3.0, 4.0))
    want := Affine(m: [
        0.0, 0.0, 4.0, 10.0,
        0.0, 3.0, 0.0, 20.0,
        -2.0, 0.0, 0.0, 30.0,
    ])
    Assert(SameMatrix(&m, &want))
    v := V3(1.0, 2.0, 3.0)
    Assert(Equal(m.Point(v), V3(22.0, 26.0, 28.0)))
    Assert(Equal(m.Direction(v), V3(12.0, 6.0, -2.0)))
    Assert(m.Det() == 24.0 && Placed(V3(-2.0, 3.0, 4.0)).Det() == -24.0)
    id := Affine.Identity()
    Assert(Equal(id.Point(v), v) && id.Det() == 1.0)
    Assert(SameMatrix(&id.Mul(m), &m) && SameMatrix(&m.Mul(id), &m))
}

test "Geometry affine products apply the right transform first" {
    a := Placed(V3(2.0, 3.0, 4.0))
    b := Affine(m: [
        1.0, 2.0, 0.0, 5.0,
        0.0, 1.0, 0.0, 6.0,
        0.0, 0.0, 1.0, 7.0,
    ])
    v := V3(1.0, 2.0, 3.0)
    // b sends the point to (10, 8, 10) and the direction to (5, 2, 3).
    Assert(Equal(a.Mul(b).Point(v), V3(50.0, 44.0, 10.0)))
    Assert(Equal(a.Mul(b).Direction(v), V3(12.0, 6.0, -10.0)))
    Assert(Equal(b.Mul(a).Point(v), V3(79.0, 32.0, 35.0)))
}

test "Geometry inverts permutations and powers of two exactly" {
    m := Affine(m: [
        0.0, 2.0, 0.0, 6.0,
        0.0, 0.0, -4.0, 8.0,
        0.5, 0.0, 0.0, 1.0,
    ])
    want := Affine(m: [
        0.0, 0.0, 2.0, -2.0,
        0.5, 0.0, 0.0, -3.0,
        0.0, -0.25, 0.0, 2.0,
    ])
    inv := m.Inverse().Must()
    id := Affine.Identity()
    Assert(m.Det() == -4.0 && SameMatrix(&inv, &want))
    Assert(SameMatrix(&inv.Mul(m), &id) && SameMatrix(&m.Mul(inv), &id))
    Assert(SameMatrix(&inv.Inverse().Must(), &m))
}

test "Geometry inverts ordinary placements to rounding error" {
    turn := Quat.Around(V3(1.0, -2.0, 0.5), 37.0).Must()
    m := Affine.New(V3(3.0, -5.0, 7.0), turn, V3(0.3, -1.7, 11.0))
    inv := m.Inverse().Must()
    p := V3(1.0, 2.0, 3.0)
    Assert(inv.Point(m.Point(p)).Sub(p).Len() < 1e-13)
    Assert(math.Abs(m.Det() + 0.3 * 1.7 * 11.0) < 1e-14)
}

test "Geometry singularity depends on shape and not on scale" {
    turn := Quat.Around(V3(1.0, 2.0, 3.0), 50.0).Must()
    v := V3(1.0, -1.0, 2.0)
    for s in [Splat(1e-150), Splat(1e150), V3(1e-200, 1.0, 1e200), V3(1e200, -1e-200, 1e-200)] {
        m := Affine.New(Splat(0.0), turn, s)
        inv := m.Inverse().Must()
        back := inv.Direction(m.Direction(V3(v.x / s.x, v.y / s.y, v.z / s.z)))
        // Each axis returns relative to the largest one it was mixed with.
        Assert(math.Abs(back.x * s.x - v.x) < 1e-14)
        Assert(math.Abs(back.y * s.y - v.y) < 1e-14)
        Assert(math.Abs(back.z * s.z - v.z) < 1e-14)
        // The inverse scales rows instead of columns.
        again := inv.Inverse().Must()
        for i in 0..12 {
            Assert(math.Abs(again.m[i] - m.m[i]) <= 1e-14 * math.Abs(m.m[i]))
        }
    }
    small := Affine.New(Splat(0.0), turn, Splat(1e-150))
    Assert(small.Det() == 0.0 && small.Inverse().IsSome())
    // The reciprocal of the least normal number fits. That of the least
    // subnormal does not, and neither does a translation in the unit of either.
    least := f64.FromBits(0x0010000000000000)
    id := Quat(x: 0.0, y: 0.0, z: 0.0, w: 1.0)
    Assert(Affine.New(Splat(1.0), id, Splat(least)).Inverse().Must().m[3] == -1.0 / least)
    Assert(Affine.New(Splat(9.0), id, Splat(least)).Inverse().IsNone())
    Assert(Affine.New(Splat(0.0), id, Splat(f64.FromBits(1))).Inverse().IsNone())
}

test "Geometry singular and nearly singular transforms have no inverse" {
    dependent := Affine(m: [
        1.0, 2.0, 3.0, 0.0,
        4.0, 5.0, 6.0, 0.0,
        7.0, 8.0, 9.0, 0.0,
    ])
    Assert(dependent.Det() == 0.0 && dependent.Inverse().IsNone())
    Assert(Placed(V3(1.0, 0.0, 1.0)).Inverse().IsNone())
    var close := Affine.Identity()
    close.m[1] = 1.0
    close.m[4] = 1.0
    // The determinant is step and the products sum to 2 + step.
    step := math.LdExp(1.0, -40)
    close.m[5] = 1.0 + step
    inv := close.Inverse().Must()
    Assert(inv.m[0] == 1.0 / step + 1.0 && inv.m[1] == -1.0 / step)
    Assert(inv.m[4] == -1.0 / step && inv.m[5] == 1.0 / step)
    close.m[5] = 1.0 + math.LdExp(1.0, -47)
    Assert(close.Inverse().IsNone() && close.Normal(V3(0.0, 0.0, 1.0)).IsNone())
    // The same loss inside one cofactor, and one that leaves a product of 1
    // beside two of 1e61.
    inner := Affine(m: [
        1.0, 0.0, 0.0, 0.0,
        0.0, 1.0, 1.0, 0.0,
        0.0, 1.0, 1.0 + math.LdExp(1.0, -47), 0.0,
    ])
    drowned := Affine(m: [
        1.0, 1.0, 0.0, 0.0,
        -1.0, 1e61, 1e61, 0.0,
        0.0, 1.0, 1.0, 0.0,
    ])
    Assert(inner.Inverse().IsNone())
    Assert(drowned.Det() == 1.0 && drowned.Inverse().IsNone())
    for bad in [math.Nan, math.Inf, -math.Inf] {
        for i in 0..12 {
            var m := Placed(Splat(1.0))
            m.m[i] = bad
            Assert(!m.IsFinite() && m.Inverse().IsNone())
            Assert(math.IsFinite(m.Det()) == (i % 4 == 3))
        }
    }
}

test "Geometry normals stay perpendicular and keep their side" {
    // The line x + y = 1 stretched to x / 2 + y = 1 has the normal (1, 2).
    stretch := Affine.New(Splat(9.0), Quat(x: 0.0, y: 0.0, z: 0.0, w: 1.0), V3(2.0, 1.0, 1.0))
    root := math.Sqrt(0.2)
    n := stretch.Normal(V3(3.0, 3.0, 0.0)).Must()
    Assert(n.Sub(V3(root, 2.0 * root, 0.0)).Len() < 1e-15)
    // Mirrored in x, the outward normal of the right face points left.
    mirror := Affine.New(Splat(0.0), Quat(x: 0.0, y: 0.0, z: 0.0, w: 1.0), V3(-2.0, 1.0, 1.0))
    Assert(Equal(mirror.Normal(V3(5.0, 0.0, 0.0)).Must(), V3(-1.0, 0.0, 0.0)))
    Assert(Equal(mirror.Normal(V3(0.0, 5.0, 0.0)).Must(), V3(0.0, 1.0, 0.0)))
    e1 := V3(0.0, 1.0, 0.0)
    e2 := V3(0.0, 0.0, 1.0)
    Assert(mirror.Direction(e1).Cross(mirror.Direction(e2)).x == 1.0)
    for bad in [Splat(0.0), Splat(math.Nan), V3(math.Inf, 0.0, 0.0)] {
        Assert(stretch.Normal(bad).IsNone())
    }
    Assert(Placed(V3(1.0, 0.0, 1.0)).Normal(e1).IsNone())
}

test "Geometry normals survive scales whose cofactors overflow" {
    turn := Quat.Around(V3(-1.0, 4.0, 2.0), 75.0).Must()
    n := V3(1.0, 2.0, -2.0)
    // Two tangents of the plane with normal n.
    t1 := V3(2.0, -1.0, 0.0)
    t2 := V3(0.0, 1.0, 1.0)
    for s in [Splat(1e-250), Splat(-1e250), V3(1e-150, -1.0, 1e150), V3(-1e200, 1e-200, 1.0)] {
        m := Affine.New(Splat(0.0), turn, s)
        got := m.Normal(n).Must()
        Assert(math.Abs(got.Len() - 1.0) < 1e-14)
        Assert(math.Abs(got.Dot(m.Direction(t1).Unit())) < 1e-15)
        Assert(math.Abs(got.Dot(m.Direction(t2).Unit())) < 1e-15)
        // Each axis leaves the surface on the side it left it before.
        x := got.Dot(m.Direction(V3(1.0, 0.0, 0.0)).Unit())
        y := got.Dot(m.Direction(V3(0.0, 1.0, 0.0)).Unit())
        z := got.Dot(m.Direction(V3(0.0, 0.0, -1.0)).Unit())
        Assert(Lesser(x, Lesser(y, z)) > -1e-15 && Greater(x, Greater(y, z)) > 0.5)
    }
}

// Two equal columns apart from q, so the exact determinant is -2 s q.
Spread(s: f64, q: f64): Affine {
    return Affine(m: [
        s, q, 0.0, 0.0,
        s, 0.0, q, 0.0,
        0.0, 1.0, 1.0, 0.0,
    ])
}

test "Geometry coefficients of any spread keep determinant, inverse and normal" {
    for k in [0, 200, 530, 535, 1000] {
        s := math.LdExp(1.0, k)
        q := math.LdExp(1.0, -k)
        m := Spread(s, q)
        Assert(m.Det() == -2.0)
        // Rows of the inverse: (q, q, -q q) / 2, (s, -s, 1) / 2, (-s, s, 1) / 2.
        want := Affine(m: [
            0.5 * q, 0.5 * q, -0.5 * q * q, 0.0,
            0.5 * s, -0.5 * s, 0.5, 0.0,
            -0.5 * s, 0.5 * s, 0.5, 0.0,
        ])
        Assert(SameMatrix(&m.Inverse().Must(), &want))
        // The inverse transpose sends +Y to (s, -s, 1) / 2.
        n := m.Normal(V3(0.0, 1.0, 0.0)).Must()
        Assert(n.Sub(V3(s, -s, 1.0).Unit()).Len() < 1e-15)
    }
    // The scale and the normal cancel to (1, 1, 0).
    id := Quat(x: 0.0, y: 0.0, z: 0.0, w: 1.0)
    for size in [1.0, 1e100, 1e200, 1e300] {
        m := Affine.New(Splat(0.0), id, V3(size, 1.0 / size, 1.0))
        n := m.Normal(V3(size, 1.0 / size, 0.0)).Must()
        Assert(n.Sub(V3(math.Sqrt(0.5), math.Sqrt(0.5), 0.0)).Len() < 1e-15)
    }
    // Regular, although each column of its f32 copy but the first is zero.
    lost := Affine(m: [
        1.0, 1e-265, 0.0, 0.0,
        1.0, 0.0, 1e-265, 0.0,
        0.0, 1e-59, 1e-59, 0.0,
    ])
    Assert(lost.Inverse().IsSome() && lost.Narrow().IsNone())
}

test "Geometry finite positions survive sums that overflow" {
    k := math.LdExp(1.0, 1023)
    m := Affine(m: [
        2.0, 0.0, 0.0, -k,
        1.0, 1.0, -1.0, 0.0,
        1.0, 1.0, 1.0, 0.0,
    ])
    p := m.Point(V3(k, k, k))
    Assert(p.x == k && p.y == k && p.z == math.Inf)
    // The product of the two linear parts passes through 2^1024 as well.
    Assert(Affine.Identity().Mul(m).Point(V3(k, 0.0, 0.0)).x == k)
    Assert(m.Direction(V3(0.0, k, k)).y == 0.0 && m.Direction(V3(-k, 0.0, 0.0)).x == -math.Inf)
    Assert(!Affine.New(Splat(0.0), Quat(x: 0.0, y: 0.0, z: 0.0, w: 0.0), Splat(0.0)).IsFinite())
}

test "Geometry narrowing keeps the rows and refuses to lose a shape" {
    m := Placed(V3(2.0, 3.0, 4.0))
    rows := m.Narrow().Must()
    mat := m.NarrowMat4().Must()
    want: [16]f32 = [
        0.0, 0.0, 4.0, 10.0,
        0.0, 3.0, 0.0, 20.0,
        -2.0, 0.0, 0.0, 30.0,
        0.0, 0.0, 0.0, 1.0,
    ]
    for i in 0..16 {
        Assert(mat.m[i] == want[i] && (i >= 12 || rows[i] == want[i]))
    }
    p := mat.Point(raster.V3(1.0, 2.0, 3.0)).Must()
    Assert(p.x == 22.0 && p.y == 26.0 && p.z == 28.0)
    for i in 0..12 {
        for bad in [1e39, -1e39, math.Inf, math.Nan] {
            var broken := m
            broken.m[i] = bad
            Assert(broken.Narrow().IsNone() && broken.NarrowMat4().IsNone())
        }
    }
    // A flat shape stays flat. One that only f32 flattens is refused.
    Assert(Placed(V3(1.0, 0.0, 1.0)).Narrow().IsSome())
    Assert(Placed(V3(1.0, 1e-50, 1.0)).Narrow().IsNone())
    Assert(Placed(Splat(1e-50)).NarrowMat4().IsNone())
    Assert(Placed(Splat(1e-40)).Narrow().IsSome())
}
