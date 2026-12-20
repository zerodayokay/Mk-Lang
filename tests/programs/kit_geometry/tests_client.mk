// Why: applications need both ray queries and shader-ready transforms.
// What: a CPU hit and its explicitly narrowed translation.
// How: project the center pixel, hit a unit sphere and check a packed row.

import geometry
import geometry.raster
import std.binary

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
