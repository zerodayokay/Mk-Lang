// Why: vector comparisons run inside allocation-free, non-suspending kernels.
// What: prove both promises through loads, operators and mask extraction.
// How: use a checked slice load and compare the four-bit result.
nosuspend noalloc PositiveBits(xs: []f32): u64 {
    v := Vec[f32, 4].FromSlice(xs, 0)
    return (v > Vec[f32, 4].Splat(0.0)).Bits()
}

test "SIMD effects survive vector and mask operations" {
    xs := [f32(1), -2.0, 3.0, 0.0]
    Assert(PositiveBits(xs[..]) == 5)
}
