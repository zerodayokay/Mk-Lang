# geometry

Double-precision rays, cameras and intersections with single-precision transforms and GPU packing.

Install with `mk install --kit geometry`. Import `geometry` for world coordinates and rays, and `geometry.raster` for shader data. Both use right-handed coordinates. All operations take plain values or write to a caller's slice. They need no allocator, I/O handle or background task.

## Pick a surface and place an object there

The [client test](../../tests/programs/kit_geometry/tests_client.mk) traces the middle pixel of an odd-sized image. A unit sphere at the origin first meets the ray at z = 1. The translation occupies the last column of the model matrix, so its z component is word 11, byte offset 44.

```mk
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
```

## Choose the precision at the boundary

| | `geometry` | `geometry.raster` |
|---|---|---|
| Components | `f64` | `f32` |
| Three coordinates | `V3(x, y, z)` or `Splat(k)` | `V3(x, y, z)` |
| Vector operations | `Add`, `Sub`, `Scale`, `Dot`, `Cross`, `Unit`, componentwise `Mul`, `Min`, `Max`, `Len`, `Axis`, `Reflect` | `Add`, `Sub`, `Scale`, `Dot`, `Cross`, `Unit` |
| Camera | `Camera.New`, `RayAt` | `LookAt`, `Perspective`, `Ortho` |
| Rotation | `Basis.Yaw`, `Basis.Around`, `World` | `RotateX`, `RotateY`, `RotateZ` |

The two `Vec3` types are distinct. Widen a component with `f64(x)`. Use `raster.Narrow(x)` when converting back. It returns `none` for infinities, NaNs and finite numbers that would round to infinity. Tiny components can round to signed zero.

Both `Unit` methods preserve zero and normalize finite directions even at the extremes of the component range. `Len` can still be infinite when the length exceeds the range of `f64`. `Axis` returns `none` outside 0, 1 and 2. Pass a unit normal to `Reflect` and `Basis.Around`. A positive 90-degree yaw sends +Z to +X.

## Trace a ray

`Camera.New(eye, target, up, fov, width, height, focus)` precomputes the frame. The vertical field of view is in degrees, strictly between 0 and 180. The two dimensions and the focus distance must be positive. The constructor rejects coincident endpoints, nearly parallel up vectors and non-finite or collapsed frames.

For a pinhole, call `RayAt(x + 0.5, y + 0.5, 0.0, 0.0)` for a pixel center. The origin of the image is its upper left edge. X increases right and Y increases down. For a thin lens, choose the last two arguments from a disk in world units. They move the origin along camera right and up while holding the focus point fixed. [Tracer](../../Dogfoods/tracer/src/render/render.mk) supplies its own deterministic sampler.

A `Ray` holds `origin` and `dir`. `At(t)` computes `origin + dir * t`. The returned parameter measures world distance only for unit directions. Use positive lower bounds to avoid self-intersection and reduce the upper bound as closer surfaces are found.

| Query on a ray | Result |
|---|---|
| `Sphere(center, radius, low, high)` | Nearest parameter strictly between the bounds. Tangency counts. Radius must be positive. |
| `Plane(point, normal, low, high)` | Parameter strictly between the bounds. A parallel ray misses. |
| `Triangle(a, b, c, low, high)` | Parameter `t` and weights `u`, `v` for corners B and C. The weight for A is `1 - u - v`. Both faces and all edges count. The parameter bounds are open. |
| `Box(lo, hi, low, high)` | Closed interval `enter` through `exit`, including a single point. The box is axis aligned. |

Queries return `none` on a miss. Use finite coordinates and nonzero directions. The parameter bounds can be infinite. The calculations scale extreme inputs by powers of two. They still use floating-point arithmetic. Keep relative positions representable, especially when working close to a tangent, a triangle edge or a nearly parallel surface. There is no scene-wide epsilon.

## Transform and upload

`raster.Mat4.m` is a row-major array of sixteen `f32` values. Multiply **column vectors** on the right. `a.Mul(b)` applies b first. Compose translation, rotation and scale as `translation.Mul(rotation.Mul(scale))`. Translation is at indices 3, 7 and 11. Use `Identity`, `Translate`, `Scale` and the rotations in degrees.

- `Apply` multiplies a homogeneous `Vec4`. `Direction` ignores translation in affine transforms.
- `Point` divides by w and returns `none` at infinity or for non-finite output. It does no clipping.
- `Inverse` uses scaled partial pivoting in `f64`, then checks every narrowed coefficient. A pivot at most `1e-14` of its row's original scale fails. Ill-conditioned inputs may still lose precision.
- `LookAt` sends the viewing direction to negative Z. Both projection constructors map the near plane to depth 0 and the far plane to 1. Screen Y inversion belongs to the viewport. `Perspective` takes width divided by height and positive ordered distances. `Ortho` takes ordered left, right, bottom and top bounds, with a nonnegative near distance smaller than the far distance.

`Vec4.Put` and `Mat4.Put` write 16 or 64 bytes at a byte offset, in little-endian component order with no padding. An unaligned offset is valid. On `std.binary.Bounds` no byte changes, even at an extreme offset. Buffer alignment between records is the caller's responsibility. [Scene](../../Dogfoods/scene/src/renderer/passes.mk) uses this layout for both Direct3D and Vulkan with row-major HLSL.

All operations take constant time and fixed local storage. The arithmetic functions carry `nosuspend noalloc`. The two checked stores carry `noalloc`. A `Vec3` has three components and does not include padding for a shader's four-component uniform slot.

## Check the conventions

Run `mk test --strict kits/geometry` from the repository root. The tests compare ray and raster coordinates at 512 pixel centers, intersect extreme scales, invert projections and verify exact buffer contents. Run `mk test --fuzz fuzz_geometry --fuzztime 30s kits/geometry` to vary floating-point encodings, scene units and matrix coefficients.
