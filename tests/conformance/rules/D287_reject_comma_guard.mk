// verdict: reject E1101
// rule: D-287
// note: the else of a comma list runs whichever part failed, so it proves no CPU feature, and neither does a part before the guard
import std.simd

Twice(v: simd.Vec[f32, 8]): simd.Vec[f32, 8] cpu "avx2" {
    return v + v
}

export Comma(v: simd.Vec[f32, 8], n: int): simd.Vec[f32, 8] {
    if n > 1, simd.Cpu().Has("avx2") {
        return v
    } else {
        return Twice(v) // <- E1101
    }
}

export Negated(v: simd.Vec[f32, 8], n: int): simd.Vec[f32, 8] {
    if !simd.Cpu().Has("avx2"), n > 1 {
        return v
    }
    return Twice(v) // <- E1101
}
