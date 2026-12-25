// verdict: reject E0101
// note: no statement starts with a dot, so a value alone on its line is written in full
enum Color {
    Red
    Green
}

Pick(on: bool): Color {
    return if on {
        .Red // <- E0101
    } else {
        Color.Green
    }
}
