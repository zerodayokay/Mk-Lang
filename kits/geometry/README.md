# geometry

Double-precision rays, cameras, intersections and transforms with single-precision matrices and GPU packing.

Install with `mk install --kit geometry`. Import `geometry` for world coordinates and rays, and `geometry.raster` for shader data. Both use right-handed coordinates. Operations take plain values or write to a caller's slice, without an allocator. Only exact fractions take an arena, for whole numbers of any length. Nothing needs an I/O handle or a background task.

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
| Camera | `Camera.New`, `RayAt`, `Project` | `LookAt`, `Perspective`, `Ortho` |
| Rotation | `Basis.Yaw`, `Basis.Around`, `World`, `Local`, `Basis.Rotation`, `Quat.Around`, `Turn`, `Slerp` | `RotateX`, `RotateY`, `RotateZ` |
| Transform | `Affine`, twelve row-major values | `Mat4`, sixteen row-major values |
| Box | `Bounds` | |
| Points in a plane | `Vec2`, made by `V2(x, y)` or `Axis.Flatten` | |
| Side of a point | `Orient2`, `Orient3`, `InCircle` | |
| Exact places and planes | `Point`, `Plane` | |
| Normal and area of a polygon | `AreaVector` | |

The two `Vec3` types are distinct. Widen a component with `f64(x)`. Use `raster.Narrow(x)` when converting back. It returns `none` for infinities, NaNs and finite numbers that would round to infinity. Tiny components can round to signed zero.

Both `Unit` methods preserve zero and normalize finite directions even at the extremes of the component range. A non-finite `f64` vector gives NaN. After `u := v.Unit()`, `u.Dot(u) > 0.0` is therefore true exactly when `v` had a direction. Test the result and not `v.Dot(v)`, which can underflow or overflow. `Len` can still be infinite when the length exceeds the range of `f64`. `Axis` returns `none` outside 0, 1 and 2. Pass a unit normal to `Reflect` and `Basis.Around`. A positive 90-degree yaw sends +Z to +X. `Basis.Local` undoes `Basis.World` for orthonormal axes.

## Trace a ray

`Camera.New(eye, target, up, fov, width, height, focus)` precomputes the frame. The vertical field of view is in degrees, strictly between 0 and 180. The two dimensions and the focus distance must be positive. The constructor rejects coincident endpoints, nearly parallel up vectors and non-finite or collapsed frames.

For a pinhole, call `RayAt(x + 0.5, y + 0.5, 0.0, 0.0)` for a pixel center. The origin of the image is its upper left edge. X increases right and Y increases down. For a thin lens, choose the last two arguments from a disk in world units. They move the origin along camera right and up while holding the focus point fixed. [Tracer](../../Dogfoods/tracer/src/render/render.mk) supplies its own deterministic sampler.

`Project(p)` goes the other way and returns the pixel coordinates `x` and `y` where the pinhole sees a world point. It undoes `RayAt(x, y, 0.0, 0.0)`. A point outside the image gives coordinates outside it. A point level with or behind the eye gives `none`.

A `Ray` holds `origin` and `dir`. `At(t)` computes `origin + dir * t`. The returned parameter measures world distance only for unit directions. Use positive lower bounds to avoid self-intersection and reduce the upper bound as closer surfaces are found.

| Query on a ray | Result |
|---|---|
| `Sphere(center, radius, low, high)` | Nearest parameter strictly between the bounds. Tangency counts. Radius must be positive. |
| `Plane(point, normal, low, high)` | Parameter strictly between the bounds. A parallel ray misses. |
| `Triangle(a, b, c, low, high)` | Parameter `t` and weights `u`, `v` for corners B and C. The weight for A is `1 - u - v`. Both faces and all edges count. The parameter bounds are open. |
| `Box(lo, hi, low, high)` | Closed interval `enter` through `exit`, including a single point. The box is axis aligned. |

Queries return `none` on a miss. Use finite coordinates and nonzero directions. The parameter bounds can be infinite. The calculations scale extreme inputs by powers of two. They still use floating-point arithmetic. Keep relative positions representable, especially when working close to a tangent, a triangle edge or a nearly parallel surface. There is no scene-wide epsilon.

## Decide on which side a point lies

Triangulating a face, splitting a mesh or testing whether a corner is convex needs the sign of a determinant. Rounding makes that sign wrong for points close to a line, and two wrong answers can contradict each other. Three predicates return the exact `Sign`: `Negative`, `Zero` or `Positive`.

| Call | `Positive` means | `Zero` means |
|---|---|---|
| `Orient2(a, b, c)` | c is left of the line from a to b, so a, b, c turn counterclockwise | On the line |
| `Orient3(a, b, c, d)` | d is on the side of the normal (b - a) x (c - a), from where a, b, c turn counterclockwise | On the plane |
| `InCircle(a, b, c, d)` | d is inside the circle through a, b and c, when these turn counterclockwise | On the circle |

