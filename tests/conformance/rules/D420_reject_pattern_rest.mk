// verdict: ok
// rule: D-420
// note: a destructured loop variable accepts .. for non-linear omitted fields
Sum(xs: [](a: int, b: int)): int {
    var s := 0
    for (a, ..) in xs {
        s += a
    }
    return s
}
