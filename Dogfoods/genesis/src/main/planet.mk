// Why: altitude, snow, lava and shorelines must follow the same rotating planet.
// What: a ridged height field, water, volcanic rock and an advected cloud deck.
// How: use a warped solid field and take a small step towards the sun for relief.

import std.gpu

gpu Terrain(p: gpu.Vec3f): f32 {
    base := Fractal(p * 2.42, 8)
    ridges := 1.0 - gpu.Abs(2.0 * Fractal(p * 13.7, 6) - 1.0)
    return base + 0.12 * ridges * ridges - 0.08
}

gpu Cloud(p: gpu.Vec3f, time: f32): f32 {
    lat := p.y
    w := Turn(p, time * 0.29 + 0.23 * gpu.Sin(6.0 * lat))
    veil := w * 4.6 + Billow(w * 3.8) * 1.65
    return gpu.SmoothStep(
        0.501,
        0.76,
        Fractal(veil * 2.0, 8),
    ) * gpu.SmoothStep(0.26, 0.56, Fractal(w * 4.5, 5))
}

gpu World(n: gpu.Vec3f, sun: gpu.Vec3f, time: f32, heat: f32): gpu.Vec3f {
    axis := gpu.V3(0.953 * n.x - 0.303 * n.y, 0.303 * n.x + 0.953 * n.y, n.z)
    spin := time * 2.05 - 0.64
    p := Turn(axis, spin)
    l := Turn(gpu.V3(0.953 * sun.x - 0.303 * sun.y, 0.303 * sun.x + 0.953 * sun.y, sun.z), spin)
    elevation := p + Billow(p * 3.6) * 0.21
    h := Terrain(elevation)
    ahead := Terrain(elevation + (l - p * l.Dot(p)) * 0.0024)
    relief := gpu.Clamp((h - ahead) * 23.0, -0.53, 0.63)
    height := h - 0.582 + 0.23 * heat
    land := gpu.SmoothStep(-0.004, 0.004, height)
    light := n.Dot(sun)
    day := gpu.SmoothStep(-0.14, 0.09, light)
    sunlit := gpu.Sqrt(gpu.Saturate(light + 0.03))
    facing := gpu.Max(n.z, 0.0)
    edge := 1.0 - facing
    ice := gpu.SmoothStep(0.76, 0.94, gpu.Abs(p.y) + 0.38 * height + 0.09 * relief)
    sand := gpu.V3(0.71, 0.49, 0.28)
    woodland := gpu.V3(0.19, 0.36, 0.23)
    zones := Fractal(p * 5.2, 6) - 0.31 * gpu.Abs(p.y)
    soil := Blend(woodland, sand, gpu.SmoothStep(0.333, 0.64, zones))
    hills := Blend(soil, gpu.V3(0.38, 0.31, 0.25), gpu.SmoothStep(0.08, 0.17, height))
    snow := gpu.SmoothStep(0.145, 0.23, height + 0.061 * relief + 0.04 * gpu.Abs(p.y))
    rock := Blend(hills, gpu.V3(0.94, 0.94, 0.93), snow) * (1.0 + relief)
    depths := gpu.V3(0.023, 0.105, 0.19)
    shelf := gpu.V3(0.06, 0.49, 0.54)
    ocean := Blend(depths, shelf, 0.75 * gpu.Exp(-gpu.Abs(height) * 42.0))
    albedo := Blend(Blend(ocean, rock, land), gpu.V3(0.85, 0.90, 0.94), ice)
    half := (sun + gpu.V3(0.0, 0.0, 1.0)).Normalize()
    gloss := gpu.Pow(gpu.Saturate(n.Dot(half)), 107.0)
    glint := gpu.V3(1.0, 0.83, 0.61) * (gloss * (1.0 - land) * (0.72 + 0.24 * relief))
    cloud := Cloud(p, time)
    shadow := Cloud(p + l * 0.011, time)
    earth := Blend((albedo + glint) * (1.0 - 0.58 * shadow), gpu.V3(1.03, 1.02, 1.01), cloud)
    molten := gpu.Abs(Fractal(elevation * 6.0, 7) - 0.539)
    active := gpu.Exp(-molten * (105.0 - 85.0 * heat)) + gpu.Exp(-gpu.Abs(height + 0.06) * 20.0)
    magma := gpu.V3(
        1.55,
        0.28,
        0.019,
    ) * active + gpu.V3(0.52, 0.75, 0.38) * (0.62 * active * active)
    stone := gpu.V3(0.28, 0.173, 0.137) * (1.0 + relief)
    surface := Blend(earth, stone, heat) * (0.047 + sunlit * day) + magma * (heat * heat)
    air := Blend(gpu.V3(0.11, 0.42, 0.98), gpu.V3(0.93, 0.19, 0.025), heat)
    scattering := air * ((0.056 + 0.41 * edge * edge) * day + gpu.Pow(edge, 4.0) * 0.31)
    amber := gpu.V3(0.96, 0.28, 0.063) * (gpu.Exp(-gpu.Abs(light) * 11.0) * (0.17 + 0.28 * cloud))
    return surface + scattering + amber + gpu.V3(0.009, 0.012, 0.028)
}
