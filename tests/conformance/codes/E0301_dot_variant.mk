// verdict: reject E0301
// note: a .Variant converts nothing: no some, no borrow, no number
enum Color {
    Red
    Green
}

Maybe(c: ?Color) {
}

Look(c: &Color) {
}

Run[T](t: T): T {
    n: int = .Red // <- E0301
    _ = n
    Maybe(.Red) // <- E0301
    Look(.Red) // <- E0301
    _ = 1 == .Red // <- E0301
    _ = t
    return .Red // <- E0301
}
