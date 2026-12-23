// Why: distant light and nearby debris have different parallax and apparent sizes.
// What: a galactic dust lane, stars, a sun and an inclined accretion disc.
// How: sample persistent cells for the stars and shear the disc by orbital radius.

import std.gpu

gpu Stars(x: f32, y: f32, frequency: f32, pixel: f32, seed: u32): gpu.Vec3f {
    sx := x * frequency
    sy := y * frequency
    cell := Cell(gpu.Floor(sx), gpu.Floor(sy)) +% seed
    brightness := Hash(cell)
    dx := gpu.Fract(sx) - 0.2 - 0.6 * Hash(cell +% 73)
    dy := gpu.Fract(sy) - 0.2 - 0.6 * Hash(cell +% 287)
    size := frequency * (pixel * 0.43 + brightness * 0.00055)
    r := (dx * dx + dy * dy) / (size * size)
    intensity := gpu.Pow(brightness, 9.0) * (gpu.Exp(-r) + 0.11 * gpu.Exp(-0.06 * r))
    return Blend(gpu.V3(0.52, 0.72, 1.0), gpu.V3(1.0, 0.83, 0.61), Hash(cell +% 3)) * intensity
}

gpu Galaxy(x: f32, y: f32, pixel: f32): gpu.Vec3f {
    pos := gpu.V3(x * 1.1, y * 2.4 - x * 0.72, 8.9)
    p := pos + Billow(pos * 1.5) * 0.95
    wisps := Fractal(p * 3.2, 8)
    shade := Fractal(p * 5.8, 7)
    band := gpu.Exp(-0.97 * gpu.Abs(p.y + 0.4))
    noise := gpu.Max(wisps - 0.23, 0.0)
    amount := noise * noise * band * (1.0 - gpu.SmoothStep(0.46, 0.75, shade))
    colour := Blend(
        gpu.V3(0.16, 0.47, 0.91),
        gpu.V3(0.97, 0.45, 0.28),
        gpu.SmoothStep(0.4, 0.66, wisps),
    )
    stars := Stars(x, y, 36.0, pixel, 7) * 1.4 + Stars(x, y, 94.0, pixel, 79) * (0.13 + band * 0.45)
    return gpu.V3(
        0.009,
        0.017,
        0.041,
    ) + gpu.V3(0.017, 0.031, 0.063) * band + colour * (1.73 * amount) + stars
}

gpu Sun(x: f32, y: f32, strength: f32): gpu.Vec3f {
    d := gpu.Sqrt(x * x + y * y)
    white := gpu.V3(1.0, 0.98, 0.87)
    gold := gpu.V3(1.0, 0.53, 0.22)
    corona := 0.15 * gpu.Exp(-d * 2.4) + 0.62 * gpu.Exp(-d * 7.8)
    flare := 0.32 * gpu.Exp(-gpu.Abs(y) * 125.0 - gpu.Abs(x) * 3.0)
    photosphere := 1.0 - gpu.SmoothStep(0.056, 0.061, d)
    return (gold * corona + white * (1.2 * photosphere + 1.45 * gpu.Exp(-d * 22.0) + flare)) * strength
}

gpu Disc(x: f32, y: f32, time: f32, heat: f32, pixel: f32, globe: f32): gpu.Vec4f {
    // Deproject the tilted ring onto its orbital plane.
    u := x * 0.9659 + y * 0.2588
    v := (y * 0.9659 - x * 0.2588) / (0.31 - 0.13 * time)
    r := gpu.Sqrt(u * u + v * v)
    if r < 0.12 || r > 2.9 { return gpu.V4(0.0, 0.0, 0.0, 0.0) }
    // At a common image coordinate a point in the ring is in front of
    // the globe only on the near half and outside the sphere in 3D.
    if r <= globe || (v >= 0.0 && x * x + y * y < globe * globe) {
        return gpu.V4(0.0, 0.0, 0.0, 0.0)
    }
    inv := 1.0 / gpu.Max(r, 0.32)
    angle := time * 8.3 * gpu.Sqrt(inv * inv * inv)
    a := gpu.Cos(angle)
    b := gpu.Sin(angle)
    p := gpu.V3((a * u - b * v) * inv, (a * v + b * u) * inv, r)
    clump := Fractal(gpu.V3(p.x * 2.2, p.y * 2.2, r * 11.0), 6)
    grain := Noise(gpu.V3(p.x * 54.0, p.y * 54.0, r * 144.0))
    wave := Noise(gpu.V3(r * 64.0, 8.2, 1.2))
    edge := gpu.SmoothStep(0.14, 0.26, r) * (1.0 - gpu.SmoothStep(1.3, 2.68, r))
    gap := 1.0 - 0.91 * gpu.SmoothStep(1.48, 1.503, r) * (1.0 - gpu.SmoothStep(1.554, 1.566, r))
    dust := (0.12 + 1.12 * clump) * (0.29 + wave * 0.83) * edge * gap
    sparks := Pebbles(u, v, r, time, pixel) * edge * gap
    gold := gpu.V3(1.1, 0.57, 0.23)
    ice := gpu.V3(0.45, 0.68, 0.89)
    col := Blend(ice, gold, heat) * (0.40 + dust * 0.50 + sparks * 1.4 + 0.14 * grain)
    return gpu.V4(col.x, col.y, col.z, gpu.Saturate(dust * (0.62 + heat * 0.61) + sparks * 0.56))
}

// Circular trajectories have angular speed proportional to radius^(-3/2).
// Invert the orbit to find the nearby particles without a per-pixel search
// of the whole disc. A fixed seed gives each lane a persistent phase.
gpu Pebbles(u: f32, v: f32, r: f32, time: f32, pixel: f32): f32 {
    spacing: f32 = 0.018
    tau: f32 = 6.2831853
    angle := gpu.Atan2(v, u)
    var light: f32 = 0.0
    for j in 0..3 {
        row := gpu.Floor(r / spacing) + Cast[f32](j) - 1.0
        orbit := (row + 0.5) * spacing
        omega := 6.1 / gpu.Sqrt(orbit * orbit * orbit)
        seed := gpu.TruncF32ToU32(row) *% 3677
        arc := (angle - time * omega) / tau + Hash(seed)
        cell := gpu.Fract(arc) * 320.0
        index := seed +% gpu.TruncF32ToU32(cell)
        dphi := (gpu.Fract(cell) - 0.19 - 0.62 * Hash(index +% 907)) * (tau / 320.0)
        dr := r - orbit
        dx := dr * u / r - v * dphi
        dy := (dr * v / r + u * dphi) * (0.31 - 0.13 * time)
        size := 0.00072 + 0.0017 * Hash(index +% 493)
        width := size * size + 0.21 * pixel * pixel
        light = light + gpu.Exp(-(dx * dx + dy * dy) / width) * (size * size / width) * Hash(index)
    }
    return light
}
