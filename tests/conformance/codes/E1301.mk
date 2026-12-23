// verdict: reject E1301
HostOnly(x: f32): f32 {
    return x + 1.0
}

gpu BadGpu(x: f32): f32 {
    return HostOnly(x) // <- E1301
}
