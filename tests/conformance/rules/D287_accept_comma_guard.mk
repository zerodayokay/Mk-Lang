// verdict: ok
// rule: D-287
// note: a part that asks for a CPU feature proves it for the parts after it and for the block, as `&&` and a nested if do
import std.simd

Twice(v: simd.Vec[f32, 8]): simd.Vec[f32, 8] cpu "avx2" {
    return v + v
}

export Comma(v: simd.Vec[f32, 8], count: ?int): simd.Vec[f32, 8] {
    if n := count, simd.Cpu().Has("avx2"), n > 1 {
        return Twice(v)
    }
    return v
}
