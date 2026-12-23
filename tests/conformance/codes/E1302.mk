// verdict: reject E1302
import std.gpu

struct BadUniform {
    a: f32
    b: gpu.Vec4f
}

shader compute(64, 1, 1) BadLayout(
    u: gpu.Uniform[0, 0, BadUniform], // <- E1302
) {
    _ = u.Get()
}
