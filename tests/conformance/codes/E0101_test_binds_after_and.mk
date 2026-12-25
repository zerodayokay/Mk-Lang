// verdict: reject E0101
// needs: names
// note: a test that names a part of its subject stands alone in an `if` or in its comma list; the proven fix of `&&` is a comma
enum Shape {
    Circle(r: int)
    Empty
}

And(s: Shape, on: bool): int {
    if on && s is .Circle(r) { // <- E0101
        return r
    }
    return 0
}

Argument(s: Shape): bool {
    return !(s is .Circle(r)) // <- E0101
}
