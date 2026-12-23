// Why: a box that is too small hides an object without any error.
// What: unions, empty and invalid boxes, images under a transform and rays.
// How: exact ends by hand, and the eight transformed corners bit for bit.

import std.math

Unit(): Bounds {
    return Bounds(lo: Splat(-1.0), hi: Splat(1.0))
}

SameBox(a: Bounds, b: Bounds): bool {
    return Equal(a.lo, b.lo) && Equal(a.hi, b.hi)
}

test "Geometry bounds grow to hold points and other boxes" {
    p := V3(1.0, -2.0, 3.0)
    q := V3(-4.0, 5.0, 3.0)
    one := Bounds.Empty().Include(p)
    Assert(!one.IsEmpty() && Equal(one.lo, p) && Equal(one.hi, p))
    Assert(Equal(one.Center().Must(), p) && Equal(one.Extent().Must(), Splat(0.0)))
    both := one.Include(q)
    Assert(Equal(both.lo, V3(-4.0, -2.0, 3.0)) && Equal(both.hi, V3(1.0, 5.0, 3.0)))
    Assert(Equal(both.Center().Must(), V3(-1.5, 1.5, 3.0)))
    Assert(Equal(both.Extent().Must(), V3(5.0, 7.0, 0.0)))
    Assert(SameBox(Bounds.Empty().Include(q).Union(one), both))
    Assert(SameBox(both.Union(Unit()), Bounds(lo: V3(-4.0, -2.0, -1.0), hi: V3(1.0, 5.0, 3.0))))
}

test "Geometry empty bounds add nothing and miss every ray" {
    empty := Bounds.Empty()
    r := Ray(origin: V3(0.0, 0.0, -5.0), dir: V3(0.0, 0.0, 1.0))
    m := Affine.New(Splat(1.0), Quat(x: 0.0, y: 0.0, z: 0.0, w: 1.0), V3(-1.0, 0.0, 2.0))
    // Reversed on one axis only, as a file could hold it.
    partial := Bounds(lo: V3(9.0, -9.0, -9.0), hi: V3(8.0, 9.0, 9.0))
    for b in [empty, partial, empty.Union(empty), m.Bounds(empty), m.Bounds(partial)] {
        Assert(b.IsEmpty() && b.Center().IsNone() && b.Extent().IsNone())
        Assert(r.Box(b.lo, b.hi, 0.0, math.Inf).IsNone())
        Assert(SameBox(b.Union(Unit()), Unit()) && SameBox(Unit().Union(b), Unit()))
    }
}

test "Geometry a NaN vertex spoils the bounds for good" {
    for bad in [V3(math.Nan, 0.0, 0.0), V3(0.0, math.Nan, 0.0), V3(0.0, 0.0, math.Nan)] {
        first := Bounds.Empty().Include(bad).Include(Splat(1.0))
        last := Unit().Include(bad)
        turned := Affine.Identity().Bounds(last)
        for b in [first, last, turned, Bounds.Empty().Union(last)] {
            for c in [b, b.Union(Unit()), Unit().Union(b)] {
                Assert(c.IsEmpty() && c.Center().IsNone() && c.Extent().IsNone())
                Assert(!c.lo.IsFinite() && !c.hi.IsFinite())
            }
        }
    }
    far := Unit().Include(V3(math.Inf, 0.0, 0.0))
    Assert(!far.IsEmpty() && far.Center().IsNone() && far.Extent().IsNone())
}

test "Geometry transformed bounds are exact and work with rays" {
    // A quarter turn about +Y sends (x, y, z) to (z, y, -x).
    m := Placed(V3(2.0, -3.0, 4.0))
    b := m.Bounds(Bounds(lo: V3(1.0, 2.0, 3.0), hi: V3(2.0, 4.0, 6.0)))
    Assert(Equal(b.lo, V3(22.0, 8.0, 26.0)) && Equal(b.hi, V3(34.0, 14.0, 28.0)))
    r := Ray(origin: V3(28.0, 11.0, 0.0), dir: V3(0.0, 0.0, 2.0))
    hit := r.Box(b.lo, b.hi, 0.0, math.Inf).Must()
    Assert(hit.enter == 13.0 && hit.exit == 14.0)
}

test "Geometry transformed bounds hold exactly the eight corners" {
    source := Bounds(lo: V3(-0.7, 0.1, -3.3), hi: V3(0.2, 1.9, 5.1))
    for k in [1e-300, 1e-3, 1.0, 1e300] {
        for degrees in [0.0, 13.0, 90.0, 217.0] {
            turn := Quat.Around(V3(0.3, -1.0, 0.8), degrees).Must()
            m := Affine.New(Splat(k), turn, V3(-0.9 * k, 1.1 * k, k))
            var corners := Bounds.Empty()
            for i in 0..8 {
                corners = corners.Include(m.Point(V3(
                    if i & 1 == 0 { source.lo.x } else { source.hi.x },
                    if i & 2 == 0 { source.lo.y } else { source.hi.y },
                    if i & 4 == 0 { source.lo.z } else { source.hi.z },
                )))
            }
            Assert(SameBox(m.Bounds(source), corners))
            Assert(corners.Include(m.Point(source.Center().Must())).Extent().Must().Len() ==
                corners.Extent().Must().Len())
        }
    }
}

test "Geometry bounds keep a finite center at both ends of f64" {
    k := 1.6e308
    wide := Bounds(lo: V3(-k, 0.5 * k, k), hi: V3(k, k, k))
    Assert(Equal(wide.Center().Must(), V3(0.0, 0.75 * k, k)))
    Assert(Equal(wide.Extent().Must(), V3(math.Inf, 0.5 * k, 0.0)))
    least := f64.FromBits(1)
    Assert(Equal(Bounds.Empty().Include(Splat(least)).Center().Must(), Splat(least)))
}
