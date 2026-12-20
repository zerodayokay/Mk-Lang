// Why: equivalent changes of units should leave a query's parameter intact.
// What: arbitrary float encodings, scaled hits and invertible transforms.
// How: test unit length on finite triples. Reuse the bytes to construct
// exact powers of two and a triangular matrix with an analytic answer.

import std.binary
import std.math
import std.testing
import raster

GeometryInputs(sys: &System, input: []u8) {
    _ = sys
    var bytes: [24]u8 = [0; 24]
    for i in 0..24 {
        if i < input.Len() {
            bytes[i] = input[i]
        }
    }
    v := V3(
        f64.FromBits(binary.Little.U64(bytes[..], 0).Must()),
        f64.FromBits(binary.Little.U64(bytes[..], 8).Must()),
        f64.FromBits(binary.Little.U64(bytes[..], 16).Must()),
    )
    if v.IsFinite() && (v.x != 0.0 || v.y != 0.0 || v.z != 0.0) {
        n := v.Unit()
        Assert(n.IsFinite() && math.Abs(n.Len() - 1.0) < 1e-14)
        b := Basis.Around(n)
        Assert(b.u.Cross(b.v).Sub(n).Len() < 1e-13)
    }
    k := math.LdExp(1.0, int(bytes[0]) * 7 - 900)
    distance := f64(bytes[1]) + 2.0
    ray := Ray(origin: Splat(0.0), dir: V3(0.0, 0.0, k))
    z := distance * k
    hit := ray.Sphere(V3(0.0, 0.0, z), k, 0.0, math.Inf).Must()
    Assert(hit == distance - 1.0)
    Assert(ray.Plane(V3(0.0, 0.0, z), ray.dir, 0.0, math.Inf).Must() == distance)
    tri := ray.Triangle(V3(-k, -k, z), V3(k, -k, z), V3(0.0, k, z), 0.0, math.Inf).Must()
    Assert(tri.t == distance && tri.u == 0.25 && tri.v == 0.5)
    a := f32(bytes[2]) - 128.0
    b := f32(bytes[3]) - 128.0
    c := f32(bytes[4]) - 128.0
    shear := raster.Mat4(m: [
        1.0, a, 0.0, 0.0,
        0.0, 1.0, b, 0.0,
        0.0, 0.0, 1.0, c,
        0.0, 0.0, 0.0, 1.0,
    ])
    p := shear.Point(raster.V3(2.0, 3.0, 4.0)).Must()
    Assert(p.x == 2.0 + 3.0 * a && p.y == 3.0 + 4.0 * b && p.z == 4.0 + c)
    q := shear.Inverse().Must().Point(p).Must()
    Assert(q.x == 2.0 && q.y == 3.0 && q.z == 4.0)
}

test "fuzz_geometry" (sys: &System) {
    testing.FuzzSys(sys, GeometryInputs)
}
