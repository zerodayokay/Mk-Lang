// verdict: reject E1304
gpu Fact(n: u32): u32 { // <- E1304
    if n <= 1 {
        return 1
    }
    return n * Fact(n - 1)
}
