// verdict: reject E0203
// note: a .Variant names a variant of the expected enum, not its functions
enum Color {
    Red
    Green
}

Color.Default(): Color {
    return .Red
}

Take(c: Color) {
}

Run() {
    Take(.Blue) // <- E0203
    Take(.Default()) // <- E0203
}
