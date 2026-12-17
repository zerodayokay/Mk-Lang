// verdict: reject E0711
Blank[T: Plain](): int {
    return 0
}

Run(): int {
    return Blank() // <- E0711
}
