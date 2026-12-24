// verdict: reject E0504
// rule: R13
// note: reading through an exclusive reference before a shared borrow does not end the reference when it is used again, and an argument read before the reference's own read still meets it
Sum(a: int, b: &int): int {
    return a + *b
}

Add(a: int, b: int): int {
    return a + b
}

UsedAgain(): int {
    var n := 5
    r := mut n
    *r = 6
    k := Sum(*r, &n) // <- E0504
    *r = 7
    return k
}

ReadFirst(): int {
    var n := 5
    r := mut n
    *r = 6
    return Add(n, *r) // <- E0504
}