The sign is exact for every finite input, including subnormal coordinates and those whose products overflow. A coordinate that is infinite or NaN gives `none`. Swapping two points flips the sign and `Sign.Flip` gives the opposite. Rotating three points keeps it. Rotating all four arguments of `Orient3` or `InCircle` is three swaps and flips it. Repeated points give `Zero`. `==` and `!=` compare two signs, and `a.Eq(&b)` does for a generic call. The predicates return `?Sign`, and an optional has no `==`: take the sign out first.

A `Sign` holds no distance. The answer is about the coordinates as they are stored: a point computed on a line and rounded is usually beside it. To work in the plane of a face, drop the same coordinate of every point, the one in which the normal is largest: `Axis.Of(normal)` finds it and `axis.Flatten(p)` gives the other two in the order (y, z), (z, x) or (x, y). Dropping is exact, a projection onto other axes is not. A face turns counterclockwise in this view when the dropped component of its normal is positive.

A bounded estimate in `f64` answers when the point is clearly on one side. Otherwise integers wide enough for every product of coordinates decide. That takes many times longer, and points exactly on a line or plane always need it. Neither allocates, and both run at compile time.

## Keep the place where an edge meets a plane

The place where an edge crosses a face is a fraction, and hardly ever an `f64`. A `Point` holds it exactly, as whole numbers with one denominator, and a `Plane` is exact in the same way. The third [client test](../../tests/programs/kit_geometry/tests_client.mk) finds one place in two ways.

```mk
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
```

| Call | Result |
|---|---|
| `Point.At(a, p)` | The place of `p`, or `none` when a coordinate is infinite or NaN |
| `Plane.Through(a, p, q, r)` | The plane from whose positive side the three turn counterclockwise, or `none` when they are on one line |
| `Plane.Along(a, axis, p, q)` | The plane through both that holds the direction of an axis. To meet two edges in a common plane, cut one with the plane along the other |
| `plane.Cut(a, p, q)` | Where the line through both meets the plane, also beyond them, or `none` when it is parallel |
| `plane.Meet(a, second, third)` | The one place on all three, or `none` |
| `p.Near()` | The nearest `f64` place, ties to even |
| `p.IsAt(a, q)`, `p.Compare(a, q, axis)` | Whether both are one place, and which lies further along an axis |
| `plane.Side(a, p)` | The side of the plane on which the point lies |
| `axis.Turn(a, p, q, r)` | How three points turn seen from the tip of the axis, as `Orient2` tells for `f64` points |

Results can go into every call again and stay exact. They live in the arena that they were made in, and scratch memory there is given back. The numbers grow with each step: for ordinary coordinates a corner takes four words of 64 bits, a cut through an edge about fifteen, the place of three planes about twenty-five, and a plane through such places seventy. `Side` and `Turn` are exact and ask the nearest `f64` places first, so most answers cost little. Points on the plane or on one line always need the whole numbers. Round with `Near` at the end of the work, once. Asking about the rounded place instead gives answers that contradict each other. Equal places give equal bits, so `Near` also serves as the key of a table whose hits `IsAt` confirms.

`Quotient(a, n, d, exp)` does that rounding for any two `std.big` integers: the `f64` nearest to n / d x 2^exp. Rounding both to `f64` and dividing gives a neighbour of it for some fractions, and rounding to 53 bits first is wrong for some results below the normal range. Beyond the range the result is infinite. Every result that rounds to zero is positive zero, so equal fractions give equal bits. A denominator of zero panics.

## Find the normal and the area of a polygon

`AreaVector(points)` takes a closed loop whose last point joins the first. The result points to where the loop is seen turning counterclockwise, and its length is the area. Dents count correctly, and a loop that is not flat gets the sum of any triangles that fill it. Fewer than three points give zero. Call `Unit()` for the normal, and `Axis.Of` for the view in which to use `Orient2`.

The sum starts at the first point of the loop. A polygon far from the origin is therefore as precise as its coordinates. For n points each component is off by at most (n + 2) x 2^-53 of half the summed magnitudes of its products, as long as coordinates differ by at most 1e150.

## Place an object in the world

`Affine` holds a transform in `f64`, and `Quat` a rotation. The second [client test](../../tests/programs/kit_geometry/tests_client.mk) places a box ten million units from the origin, picks it with a ray and prepares it for a GPU.

```mk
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
```

`Quat.Around(axis, degrees)` takes an axis of any length and degrees, like every angle in this Kit. The turn is counterclockwise when the axis points at the viewer. Quarter turns about a coordinate axis of length one move coordinates exactly. Fields are in x, y, z, w order and `Quat(x: 0.0, y: 0.0, z: 0.0, w: 1.0)` turns nothing. `a.Mul(b)` turns by b first. `Conjugate` is the opposite rotation. `Unit` returns a quaternion of length one, or `none` for zero and non-finite input. `Rotate` and `Affine.New` accept a quaternion of any nonzero finite length, so accumulated rounding does not add scale.

`Turn` gives the axis of a rotation and its angle from 0 to 180 degrees, the way back from `Around`. `a.Slerp(b, t)` goes the share `t` of the shortest turn from a to b at an even speed. It ignores the signs of the quaternions, so a way never takes the long side. For more turns than the shortest one, scale the angle of `Turn` and use `Around`. `Basis.Rotation` is the rotation with the same effect as `World`, or `none` when the three vectors are not right-handed, at right angles and of length one.

