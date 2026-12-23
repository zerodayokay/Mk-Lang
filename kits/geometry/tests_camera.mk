// Why: tracing a ray and projecting a point must agree on the same pixel.
// What: handedness, image axes, thin-lens focus, projection back to pixels and
// precision boundaries.
// How: intersect a ray with a known focus plane and independently invert
// the GPU transform at several pixel centers.

import std.math
import raster

test "Geometry camera lens offsets converge on the same sample" {
    eye := V3(0.0, 0.0, 2.0)
    zero := Splat(0.0)
    up := V3(0.0, 1.0, 0.0)
    camera := Camera.New(eye, zero, up, 90.0, 4, 2, 2.0).Must()
    center := camera.RayAt(2.0, 1.0, 0.0, 0.0)
    Assert(center.dir.Sub(V3(0.0, 0.0, -1.0)).Len() < 1e-14)
    for lens in [-0.2, 0.0, 0.4] {
        r := camera.RayAt(0.5, 0.5, lens, -lens)
        t := r.Plane(zero, V3(0.0, 0.0, 1.0), 0.0, math.Inf).Must()
        Assert(r.At(t).Sub(V3(-3.0, 1.0, 0.0)).Len() < 1e-13)
        Assert(r.origin.x == lens && r.origin.y == -lens)
        Assert(math.Abs(r.dir.Len() - 1.0) < 1e-14)
    }
    Assert(Basis.Yaw(90.0).World(V3(0.0, 0.0, 1.0)).Sub(V3(1.0, 0.0, 0.0)).Len() < 1e-14)
}

test "Geometry ray directions are independent of a large camera translation" {
    up := V3(0.0, 1.0, 0.0)
    for k in [0.0, 1e20] {
        eye := V3(k, k, k)
        target := V3(k, k, k - 1e8)
        camera := Camera.New(eye, target, up, 90.0, 2, 2, 1.0).Must()
        d := camera.RayAt(0.5, 0.5, 0.0, 0.0).dir
        Assert(d.Sub(V3(-0.5, 0.5, -1.0).Unit()).Len() < 1e-14)
    }
}

test "Geometry camera requires a finite non-degenerate frame" {
    eye := V3(0.0, 0.0, 1.0)
    zero := Splat(0.0)
    up := V3(0.0, 1.0, 0.0)
    for v in [zero, eye, Splat(math.Nan), Splat(math.Inf)] {
        Assert(Camera.New(eye, zero, v, 45.0, 8, 6, 1.0).IsNone())
    }
    Assert(Camera.New(eye, eye, up, 45.0, 8, 6, 1.0).IsNone())
    Assert(Camera.New(eye, zero, up, 180.0, 8, 6, 1.0).IsNone())
    Assert(Camera.New(eye, zero, up, 45.0, 0, 6, 1.0).IsNone())
    Assert(Camera.New(eye, zero, up, 45.0, 8, -1, 1.0).IsNone())
    Assert(Camera.New(eye, zero, up, 45.0, 8, 6, 0.0).IsNone())
    Assert(Camera.New(eye, zero, up, 45.0, 8, 6, math.Inf).IsNone())
}

test "Geometry tracing and raster projection agree at pixel centers" {
    eye := V3(2.0, 3.0, 4.0)
    c := Camera.New(eye, Splat(0.0), V3(0.0, 1.0, 0.0), 60.0, 32, 16, 4.0).Must()
    camera := raster.LookAt(
        raster.V3(2.0, 3.0, 4.0),
        raster.V3(0.0, 0.0, 0.0),
        raster.V3(0.0, 1.0, 0.0),
    ).Must()
    transform := raster.Perspective(60.0, 2.0, 0.5, 20.0).Must().Mul(camera)
    inv := transform.Inverse().Must()
    for j in 0..16 {
        for i in 0..32 {
            x := Cast[f64](i) + 0.5
            y := Cast[f64](j) + 0.5
            ray := c.RayAt(x, y, 0.0, 0.0)
            p := ray.At(5.0)
            screen := transform.Point(raster.V3(
                Cast[f32](p.x),
                Cast[f32](p.y),
                Cast[f32](p.z),
            )).Must()
            Assert(math.Abs((1.0 + f64(screen.x)) * 16.0 - x) < 1e-5)
            Assert(math.Abs((1.0 - f64(screen.y)) * 8.0 - y) < 1e-5)
            q := inv.Point(raster.V3(
                Cast[f32](x / 16.0 - 1.0),
                Cast[f32](1.0 - y / 8.0),
                0.5,
            )).Must()
            d := V3(f64(q.x), f64(q.y), f64(q.z)).Sub(eye).Unit()
            Assert(d.Sub(ray.dir).Len() < 2e-6)
            pixel := c.Project(p).Must()
            Assert(math.Abs(pixel.x - x) < 1e-12 && math.Abs(pixel.y - y) < 1e-12)
        }
    }
}

test "Geometry projection finds the pixel of a point by hand" {
    // Half the height is one unit at distance one, and a pixel is one unit at
    // distance two.
    eye := V3(0.0, 0.0, 2.0)
    camera := Camera.New(eye, Splat(0.0), V3(0.0, 1.0, 0.0), 90.0, 8, 4, 5.0).Must()
    for (p, x, y) in [
        (p: V3(0.0, 0.0, 0.0), x: 4.0, y: 2.0),
        (p: V3(1.0, 0.0, 0.0), x: 5.0, y: 2.0),
        (p: V3(0.0, 1.0, 0.0), x: 4.0, y: 1.0),
        (p: V3(-4.0, 2.0, 0.0), x: 0.0, y: 0.0),
        (p: V3(6.0, -8.0, -2.0), x: 7.0, y: 6.0),
        (p: V3(-20.0, 0.0, 1.0), x: -36.0, y: 2.0),
    ] {
        pixel := camera.Project(p).Must()
        Assert(math.Abs(pixel.x - x) < 1e-13 && math.Abs(pixel.y - y) < 1e-13)
    }
    behind := [eye, V3(5.0, 1.0, 2.0), V3(0.0, 0.0, 3.0), Splat(math.Nan), V3(0.0, 0.0, -math.Inf)]
    for p in behind {
        Assert(camera.Project(p).IsNone())
    }
}

test "Geometry projection depends on direction at any distance" {
    up := V3(0.0, 1.0, 0.0)
    for focus in [1e-100, 1.0, 1e100] {
        camera := Camera.New(Splat(0.0), V3(1.0, -2.0, -3.0), up, 35.0, 640, 480, focus).Must()
        for (x, y) in [
            (x: 0.0, y: 0.0),
            (x: 17.25, y: 400.5),
            (x: 639.5, y: 0.5),
            (x: -100.0, y: 900.0),
        ] {
            dir := camera.RayAt(x, y, 0.0, 0.0).dir
            for distance in [1e-300, 1e-20, 1.0, 1e20, 1.6e308] {
                pixel := camera.Project(dir.Scale(distance)).Must()
                Assert(math.Abs(pixel.x - x) < 1e-11 && math.Abs(pixel.y - y) < 1e-11)
            }
        }
    }
    // The separation of the eye and the point exceeds f64.
    k := 1.6e308
    far := Camera.New(V3(0.0, 0.0, k), V3(0.0, 0.0, 0.5 * k), up, 90.0, 2, 2, 1.0).Must()
    pixel := far.Project(V3(k, 0.0, -k)).Must()
    Assert(math.Abs(pixel.x - 1.5) < 1e-15 && math.Abs(pixel.y - 1.0) < 1e-15)
}
