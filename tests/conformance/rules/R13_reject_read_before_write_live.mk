// verdict: reject E0502
// rule: R13
// note: reading the right side first does not end a loan that is used after the write, or that the assigned value itself holds
struct Look {
    n: int
    at: &int
}

UsedAfter(): int {
    var n := 1
    r := &n
    n = *r + 1 // <- E0502
    return *r
}

InLoop(): int {
    var n := 1
    var last := 0
    r := &n
    for i in 0..3 {
        last = *r
        n = *r + i // <- E0502
    }
    return last
}

ValueHolds(): int {
    k := 1
    var v := Look(n: 2, at: &k)
    v = Look(n: 3, at: &v.n) // <- E0502
    return *v.at
}

SliceHeld(): int {
    var xs := [1, 2]
    s := xs[..]
    xs[0] = s[1] // <- E0502
    return s[0]
}