`Affine.m` holds three rows of four for column vectors. The translation is at indices 3, 7 and 11. `Affine.New(translation, rotation, scale)` scales first and translates last. `a.Mul(b)` applies b first.

| Call on a transform | Result |
|---|---|
| `Point(p)`, `Direction(v)` | The position, or the displacement without the translation. Finite input gives infinity only when a coordinate does not fit in `f64`. |
| `PointPlain(p)` | `Point` without the guard behind that promise, for many points of known size. It has the same bits wherever it is finite, which it is for coordinates and coefficients up to 1e153 and translations up to 1e307. |
| `Normal(n)` | The unit normal of the transformed surface, for `n` of any length. It stays perpendicular under nonuniform scale. An outward normal stays outward under a mirror, although the winding of triangles reverses. `none` for a zero or non-finite normal and for a singular transform. |
| `Det()` | The signed volume of the unit cube, negative for a mirror. It can underflow to zero for a transform that has an inverse, so do not test it before inverting. |
| `Inverse()` | `none` for non-finite coefficients, for a singular transform and for an inverse outside `f64`. A transform is singular when its determinant is at most `1e-14` of the summed magnitudes of its six products. Scale along the axes, however uneven, does not change that ratio. |
| `Bounds(b)` | The box of the eight transformed corners. It contains `Point(p)` for each p in the box, rounding included. |
| `IsFinite()` | Whether all coefficients are finite. `Affine.New` does not check its input. |
| `Narrow()` | Twelve row-major `f32` values, the layout of a ray tracing instance. `none` when one does not fit in `f32` or when rounding alone makes the transform singular. |
| `NarrowMat4()` | The same transform as a `raster.Mat4`. |

Close to the singular limit an inverse keeps only a few correct digits, as rounding the coefficients changes it by as much. An `f32` holds about seven digits, so subtract the viewer's position before narrowing.

`Bounds` is a closed box with the ends `lo` and `hi`. Pass both to `Ray.Box`. Start with `Bounds.Empty()` and add points with `Include` or boxes with `Union`. `Center` and `Extent` return `none` for an empty box and for non-finite ends. `Extent` is the full size, which can be infinite. A NaN coordinate stays in every later result, and `IsEmpty` reports such a box as empty. Check for that before treating an object as absent.

## Transform and upload

`raster.Mat4.m` is a row-major array of sixteen `f32` values. Multiply **column vectors** on the right. `a.Mul(b)` applies b first. Compose translation, rotation and scale as `translation.Mul(rotation.Mul(scale))`. Translation is at indices 3, 7 and 11. Use `Identity`, `Translate`, `Scale` and the rotations in degrees.

- `Apply` multiplies a homogeneous `Vec4`. `Direction` ignores translation in affine transforms.
- `Point` divides by w and returns `none` at infinity or for non-finite output. It does no clipping.
- `Inverse` uses scaled partial pivoting in `f64`, then checks every narrowed coefficient. A pivot at most `1e-14` of its row's original scale fails. Ill-conditioned inputs may still lose precision.
- `LookAt` sends the viewing direction to negative Z. Both projection constructors map the near plane to depth 0 and the far plane to 1. Screen Y inversion belongs to the viewport. `Perspective` takes width divided by height and positive ordered distances. `Ortho` takes ordered left, right, bottom and top bounds, with a nonnegative near distance smaller than the far distance.

`Vec4.Put` and `Mat4.Put` write 16 or 64 bytes at a byte offset, in little-endian component order with no padding. An unaligned offset is valid. On `std.binary.Bounds` no byte changes, even at an extreme offset. Buffer alignment between records is the caller's responsibility. [Scene](../../Dogfoods/scene/src/renderer/passes.mk) uses this layout for both Direct3D and Vulkan with row-major HLSL.

All operations but those that take an arena use constant time and fixed local storage. The arithmetic functions among them carry `nosuspend noalloc`. The two checked stores carry `noalloc`. A `Vec3` has three components and does not include padding for a shader's four-component uniform slot.

## Check the conventions

Run `mk test --strict kits/geometry` from the repository root. The tests compare ray and raster coordinates at 512 pixel centers, intersect extreme scales, invert projections, check exact quarter turns and verify exact buffer contents. Run `mk test --fuzz fuzz_geometry --fuzztime 30s kits/geometry` to vary floating-point encodings, scene units and matrix coefficients, and the same with `fuzz_placement` for orientations, scales and mirrors. `go test -run TestGeometryExact ./std` compares transforms, rotations, projected pixels and area vectors with exact rational or 512-bit arithmetic. `go test -run TestGeometryOrient ./std` compares the predicates with integer arithmetic on 2.8 million rows of points, most of them nearly degenerate or at the ends of the `f64` range. `go test -run TestGeometryQuotient ./std` does the same for `Quotient` with 150,000 fractions, a third of them ties, and `go test -run TestGeometryPoints ./std` for places and planes made of 24,000 rows of points.
