// Why: a spherical surface must not reveal a seam at the meridian.
// What: repeatable lattice noise, a rotating octave basis and colour helpers.
// How: hash integer corners in three dimensions and interpolate in object space.

import std.gpu

gpu Hash(code: u32): f32 {
    a := (code ^ (code >> 16)) *% 0x7FEB352D
    b := (a ^ (a >> 15)) *% 0x846CA68B
    return Cast[f32](b >> 8) * (1.0 / 16777216.0)
}

gpu Cell(x: f32, y: f32): u32 {
    return gpu.I32ToBits(gpu.TruncF32ToI32(x)) +% (gpu.I32ToBits(gpu.TruncF32ToI32(y)) *% 65537)
}

gpu Curve(x: f32): f32 {
    return x * x * (3.0 - 2.0 * x)
}

gpu Layer(h: u32, x: f32, y: f32): f32 {
    a := gpu.Mix(Hash(h), Hash(h +% 1), x)
    b := gpu.Mix(Hash(h +% 65537), Hash(h +% 65538), x)
    return gpu.Mix(a, b, y)
}

gpu Noise(p: gpu.Vec3f): f32 {
    ix := gpu.Floor(p.x)
    iy := gpu.Floor(p.y)
    iz := gpu.Floor(p.z)
    x := Curve(p.x - ix)
    y := Curve(p.y - iy)
    z := Curve(p.z - iz)
    h := Cell(ix, iy) +% (gpu.I32ToBits(gpu.TruncF32ToI32(iz)) *% 0x9E3779B9)
    return gpu.Mix(Layer(h, x, y), Layer(h +% 0x9E3779B9, x, y), z)
}

gpu Fractal(pos: gpu.Vec3f, steps: u32): f32 {
    var p := pos
    var sum: f32 = 0.0
    var gain: f32 = 0.53
    for i in 0..steps {
        _ = i
        sum = sum + gain * Noise(p)
        // Rotate between octaves so adjacent mountain ridges need not line up.
        p = gpu.V3(0.80 * p.y + 0.60 * p.z, -0.80 * p.x + 0.36 * p.y - 0.48 * p.z,
            -0.60 * p.x - 0.48 * p.y + 0.64 * p.z) * 2.08 + gpu.V3(7.1, 3.7, 1.9)
        gain = gain * 0.51
    }
    return sum
}

gpu Turn(p: gpu.Vec3f, radians: f32): gpu.Vec3f {
    c := gpu.Cos(radians)
    s := gpu.Sin(radians)
    return gpu.V3(p.x * c + p.z * s, p.y, p.z * c - p.x * s)
}

gpu Blend(a: gpu.Vec3f, b: gpu.Vec3f, t: f32): gpu.Vec3f {
    return a + (b - a) * t
}

gpu Billow(p: gpu.Vec3f): gpu.Vec3f {
    return gpu.V3(Fractal(p, 4), Fractal(p + gpu.V3(9.2, 0.1, 1.8), 4),
        Fractal(p + gpu.V3(2.1, 4.7, 3.4), 4)) - gpu.V3(0.5, 0.5, 0.5)
}
