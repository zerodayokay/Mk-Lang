// verdict: reject E0306
// note: a pattern that takes every value of the type asks nothing
struct Size {
    w: int
    h: int
}

Whole(s: Size): bool {
    return s is Size(w: _, h: _) // <- E0306
}
