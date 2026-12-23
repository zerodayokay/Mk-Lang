// Why: constructing a basis and applying a field of view per sample wastes work.
// What: a right-handed camera that emits pinhole and thin-lens rays, and
// projects points back to pixels.
// How: precompute the upper left corner and the two unit pixel steps on the
// focus plane. The caller controls the sample positions and the lens offsets.

import std.math

/// A right-handed perspective frame. Coordinates start at the upper left
/// edge of pixel (0, 0), increasing right and down.
export struct Camera {
    eye: Vec3
    corner: Vec3
    across: Vec3
    down: Vec3
    right: Vec3
    up: Vec3
}

/// Looks from eye toward target with a vertical field of view in degrees.
/// Returns none for a non-finite or collapsed frame, parallel up, a field
/// outside (0, 180), or nonpositive image dimensions or focus distance.
/// O(1), no allocation.
export nosuspend noalloc Camera.New(
    eye: Vec3, target: Vec3, up: Vec3, fov: f64,
    width: int, height: int, focus: f64,
): ?Camera {
    if width < 1 || height < 1 || !(focus > 0.0 && math.IsFinite(focus) && fov > 0.0 && fov < 180.0) {
        return none
    }
    back := eye.Sub(target).Unit()
    side := up.Unit().Cross(back)
    if !side.IsFinite() || side.Len() <= 1e-14 {
        return none
    }
    right := side.Unit()
    vertical := back.Cross(right)
    aspect := Cast[f64](width) / Cast[f64](height)
    half_h := math.Tan(fov * math.Pi / 360.0)
    across := right.Scale(2.0 * (aspect * half_h) * focus)
    down := vertical.Scale(-2.0 * half_h * focus)
    // Stay in coordinates relative to the eye. Adding a one-unit focus
    // distance to a large world position can lose the entire displacement.
    center := back.Scale(-focus)
    corner := center.Sub(across.Scale(0.5)).Sub(down.Scale(0.5))
    dx := across.Scale(1.0 / Cast[f64](width))
    dy := down.Scale(1.0 / Cast[f64](height))
    if !corner.IsFinite() || !(half_h > 0.0) || center.Len() == 0.0 || dx.Len() == 0.0 || dy.Len() == 0.0 {
        return none
    }
    return some(Camera(eye, corner, across: dx, down: dy, right, up: vertical))
}

/// Returns the ray through pixel coordinates (x, y) from a lens offset
/// in world units along camera right and up. Use (0, 0) for the pinhole
/// and add 0.5 to both pixel indices for a center sample. O(1), no allocation.
export nosuspend noalloc Camera.RayAt(&self, x: f64, y: f64, lens_x: f64, lens_y: f64): Ray {
    target := self.corner.Add(self.across.Scale(x)).Add(self.down.Scale(y))
    offset := self.right.Scale(lens_x).Add(self.up.Scale(lens_y))
    return Ray(origin: self.eye.Add(offset), dir: target.Sub(offset).Unit())
}

/// Pixel coordinates where the pinhole sees `p`, the inverse of RayAt with a
/// zero lens offset. Points outside the image give coordinates outside it.
/// Returns none for a point level with or behind the eye, or for a non-finite
/// point or result. O(1), no allocation.
export nosuspend noalloc Camera.Project(&self, p: Vec3): ?(x: f64, y: f64) {
    // The distance cancels, so an extreme separation needs only its direction.
    d := Separation(p, self.eye).part
    back := self.right.Cross(self.up)
    depth := -d.Dot(back)
    if !(depth > 0.0) {
        return none
    }
    focus := -self.corner.Dot(back)
    offset := d.Scale(focus / depth).Sub(self.corner)
    x := offset.Dot(self.right) / self.across.Dot(self.right)
    y := offset.Dot(self.up) / self.down.Dot(self.up)
    return if math.IsFinite(x) && math.IsFinite(y) { some((x, y)) } else { none }
}
