// verdict: reject E0711
// note: nothing gives the enum of a .Variant; each construct reports once
enum Color {
    Red
    Green
}

Second[T: Plain](a: T, b: T): T {
    return b
}

Run(on: bool) {
    a := .Red // <- E0711
    b := [.Red, .Green] // <- E0711
    c := Second(.Red, .Green) // <- E0711
    d := .Red == .Green // <- E0711
    e := if on { .Red } else { .Green } // <- E0711
    f := int(.Red) // <- E0711
    _ = a
    _ = b
    _ = c
    _ = d
    _ = e
    _ = f
}
