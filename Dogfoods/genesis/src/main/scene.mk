// Why: the debris must pass behind the dark hemisphere and in front of the lit one.
// What: Scene composes the star field, orbital plane, planetary surface and rim.
// How: intersect the unit sphere and the inclined disc in camera space and use
// a pixel-sized transition at the limbs to keep the silhouette stable in motion.

import std.gpu

gpu Scene(x: f32, y: f32, phase: f32, pixel: f32): gpu.Vec3f {
    birth := gpu.SmoothStep(0.042, 0.365, phase)
    heat := 1.0 - gpu.SmoothStep(0.33, 0.67, phase)
    fly := gpu.SmoothStep(0.32, 0.59, phase) - gpu.SmoothStep(0.65, 0.98, phase)
    cx := -0.104 + 0.38 * phase - 0.51 * fly
    cy := 0.02 - 0.83 * fly
    scale := 0.68 + 0.09 * phase + 1.15 * fly
    u := (x - cx) / scale
    v := (y - cy) / scale
    radius := gpu.Sqrt(u * u + v * v)
    globe := 0.046 + 0.954 * birth
    r := radius / globe
    sun := gpu.V3(-0.97, 0.59, -0.52 + phase * 1.13).Normalize()
    glow := Sun(u + 1.22 + 0.57 * phase, v - 0.62, 0.97 - 0.58 * phase)
    space := Galaxy(x - 0.15 * phase, y + 0.06 * phase, pixel) + glow
    disc := Disc(u, v, phase, heat, pixel / scale, globe)
    ring := gpu.V3(disc.x, disc.y, disc.z)
    alpha := disc.w * (1.0 - 0.41 * gpu.SmoothStep(0.19, 0.6, phase))
    var col := space
    if r <= 1.0 {
        z := gpu.Sqrt(gpu.Max(0.0, 1.0 - r * r))
        n := gpu.V3(u / globe, v / globe, z)
        skin := World(n, sun, phase, heat)
        col = Blend(col, skin, gpu.SmoothStep(0.0, pixel / scale, globe - radius))
    }
    col = Blend(col, ring, alpha)
    outer := gpu.Max(0.0, r - 1.0)
    light := gpu.Saturate((u * sun.x + v * sun.y) / gpu.Max(radius, 0.001) + 0.24)
    rim := gpu.Exp(-outer * 62.0) * 0.72 + gpu.Exp(-outer * 12.0) * 0.19
    air := Blend(gpu.V3(0.14, 0.50, 1.0), gpu.V3(1.0, 0.24, 0.029), heat)
    col = col + air * (rim * (0.12 + light) * gpu.SmoothStep(0.974, 1.001, r))
    core := gpu.Exp(-radius * (4.2 + 17.0 * birth)) * (1.0 - birth)
    col = col + gpu.V3(1.95, 1.25, 0.72) * core
    col = col * (1.0 - 0.064 * (x * x + y * y))
    return gpu.V3(Shoulder(col.x), Shoulder(col.y), Shoulder(col.z))
}

// Compress only the highlights so the dark side keeps its contrast.
gpu Shoulder(x: f32): f32 {
    return gpu.Min(x, 0.72) + 0.28 * (1.0 - gpu.Exp(-gpu.Max(x - 0.72, 0.0) * 3.57))
}
