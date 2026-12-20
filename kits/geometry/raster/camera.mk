// Why: projected points must agree with CPU rays and the shader depth test.
// What: checked view, perspective and orthographic matrices.
// How: right-handed coordinates look down -Z. Near maps to zero and far
// to one. The viewport determines whether the image's Y axis is flipped.

import std.math

Checked(m: Mat4): ?Mat4 {
    for i in 0..16 {
        if !math.IsFiniteF32(m.m[i]) {
            return none
        }
    }
    return some(m)
}

/// Right-handed view matrix. Returns none for a collapsed view, a zero
/// or nearly parallel up direction, or a non-finite result. O(1), no allocation.
export nosuspend noalloc LookAt(eye: Vec3, target: Vec3, up: Vec3): ?Mat4 {
    f := target.Sub(eye).Unit()
    side := f.Cross(up.Unit())
    if !(side.Dot(side) > 1e-12) {
        return none
    }
    s := side.Unit()
    u := s.Cross(f)
    return Checked(Mat4(m: [
        s.x, s.y, s.z, -s.Dot(eye),
        u.x, u.y, u.z, -u.Dot(eye),
        -f.x, -f.y, -f.z, f.Dot(eye),
        0.0, 0.0, 0.0, 1.0,
    ]))
}

/// Perspective for vertical degrees in (0, 180), width/height aspect
/// and finite distances 0 < near < far. Invalid inputs or a collapsed
/// projection return none. O(1), no allocation.
export nosuspend noalloc Perspective(fov_deg: f32, aspect: f32, near: f32, far: f32): ?Mat4 {
    if !(fov_deg > 0.0 && fov_deg < 180.0 && aspect > 0.0 && near > 0.0 && near < far) {
        return none
    }
    rad := fov_deg * (3.14159265 / 180.0)
    half_tan := math.TanF32(rad * 0.5)
    if !(half_tan > 0.0) {
        return none
    }
    f := 1.0 / half_tan
    q := far / (near - far)
    if !(f / aspect > 0.0) {
        return none
    }
    return Checked(Mat4(m: [
        f / aspect, 0.0, 0.0, 0.0,
        0.0, f, 0.0, 0.0,
        0.0, 0.0, q, near * q,
        0.0, 0.0, -1.0, 0.0,
    ]))
}

/// Orthographic projection of ordered extents and distances 0 <= near < far.
/// Invalid inputs or an unrepresentable projection return none. O(1), no allocation.
export nosuspend noalloc Ortho(
    left: f32, right: f32, bottom: f32, top: f32, near: f32, far: f32,
): ?Mat4 {
    if !(left < right && bottom < top && near >= 0.0 && near < far) {
        return none
    }
    // Differences and sums of opposing bounds can exceed f32.
    rl := f64(right) - f64(left)
    tb := f64(top) - f64(bottom)
    nf := f64(near) - f64(far)
    sx := Narrow(2.0 / rl) else return none
    sy := Narrow(2.0 / tb) else return none
    sz := Narrow(1.0 / nf) else return none
    tx := Narrow(-(f64(right) + f64(left)) / rl) else return none
    ty := Narrow(-(f64(top) + f64(bottom)) / tb) else return none
    tz := Narrow(f64(near) / nf) else return none
    if sx == 0.0 || sy == 0.0 || sz == 0.0 {
        return none
    }
    return some(Mat4(m: [
        sx, 0.0, 0.0, tx,
        0.0, sy, 0.0, ty,
        0.0, 0.0, sz, tz,
        0.0, 0.0, 0.0, 1.0,
    ]))
}
