// Why: intersections must agree with the caller's ray parameterization.
// What: near and distant surfaces, barycentrics, slabs and changes of scale.
// How: exact axis-aligned answers, a sloped edge and a tilted plane.

import std.math

test "Geometry sphere keeps both open ends, tangents and inside hits" {
    z := V3(0.0, 0.0, 5.0)
    r := Ray(origin: Splat(0.0), dir: V3(0.0, 0.0, 2.0))
    Assert(r.Sphere(z, 1.0, 0.0, 3.0).Must() == 2.0)
    Assert(r.Sphere(z, 1.0, 2.0, 4.0).Must() == 3.0)
    Assert(r.Sphere(z, 1.0, 2.0, 3.0).IsNone())
    Assert(r.Sphere(Splat(0.0), 1.0, 0.0, 4.0).Must() == 0.5)
    Assert(r.Sphere(V3(1.0, 0.0, 5.0), 1.0, 0.0, 5.0).Must() == 2.5)
    Assert(r.Sphere(V3(1.001, 0.0, 1e10), 1.0, 0.0, math.Inf).IsNone())
    Assert(r.Sphere(V3(0.0, 0.0, 1e10), 1.0, 0.0, math.Inf).Must() == 4999999999.5)
}

test "Geometry signed plane and triangle parameters share the original ray" {
    r := Ray(origin: V3(0.5, 0.25, 4.0), dir: V3(0.0, 0.0, -2.0))
    a := Splat(0.0)
    b := V3(2.0, 0.0, 0.0)
    c := V3(0.0, 1.0, 2.0)
    n := b.Sub(a).Cross(c.Sub(a))
    h := r.Triangle(a, b, c, 0.0, 2.0).Must()
    Assert(h.u == 0.25 && h.v == 0.25 && h.t == 1.75)
    Assert(r.Triangle(c, b, a, 0.0, 2.0).Must().t == h.t)
    Assert(r.At(h.t).z == 0.5 && r.Plane(a, n, 0.0, math.Inf).Must() == h.t)
    Assert(r.Plane(a, n, h.t, math.Inf).IsNone())
    Assert(r.Plane(a, b, 0.0, 2.0).IsNone())
    Assert(r.Triangle(a, b, c, 0.0, h.t).IsNone())
    Assert(r.Triangle(a, a, b, 0.0, 2.0).IsNone())
    at_edge := Ray(origin: V3(1.0, 0.5, 4.0), dir: r.dir)
    Assert(at_edge.Triangle(a, b, c, 0.0, 2.0).Must().v == 0.5)
    past_edge := Ray(origin: V3(1.01, 0.5, 4.0), dir: r.dir)
    Assert(past_edge.Triangle(a, b, c, 0.0, 2.0).IsNone())
}

test "Geometry changes of world units preserve hits" {
    for k in [1.0, 1e-8, 1e-180, 1e180] {
        r := Ray(origin: Splat(0.0), dir: V3(0.0, 0.0, k))
        a := V3(-k, -k, 2.0 * k)
        b := V3(k, -k, 2.0 * k)
        c := V3(0.0, k, 2.0 * k)
        Assert(math.Abs(r.Sphere(V3(0.0, 0.0, 3.0 * k), k, 0.0, 4.0).Must() - 2.0) < 1e-12)
        Assert(math.Abs(r.Plane(a, r.dir, 0.0, 4.0).Must() - 2.0) < 1e-12)
        h := r.Triangle(a, b, c, 0.0, 4.0).Must()
        Assert(math.Abs(h.t - 2.0) < 1e-12 && math.Abs(h.u - 0.25) < 1e-12 && math.Abs(h.v - 0.5) < 1e-12)
    }
}

test "Geometry closed slabs keep faces and single-point contacts" {
    r := Ray(origin: V3(4.0, 1.0, 0.0), dir: V3(-2.0, -0.0, 0.0))
    lo := Splat(-1.0)
    hi := Splat(1.0)
    h := r.Box(lo, hi, 0.0, math.Inf).Must()
    Assert(h.enter == 1.5 && h.exit == 2.5)
    Assert(r.Box(lo, hi, 0.0, 1.5).Must().exit == 1.5)
    Assert(r.Box(lo, hi, 1.75, 2.0).Must().enter == 1.75)
    Assert(r.Box(lo, hi, 3.0, 4.0).IsNone())
    Assert(r.Box(hi, lo, 0.0, math.Inf).IsNone())
    Assert(r.Box(lo, V3(1.0, 0.99, 1.0), 0.0, math.Inf).IsNone())
    Assert(r.Box(lo, V3(math.Inf, 1.0, 1.0), 0.0, math.Inf).IsNone())
    Assert(r.dir.Axis(-1).IsNone() && r.dir.Axis(3).IsNone())
}

