// verdict: reject E0306
// note: a name in a pattern is a new name, so `x is y` holds for every x: `==` compares
Same(x: int, y: int): bool {
    return x is y // <- E0306
}
