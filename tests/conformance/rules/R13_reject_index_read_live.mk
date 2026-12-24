// verdict: reject E0504
// rule: R13
// note: the target's index is read after the right side, so a `mut` loan on what it reads must have ended with the right side: one that is used after the statement, or that the assigned value holds, has not
UsedAfter(): int {
    var n := 1
    var xs := [1, 2, 3]
    r := mut n
    xs[n] = *r // <- E0504
    *r = 2
    return xs[1]
}

CompoundUsedAfter(): int {
    var n := 1
    var xs := [1, 2, 3]
    r := mut n
    xs[n] += *r // <- E0504
    *r = 2
    return xs[1]
}

Of(a: mut int): &int {
    return &*a
}

ValueHolds(): int {
    var n := 1
    k := 3
    var xs := [&k, &k]
    r := mut n
    xs[n] = Of(r) // <- E0504
    return *xs[1]
}
