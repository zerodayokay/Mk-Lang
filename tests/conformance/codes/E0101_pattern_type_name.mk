// verdict: reject E0101
// note: a type is no pattern, in a match as in a test
Kind(k: int): int {
    match k {
        int { return 1 } // <- E0101
    }
}
