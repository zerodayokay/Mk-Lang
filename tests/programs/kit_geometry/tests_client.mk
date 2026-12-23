// Why: applications need both ray queries and shader-ready transforms.
// What: a CPU hit with its explicitly narrowed translation, a placed object far
// from the origin, the comparison of two sides of a line, and a cut that no f64
// holds.
// How: trace the center pixel to a unit sphere and to a turned box, then check
// a packed row and the coefficients of a ray tracing instance. Compare signs
// with operators, through a type parameter and from compile time. Cut one line,
// given by two pairs of points, with one plane.

import geometry
import geometry.raster
import std.binary
import std.math

test "Geometry client traces a center ray and packs its model transform" {
    eye := geometry.V3(0.0, 0.0, 5.0)
    center := geometry.Splat(0.0)
    up := geometry.V3(0.0, 1.0, 0.0)
    camera := geometry.Camera.New(eye, center, up, 60.0, 801, 601, 5.0).Must()
    ray := camera.RayAt(400.5, 300.5, 0.0, 0.0)
    t := ray.Sphere(center, 1.0, 0.0, 100.0).Must()
    hit := ray.At(t)
    Assert(hit.z == 1.0)

    z := raster.Narrow(hit.z).Must()
    model := raster.Translate(0.0, 0.0, z).Mul(raster.Scale(2.0, 2.0, 2.0))
    var bytes: [64]u8 = [0; 64]
    try model.Put(mut bytes[..], 0)
    Assert((try binary.Little.U32(bytes[..], 44)) == z.Bits())
}

test "Geometry client places an object and picks it in its own space" {
    // Scaled, turned a quarter about +Y and moved far from the world origin.
    center := geometry.V3(1e7, 0.0, -4.0)
    turn := geometry.Quat.Around(geometry.V3(0.0, 1.0, 0.0), 90.0).Must()
    scale := geometry.V3(1.0, 1.0, 3.0)
    place := geometry.Affine.New(center, turn, scale)
    local := geometry.Bounds(lo: geometry.Splat(-1.0), hi: geometry.Splat(1.0))
    world := place.Bounds(local)
    Assert(world.lo.x == 1e7 - 3.0 && world.hi.z == -3.0)

    eye := geometry.V3(1e7, 0.0, 6.0)
    up := geometry.V3(0.0, 1.0, 0.0)
    camera := geometry.Camera.New(eye, center, up, 60.0, 801, 601, 1.0).Must()
    ray := camera.RayAt(400.5, 300.5, 0.0, 0.0)
    Assert(ray.Box(world.lo, world.hi, 0.0, 100.0).IsSome())

    // Without normalizing the direction, both spaces share the parameter.
    inv := place.Inverse().Must()
    probe := geometry.Ray(origin: inv.Point(ray.origin), dir: inv.Direction(ray.dir))
    hit := probe.Box(local.lo, local.hi, 0.0, 100.0).Must()
    Assert(math.Abs(hit.enter - 9.0) < 1e-12)
    normal := place.Normal(geometry.V3(-1.0, 0.0, 0.0)).Must()
    Assert(normal.z == 1.0)
    pixel := camera.Project(ray.At(hit.enter)).Must()
    Assert(math.Abs(pixel.x - 400.5) < 1e-6 && math.Abs(pixel.y - 300.5) < 1e-6)

    // f32 has no room for the world position, but it holds the offset.
    rows := geometry.Affine.New(center.Sub(eye), turn, scale).Narrow().Must()
    Assert(rows[3] == 0.0 && rows[11] == -10.0)
}

const Straight = geometry.Orient2(
    geometry.V2(0.0, 0.0),
    geometry.V2(1.0, 1.0),
    geometry.V2(2.0, 2.0),
).Must()

Lone[T: Eq](a: &T, b: &T, c: &T): bool {
    return !a.Eq(b) && !a.Eq(c)
}

nosuspend noalloc Across(p: geometry.Sign, q: geometry.Sign): bool {
    return p != geometry.Sign.Zero && p == q.Flip()
}

test "Geometry client compares the sides on which points lie" {
    a := geometry.V2(0.0, 0.0)
    b := geometry.V2(1.0, 0.0)
    left := geometry.Orient2(a, b, geometry.V2(0.0, 2.0)).Must()
    right := geometry.Orient2(a, b, geometry.V2(3.0, -1.0)).Must()
    on := geometry.Orient2(a, b, geometry.V2(7.0, 0.0)).Must()
    Assert(Across(left, right) && Across(right, left))
    Assert(!Across(left, left) && !Across(on, on))
    Assert(Lone(&left, &right, &on) && Lone(&on, &left, &right))
    Assert(!Lone(&left, &right, &geometry.Sign.Positive))
    Assert(on == Straight && Straight.Eq(&on))
}

test "Geometry client finds one place in two ways" (sys: &System) {
    a := sys.arena
    var c: [4]geometry.Point = [(try geometry.Point.At(a, geometry.Splat(0.0))).Must(); 4]
    c[1] = (try geometry.Point.At(a, geometry.V3(3.0, 0.0, 0.0))).Must()
    c[2] = (try geometry.Point.At(a, geometry.V3(0.0, 3.0, 0.0))).Must()
    c[3] = (try geometry.Point.At(a, geometry.V3(0.0, 0.0, 3.0))).Must()
    lid := (try geometry.Plane.Through(a, &c[1], &c[2], &c[3])).Must()

    // The line along (1, 2, 4) leaves through the lid at 3/7, 6/7 and 12/7.
    near := (try geometry.Point.At(a, geometry.V3(1.0, 2.0, 4.0))).Must()
    far := (try geometry.Point.At(a, geometry.V3(-5.0, -10.0, -20.0))).Must()
    p := (try lid.Cut(a, &c[0], &near)).Must()
    q := (try lid.Cut(a, &far, &near)).Must()
    Assert(try p.IsAt(a, &q))
    Assert(p.Near().x == 3.0 / 7.0 && q.Near().x == p.Near().x)
}
