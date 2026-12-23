// Why: callers need the two geometry modules after moving a vendored project.
// What: TestGeometryKitClient checks precision, mutable storage and optional results.
// How: install, move the project and run with an empty Kit directory.

package std

import "testing"

func TestGeometryKitClient(t *testing.T) {
	check := vendoredKitClient(t, "geometry", "Geometry client", 4)
	t.Run("mixed", func(t *testing.T) {
		check(t, `import geometry
import geometry.raster

export Cross(v: geometry.Vec3): raster.Vec3 {
    return raster.Identity().Direction(v)
}
`, "E0301 type-mismatch: expected `geometry.raster.Vec3`, found `geometry.Vec3`")
	})
	t.Run("narrow", func(t *testing.T) {
		check(t, `import geometry.raster

export Position(x: f64): raster.Vec3 {
    return raster.V3(x, 0.0, 0.0)
}
`, "E0301")
	})
	t.Run("readonly", func(t *testing.T) {
		check(t, `import geometry.raster

export Write(buf: []u8) {
    raster.Identity().Put(buf, 0).Must()
}
`, "E0301")
	})
	t.Run("uninverted", func(t *testing.T) {
		check(t, `import geometry

export Local(place: &geometry.Affine, p: geometry.Vec3): geometry.Vec3 {
    return place.Inverse().Point(p)
}
`, "E0203 unknown-member: `?Affine` has no member `Point`")
	})
	t.Run("angle", func(t *testing.T) {
		check(t, `import geometry

export Place(p: geometry.Vec3, axis: geometry.Vec3): geometry.Affine {
    return geometry.Affine.New(p, geometry.Quat.Around(axis, 90.0), geometry.Splat(1.0))
}
`, "E0301")
	})
	t.Run("unresolved", func(t *testing.T) {
		check(t, `import geometry

export Miss(ray: geometry.Ray): f64 {
    return ray.Sphere(geometry.Splat(0.0), 1.0, 0.0, 10.0)
}
`, "E0301")
	})
}