test "Geometry rejects invalid shapes and collapsed rays" {
    zero := Splat(0.0)
    p := V3(1.0, 0.0, 0.0)
    r := Ray(origin: zero, dir: p)
    Assert(r.Sphere(p, 0.0, 0.0, 2.0).IsNone())
    Assert(r.Sphere(p, math.Inf, 0.0, 2.0).IsNone())
    Assert(r.Sphere(p, -1.0, 0.0, 2.0).IsNone())
    Assert(r.Sphere(p, 1.0, math.Nan, 2.0).IsNone())
    Assert(r.Plane(p, zero, 0.0, 2.0).IsNone())
    for d in [zero, Splat(math.Inf), Splat(math.Nan)] {
        q := Ray(origin: zero, dir: d)
        Assert(q.Sphere(p, 0.5, 0.0, 2.0).IsNone())
        Assert(q.Plane(p, p, 0.0, 2.0).IsNone())
        Assert(q.Triangle(p, p.Add(V3(0.0, 1.0, 0.0)), Splat(1.0), 0.0, 2.0).IsNone())
        Assert(q.Box(zero, p, 0.0, 2.0).IsNone())
    }
}

test "Geometry clipping retains the origin when the exit exceeds f64" {
    slow := Ray(origin: Splat(0.0), dir: V3(f64.FromBits(1), 0.0, 0.0))
    clip := slow.Box(Splat(-1.0), Splat(1.0), 0.0, math.Inf).Must()
    Assert(clip.enter == 0.0 && clip.exit == math.Inf)
    Assert(slow.Box(Splat(-1.0), Splat(1.0), 1.0, 2.0).Must().exit == 2.0)
}

test "Geometry finite slab parameters survive an overflowing separation" {
    scale := 1.6e308
    r := Ray(origin: V3(-scale, 0.0, 0.0), dir: V3(scale, 0.0, 0.0))
    clip := r.Box(V3(scale * 0.5, -1.0, -1.0), V3(scale, 1.0, 1.0), 0.0, 3.0).Must()
    Assert(clip.enter == 1.5 && clip.exit == 2.0)
}

test "Geometry recovers a finite point when the step overflows" {
    scale := 1.6e308
    r := Ray(origin: V3(-scale, 0.0, 0.0), dir: V3(scale, 0.0, 0.0))
    Assert(r.At(2.0).x == scale)
}

test "Geometry meets a distant plane through finite points of opposite signs" {
    p := V3(1.6e308, 0.0, 0.0)
    r := Ray(origin: p.Scale(-1.0), dir: p)
    Assert(r.Plane(p, V3(1.0, 0.0, 0.0), 0.0, 3.0).Must() == 2.0)
}

test "Geometry meets a distant sphere through finite points of opposite signs" {
    p := V3(1.6e308, 0.0, 0.0)
    r := Ray(origin: p.Scale(-1.0), dir: p)
    Assert(r.Sphere(p, 8e307, 0.0, 3.0).Must() == 1.5)
    Assert(r.Sphere(p, 10.0, 0.0, 3.0).Must() == 2.0)
    tiny := Ray(origin: Splat(0.0), dir: V3(0.0, 0.0, 1e200))
    Assert(tiny.Sphere(V3(0.0, 0.0, 2e200), 1e-200, 0.0, 3.0).Must() == 2.0)
    at_center := Ray(origin: Splat(0.0), dir: V3(0.0, 0.0, 1.0))
    Assert(at_center.Sphere(Splat(0.0), 1e-200, 0.0, 1.0).Must() == 1e-200)
}

test "Geometry meets a distant triangle across a wide coordinate range" {
    k := 1.6e308
    d := V3(k, 0.0, 0.0)
    r := Ray(origin: d.Scale(-1.0), dir: d)
    tri := r.Triangle(V3(k, -k, -k), V3(k, k, -k), V3(k, 0.0, k), 0.0, 3.0).Must()
    Assert(tri.t == 2.0 && tri.u == 0.25 && tri.v == 0.5)
}
