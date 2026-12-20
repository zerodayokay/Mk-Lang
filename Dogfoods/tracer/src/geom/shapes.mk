// Why: The renderer asks one question of every shape: where does this ray first
// hit it.
//
// What: Ray intersection with the three primitive shapes: spheres, planes and
// triangles.
//
// How: geometry supplies the hit parameter and corner weights. Attach
// the material, surface normal and texture coordinates here.

import std.math
import geometry

/// Where a ray met a surface: the distance, the unit normal facing the ray,
/// texture coordinates in [0, 1] and the surface's material.
export struct Hit {
    export t: f64
    export point: geometry.Vec3
    export normal: geometry.Vec3
    export u: f64
    export v: f64
    export material: int
}

/// A sphere, textured by longitude and latitude.
export struct Sphere {
    export center: geometry.Vec3
    export radius: f64
    export material: int
}

/// An infinite plane through `point`, textured by its two in-plane axes.
export struct Plane {
    export point: geometry.Vec3
    export normal: geometry.Vec3
    export material: int
}

/// A triangle with a texture coordinate per corner.
export struct Tri {
    export a: geometry.Vec3
    export b: geometry.Vec3
    export c: geometry.Vec3
    export ta: geometry.Vec3
    export tb: geometry.Vec3
    export tc: geometry.Vec3
    export material: int
}

FaceForward(n: geometry.Vec3, dir: geometry.Vec3): geometry.Vec3 {
    return if n.Dot(dir) > 0.0 { n.Scale(-1.0) } else { n }
}

/// The nearest intersection of `r` with the sphere in (tmin, tmax). O(1).
export Sphere.Hit(&self, r: &geometry.Ray, tmin: f64, tmax: f64): ?Hit {
    t := r.Sphere(self.center, self.radius, tmin, tmax) else return none
    p := r.At(t)
    out := p.Sub(self.center).Unit()
    // Longitude from Atan2 and latitude from Acos, each mapped onto [0, 1].
    u := 0.5 + math.Atan2(out.z, out.x) / (2.0 * math.Pi)
    v := math.Acos(math.Min(1.0, math.Max(-1.0, out.y))) / math.Pi
    return some(Hit(
        t,
        point: p,
        normal: FaceForward(out, r.dir),
        u,
        v,
        material: self.material,
    ))
}

/// The intersection of `r` with the plane in (tmin, tmax). O(1).
export Plane.Hit(&self, r: &geometry.Ray, tmin: f64, tmax: f64): ?Hit {
    t := r.Plane(self.point, self.normal, tmin, tmax) else return none
    p := r.At(t)
    basis := geometry.Basis.Around(self.normal)
    d := p.Sub(self.point)
    return some(Hit(
        t,
        point: p,
        normal: FaceForward(self.normal, r.dir),
        u: d.Dot(basis.u),
        v: d.Dot(basis.v),
        material: self.material,
    ))
}

/// The intersection of `r` with the triangle in (tmin, tmax), by the
/// Moller-Trumbore test (JGT 1997). O(1).
export Tri.Hit(&self, r: &geometry.Ray, tmin: f64, tmax: f64): ?Hit {
    h := r.Triangle(self.a, self.b, self.c, tmin, tmax) else return none
    t := h.t
    bu := h.u
    bv := h.v
    bw := 1.0 - bu - bv
    uv := self.ta.Scale(bw).Add(self.tb.Scale(bu)).Add(self.tc.Scale(bv))
    n := self.b.Sub(self.a).Unit().Cross(self.c.Sub(self.a).Unit()).Unit()
    return some(Hit(
        t,
        point: r.At(t),
        normal: FaceForward(n, r.dir),
        u: uv.x,
        v: uv.y,
        material: self.material,
    ))
}

/// The triangle's axis-aligned bounding box. O(1).
export Tri.Bounds(&self): (lo: geometry.Vec3, hi: geometry.Vec3) {
    return (lo: self.a.Min(self.b).Min(self.c), hi: self.a.Max(self.b).Max(self.c))
}

test "a ray through the middle of a sphere hits its near side" {
    s := Sphere(center: geometry.V3(0.0, 0.0, 5.0), radius: 1.0, material: 0)
    r := geometry.Ray(origin: geometry.V3(0.0, 0.0, 0.0), dir: geometry.V3(0.0, 0.0, 1.0))
    h := s.Hit(&r, 1e-9, 100.0).Must()
    Assert(h.t == 4.0)
    Assert(h.normal.z == -1.0)
}

test "a ray parallel to a plane misses it" {
    p := Plane(point: geometry.V3(0.0, 0.0, 0.0), normal: geometry.V3(0.0, 1.0, 0.0), material: 0)
    r := geometry.Ray(origin: geometry.V3(0.0, 1.0, 0.0), dir: geometry.V3(1.0, 0.0, 0.0))
    Assert(p.Hit(&r, 1e-9, 100.0).IsNone())
}

test "a triangle hit interpolates the texture coordinates" {
    tri := Tri(
        a: geometry.V3(-1.0, -1.0, 2.0),
        b: geometry.V3(1.0, -1.0, 2.0),
        c: geometry.V3(-1.0, 1.0, 2.0),
        ta: geometry.V3(0.0, 0.0, 0.0),
        tb: geometry.V3(1.0, 0.0, 0.0),
        tc: geometry.V3(0.0, 1.0, 0.0),
        material: 3,
    )
    r := geometry.Ray(origin: geometry.V3(0.0, 0.0, 0.0), dir: geometry.V3(0.0, 0.0, 1.0))
    h := tri.Hit(&r, 1e-9, 100.0).Must()
    Assert(h.t == 2.0 && h.u == 0.5 && h.v == 0.5 && h.material == 3)
}

test "Geometry a distant sphere retains its near surface and adjacent miss" {
    s := Sphere(center: geometry.V3(0.0, 0.0, 1e10), radius: 1.0, material: 1)
    center := geometry.Ray(origin: geometry.Splat(0.0), dir: geometry.V3(0.0, 0.0, 1.0))
    h := s.Hit(&center, 0.0, math.Inf).Must()
    Assert(h.t == 1e10 - 1.0 && h.normal.z == -1.0)
    beside := geometry.Ray(origin: geometry.V3(2.0, 0.0, 0.0), dir: center.dir)
    Assert(s.Hit(&beside, 0.0, math.Inf).IsNone())
}

test "Geometry a tiny triangle can still cover a camera ray" {
    tri := Tri(
        a: geometry.V3(-1e-8, -1e-8, 1.0),
        b: geometry.V3(1e-8, -1e-8, 1.0),
        c: geometry.V3(0.0, 1e-8, 1.0),
        ta: geometry.Splat(0.0), tb: geometry.Splat(0.0), tc: geometry.Splat(1.0), material: 2,
    )
    r := geometry.Ray(origin: geometry.Splat(0.0), dir: geometry.V3(0.0, 0.0, 1.0))
    h := tri.Hit(&r, 0.0, 2.0).Must()
    Assert(h.t == 1.0 && h.u == 0.5 && h.v == 0.5)
}
